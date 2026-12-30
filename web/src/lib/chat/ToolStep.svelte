<script lang="ts">
  import type { HistoryEntry } from '../api';
  import { highlightCode, type HighlightedToken } from '../ui/markdown';
  import { jsonField, type Transcript } from '../transcript/transcript.svelte';
  import { cellActions, cellIntent, leadIcon } from '../transcript/actions';
  import type { Trace } from '../transcript/burst';
  import { traceLink } from '../transcript/tracelink.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import type { IconName } from '../ui/foundation/icons';
  import { formatElapsed } from '../transcript/moods';

  // One tool call in a turn's steps: a line naming what ran, opening to the
  // code and what came back. A cell with a title comment is named by it, and
  // opens to what it did as well. Full content is fetched on opening.
  let {
    entry,
    name,
    trace,
    workspace = '',
    done,
    transcript,
  }: {
    entry: HistoryEntry;
    name: string;
    trace?: Trace;
    workspace?: string;
    done: boolean;
    transcript: Transcript;
  } = $props();

  let open = $state(false);
  let loading = $state(false);
  let root = $state<HTMLElement>();
  let asleep = $state(false);

  $effect(() => {
    if (!root || done) return void (asleep = false);
    const watcher = new IntersectionObserver(([entry]) => {
      asleep = !entry.isIntersecting;
    });
    watcher.observe(root);
    return () => watcher.disconnect();
  });

  // A step that unmounts under the pointer never gets its pointerleave.
  $effect(() => {
    const id = entry.id;
    return () => {
      if (traceLink.entry === id) traceLink.entry = null;
    };
  });

  const args = $derived(
    jsonField(entry, 'arguments') as Record<string, unknown> | undefined,
  );
  const result = $derived(parseResult(jsonField(entry, 'result')));
  const isPython = $derived(entry.tool?.name === 'python');
  const code = $derived(typeof args?.code === 'string' ? args.code : null);
  const intent = $derived(
    isPython ? cellIntent(entry.tool?.title, code) : null,
  );
  const source = $derived(intent ? intent.code : code);
  let highlighted = $state<HighlightedToken[][] | null>(null);

  $effect(() => {
    const shown = source;
    highlighted = null;
    if (!open || !isPython || !shown) return;
    let current = true;
    void highlightCode(shown, 'python').then((tokens) => {
      if (current) highlighted = tokens;
    });
    return () => {
      current = false;
    };
  });
  // A cell says it failed in its result; a tool of an external agent's own
  // says it in the call's status.
  const failed = $derived(entry.tool?.status === 'failed' || !!result?.failed);
  const status = $derived(!done ? 'running' : failed ? 'failed' : 'done');
  // How long a settled call ran, from when it was issued to when it was recorded.
  const took = $derived.by(() => {
    const from = entry.tool?.started_at;
    if (!done || !from || !entry.created_at) return '';
    const ms = Date.parse(entry.created_at) - Date.parse(from);
    if (!(ms >= 0)) return '';
    if (ms < 100) return '<0.1s';
    if (ms < 10_000) return `${(ms / 1000).toFixed(1)}s`;
    return formatElapsed(ms);
  });
  const recorded = $derived(
    isPython && trace ? cellActions(trace, workspace) : [],
  );
  const actions = $derived.by(() => {
    if (recorded.length) return recorded;
    const summary =
      describe(entry.tool?.title, args) ?? (entry.content_complete ? '' : '…');
    return [{ icon: 'code' as const, name, summary }];
  });

  function describe(
    title: string | null | undefined,
    input: Record<string, unknown> | undefined,
  ): string | null {
    if (title) return title;
    if (!input) return null;
    const first = Object.values(input).find(
      (value) => typeof value === 'string',
    ) as string | undefined;
    const code = typeof input.code === 'string' ? input.code : first;
    if (!code) return null;
    return (
      code
        .split('\n')
        .find((line) => line.trim())
        ?.trim() ?? null
    );
  }

  // The python tool answers with a JSON record; show its output and value.
  function parseResult(
    value: unknown,
  ): { text: string; failed: boolean } | null {
    if (value === undefined) return null;
    let record = value;
    if (typeof value === 'string') {
      try {
        record = JSON.parse(value);
      } catch {
        return { text: value, failed: false };
      }
    }
    if (record && typeof record === 'object' && 'output' in record) {
      const cell = record as {
        output?: string;
        value?: string;
        status?: string;
      };
      return {
        text: [cell.output, cell.value].filter(Boolean).join('\n').trim(),
        failed: cell.status === 'error',
      };
    }
    return {
      text:
        typeof record === 'string' ? record : JSON.stringify(record, null, 2),
      failed: false,
    };
  }

  async function toggle() {
    open = !open;
    if (open && !entry.content_complete && !loading) {
      loading = true;
      await transcript.expand(entry).finally(() => (loading = false));
    }
  }
</script>

{#snippet rows(actions: { icon: IconName; name: string; summary: string }[])}
  {#each actions as action}
    <span class="action">
      <Icon name={action.icon} />
      <span class="name">{action.name}</span>
      <span class="summary" title={action.summary}>{action.summary}</span>
    </span>
  {/each}
{/snippet}

<div
  class="step"
  data-status={status}
  class:asleep
  bind:this={root}
  class:lit={traceLink.entry === entry.id}
  data-entry={entry.id}
  role="presentation"
  onpointerenter={() => (traceLink.entry = entry.id)}
  onpointerleave={() =>
    traceLink.entry === entry.id && (traceLink.entry = null)}
>
  <button
    class="line"
    onclick={toggle}
    aria-expanded={open}
    title={entry.tool?.title ?? undefined}
  >
    {#if intent}
      <Icon name={leadIcon(recorded)} />
      <span class="intent">{intent.text}</span>
    {:else}
      <span class="actions">{@render rows(actions)}</span>
    {/if}
    {#if status !== 'done'}<span class="word">{status}</span>
    {:else}<span class="sr-only">done</span>{/if}
    {#if took}<span class="took">{took}</span>{/if}
    <span class="status">
      {#if !done}<span class="spinner"></span>
      {:else}<Icon name={failed ? 'step-x' : 'step-check'} size={12} />{/if}
    </span>
  </button>
  {#if open}
    <div class="detail" class:card={intent}>
      <div class="well">
        {#if intent && recorded.length}
          <div class="did">{@render rows(recorded)}</div>
        {/if}
        {#if loading}
          <p class="muted">loading…</p>
        {:else}
          {#if args}
            {#if isPython && source}
              {#if highlighted !== null}
                <pre class="code"><code
                    >{#each highlighted as line, index}{#if index > 0}{'\n'}{/if}{#each line as token}{#if token.style}<span
                            style={token.style}>{token.content}</span
                          >{:else}{token.content}{/if}{/each}{/each}</code
                  ></pre>
              {:else}
                <pre class="code">{source}</pre>
              {/if}
            {:else if source !== ''}
              <pre class="code">{JSON.stringify(args, null, 2)}</pre>
            {/if}
          {/if}
          {#if result?.text}
            <pre class="output">{result.text}</pre>
          {:else if done}
            <p class="muted">no output</p>
          {/if}
        {/if}
      </div>
    </div>
  {/if}
</div>

<style>
  .step {
    container-type: inline-size;
  }
  .line {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    width: calc(100% + 12px);
    min-width: 0;
    margin-inline: -6px;
    padding: 3px 6px;
    color: var(--muted);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  .line:hover,
  .lit .line {
    color: var(--text);
    background: var(--hover);
  }
  .actions {
    flex: 1;
    min-width: 0;
  }
  .action {
    display: flex;
    align-items: baseline;
    gap: var(--space-4);
  }
  .action + .action {
    margin-top: var(--space-3);
  }
  .intent {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    color: var(--text);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .line[aria-expanded='true'] .intent {
    white-space: normal;
    overflow-wrap: anywhere;
  }
  /* A phone cuts one line too short to say what the cell is for. */
  @container (max-width: 460px) {
    .line[aria-expanded='false'] .intent {
      display: -webkit-box;
      -webkit-box-orient: vertical;
      -webkit-line-clamp: 2;
      line-clamp: 2;
      white-space: normal;
    }
  }
  .line > :global(.icon),
  .action :global(.icon) {
    align-self: center;
    margin-inline: -1.5px;
    translate: 0 0.075em;
  }
  .status {
    display: grid;
    place-items: center;
    flex: none;
    width: 13px;
    height: 16px;
    translate: 0 0.075em;
    --stroke: 2.2;
  }
  [data-status='done'] .status {
    color: var(--success);
  }
  [data-status='failed'] .line :is(.status, .intent, .action:only-child .name) {
    color: var(--danger);
  }
  [data-status='running'] .status {
    color: var(--accent);
  }
  /* The status in words, for a screen reader; the icon says it to the eye. */
  .word {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  .spinner {
    width: 10px;
    height: 10px;
    border: 1.5px solid color-mix(in oklab, currentColor 22%, transparent);
    border-top-color: currentColor;
    border-radius: 50%;
    animation: spin 0.7s linear infinite;
  }
  .asleep .spinner {
    animation-play-state: paused;
  }
  @keyframes spin {
    to {
      transform: rotate(360deg);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .spinner {
      animation-duration: 2.4s;
    }
  }
  .name {
    flex: 0 1 auto;
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
    color: var(--text);
    font-weight: var(--weight-medium);
  }
  .summary {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.25;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .took {
    flex: none;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    line-height: 1.25;
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  /* What went in and what came out, in one sunk well under the name. */
  .detail {
    margin: var(--space-2) 0 var(--space-4);
    margin-inline-start: 24px;
  }
  .card {
    margin-inline-start: 0;
  }
  /* What the cell did, over the code that did it. */
  .did {
    padding: var(--space-4) var(--space-5);
    color: var(--muted);
    border-block-end: 1px solid var(--line);
  }
  .well {
    overflow: hidden;
    color: var(--code-text);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: var(--well);
    border-radius: var(--r-lg);
    box-shadow: var(--sunk);
  }
  [data-status='failed'] .well {
    background: color-mix(in oklab, var(--well), var(--danger) 6%);
  }
  pre {
    max-height: 320px;
    margin: 0;
    padding: var(--space-4) var(--space-5);
    overflow: auto;
    font: 1em / 1.6 var(--mono);
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    scrollbar-width: thin;
  }
  pre + pre {
    padding-top: 0;
  }
  .code code {
    font-family: inherit;
  }
  .code span[style] {
    color: var(--hls-light);
  }
  :global(:root[data-theme='dark']) .code span[style] {
    color: var(--hls-dark);
  }
  .output {
    color: var(--code-comment);
  }
  .muted {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .well .muted {
    padding: 0 var(--space-5) var(--space-4);
  }
  .well > :is(.muted:first-child, .did + .muted) {
    padding-top: var(--space-4);
  }
</style>
