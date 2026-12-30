<script lang="ts">
  import { daemonMedia, mediaUrl } from './media';
  import { tick, untrack } from 'svelte';
  import type { Session } from '../api';
  import { pairedTransport } from '../api/transport';
  import { summarize, type Step } from '../transcript/burst';
  import {
    displayedIn,
    jsonField,
    madeIn,
    picturesOf,
    thumbnailSource,
    type Block,
    type Displayed,
    type Made,
    type Transcript,
  } from '../transcript/transcript.svelte';
  import { clipKind } from './attachments';
  import Clips from './Clips.svelte';
  import ImageGallery from './ImageGallery.svelte';
  import Markdown from './Markdown.svelte';
  import LiveFace from '../LiveFace.svelte';
  import { prefs } from '../ui/prefs.svelte';
  import ToolStep from './ToolStep.svelte';
  import ArtifactTab from '../ArtifactTab.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import { formatElapsed } from '../transcript/moods';
  import { traceLink } from '../transcript/tracelink.svelte';
  import { scrollToShow } from '../sessions/anchors';

  // A turn's thinking and tool use between two messages (and its mid-turn prose
  // when traces collapse), read as one line of what it did. The run still going
  // stays open so it can be watched; collapsed, its line shows the newest step.
  let {
    block,
    steps,
    live,
    transcript,
    session,
    onreview,
    onartifact,
    ondisplay,
  }: {
    /** The thread's key for this stretch, which the chat finds its place by. */
    block: string;
    steps: Block[];
    live: boolean;
    transcript: Transcript;
    session: Session | undefined;
    onreview?: (turnId: string, from: number, path?: string) => void;
    onartifact: (made: Made) => void;
    ondisplay?: (shown: Displayed) => void;
  } = $props();

  let chosen = $state<boolean | null>(null);
  let element = $state<HTMLElement>();
  let asleep = $state(false);
  let strip = $state<HTMLElement>();

  $effect(() => {
    if (!element || !live) return void (asleep = false);
    const watcher = new IntersectionObserver(([entry]) => {
      asleep = !entry.isIntersecting;
    });
    watcher.observe(element);
    return () => watcher.disconnect();
  });
  let seenPictures = 0;
  let followPictures = true;
  let scrollPictures = false;
  // A thought is one line until clicked, which shows it whole and keeps this
  // stretch open when a tool call or prose follows.
  let whole = $state(new Set<number>());
  const open = $derived(
    chosen ?? (!prefs.collapseTraces && (live || whole.size > 0)),
  );
  const keyed = $derived.by(() => {
    let thoughts = 0;
    return steps.map((step) =>
      step.kind === 'thinking'
        ? { step, key: `thought:${thoughts}`, thought: thoughts++ }
        : { step, key: step.key, thought: -1 },
    );
  });
  const latest = $derived(steps.at(-1));
  const current = $derived.by(() => {
    if (!latest) return 'working';
    if (latest.kind === 'progress') return progressLabel(latest) || latest.name;
    if (latest.kind === 'tool') return latest.entry.tool?.title || latest.name;
    if (latest.kind === 'thinking') return 'thinking';
    if (latest.kind === 'assistant')
      return (
        latest.text
          .split('\n')
          .find((line) => line.trim())
          ?.trim() || 'responding'
      );
    return 'working';
  });
  const tools = $derived(
    steps.flatMap((step) => (step.kind === 'tool' ? [step.entry] : [])),
  );
  const attached = $derived(tools.flatMap(picturesOf));
  const pictures = $derived(attached.filter((item) => !clipKind(item.mime)));
  const clips = $derived(attached.filter((item) => clipKind(item.mime)));
  const summary = $derived(
    summarize(
      steps.flatMap((step): Step[] => {
        if (step.kind === 'thinking')
          return [{ kind: 'thinking', ms: step.ms }];
        if (step.kind === 'tool')
          return [
            {
              kind: 'tool',
              name: step.name,
              title: step.entry.tool?.title,
              args: jsonField(step.entry, 'arguments') as
                Record<string, unknown> | undefined,
              trace: step.trace,
              failed: step.failed,
            },
          ];
        return [];
      }),
      session?.workspace ?? '',
    ),
  );

  // What a call touched lives in its trace, which a page may only reference;
  // fetch it once the line comes into view.
  $effect(() => {
    if (!element) return;
    const observer = new IntersectionObserver(
      ([entry]) => {
        if (!entry.isIntersecting) return;
        const read = pairedTransport()
          ? transcript.traces(tools)
          : transcript.expand(...tools);
        // Opening a tool can retry a failed preview.
        void read.catch(() => {});
      },
      { rootMargin: '200px' },
    );
    observer.observe(element);
    return () => observer.disconnect();
  });

  // The counts open the turn's review, on the first file this stretch changed.
  const turnId = $derived(
    tools.find((entry) => entry.turn_id)?.turn_id ?? null,
  );
  function review() {
    const from = turnId ? transcript.turnStart(turnId) : null;
    const path = steps
      .flatMap((step) =>
        step.kind === 'tool' ? (step.trace?.changes ?? []) : [],
      )
      .find((change) => change.path)?.path;
    if (turnId && from !== null) onreview?.(turnId, from, path);
  }

  // Each artifact this stretch made or revised, at its newest version, as a
  // line that opens it.
  const made = $derived.by(() => {
    const newest = new Map<string, Made>();
    for (const step of steps)
      if (step.kind === 'tool')
        for (const item of madeIn(step.trace, transcript.sessionId))
          newest.set(item.id, item);
    return [...newest.values()];
  });

  // Each block this stretch showed with `display()`, in order.
  const displayed = $derived(
    steps.flatMap((step) =>
      step.kind === 'tool' ? displayedIn(step.entry.id, step.trace) : [],
    ),
  );

  // A call picked in a trace opens this stretch and is brought into the chat's view.
  $effect(() => {
    const entry = traceLink.reveal;
    if (!entry || !tools.some((tool) => tool.id === entry)) return;
    chosen = true;
    traceLink.reveal = null;
    requestAnimationFrame(() => {
      const step = element?.querySelector<HTMLElement>(
        `[data-entry="${CSS.escape(entry)}"]`,
      );
      const scroller = step?.closest<HTMLElement>('.scroller');
      if (step && scroller)
        scrollToShow(scroller, step.getBoundingClientRect());
    });
  });

  $effect(() => {
    const count = pictures.length;
    const isLive = untrack(() => live);
    if (!strip || !count) {
      seenPictures = count;
      scrollPictures = false;
      return;
    }
    const grew = count > seenPictures;
    const initial = seenPictures === 0;
    seenPictures = count;
    if (!grew || (initial && !isLive) || !followPictures) return;
    scrollPictures = true;
    const box = strip;
    tick().then(() => {
      if (box.isConnected && followPictures) box.scrollLeft = box.scrollWidth;
    });
  });

  function onStripScroll() {
    if (!strip) return;
    followPictures =
      strip.scrollWidth - strip.scrollLeft - strip.clientWidth < 24;
  }

  function onImageLoad() {
    if (strip && scrollPictures && followPictures)
      strip.scrollLeft = strip.scrollWidth;
  }

  function toggle(thought: number) {
    const next = new Set(whole);
    if (!next.delete(thought)) next.add(thought);
    whole = next;
  }

  // A thought's line: its first line, or while it streams its newest, with
  // the markdown marks taken off.
  function gist(text: string, streaming: boolean): string {
    const lines = text.split('\n').filter((line) => line.trim());
    const line = (streaming ? lines.at(-1) : lines[0]) ?? '';
    return line
      .replace(/^\s*(?:#+|[-*+>]|\d+\.)\s+/, '')
      .replace(/\*\*|__|`/g, '')
      .trim();
  }

  function progressLabel(step: {
    name: string;
    title?: string | null;
    preview: string;
  }): string {
    if (step.title) return step.title;
    return (
      step.preview
        .split('\n')
        .find((line) => line.trim())
        ?.trim() ?? ''
    );
  }
</script>

<div
  class="work"
  class:asleep
  bind:this={element}
  data-block={block}
  data-tools={tools.map((tool) => tool.id).join(' ')}
>
  <div class="head">
    <button
      class="line"
      onclick={(event) => {
        // The chat keeps this header still while the stretch opens or closes.
        event.currentTarget.dispatchEvent(new Event('hold', { bubbles: true }));
        chosen = !open;
      }}
      aria-expanded={open}
      title={live && !open ? current : summary.text}
    >
      <Icon name="chevron-right" size={14} class="chev" />
      {#if live && prefs.collapseTraces}<LiveFace {session} />{/if}
      {#if live && !open}<span class="text">{current}</span>
      {:else}<span class="text">{summary.text || 'worked'}</span>{/if}
      {#if summary.failed}<span class="failed">
          {summary.failed} failed
        </span>{/if}
    </button>
    {#if onreview && (summary.added || summary.removed)}
      <button
        class="counts"
        onclick={review}
        title="show these changes in the review"
        aria-label="review the changes: {summary.added} {summary.added === 1
          ? 'line'
          : 'lines'} added, {summary.removed} removed"
      >
        <span class="added">+{summary.added}</span>
        <span class="removed">−{summary.removed}</span>
      </button>
    {/if}
  </div>
  {#each made as item (item.id)}
    <div class="artifact-row">
      <button
        class="artifact"
        onclick={() => onartifact(item)}
        title="open {item.title}"
      >
        <Icon name="trace-artifact" size={14} />
        <span class="verb">{item.version === 1 ? 'made' : 'updated'}</span>
        <span class="title">{item.title}</span>
        {#if item.version > 1}<span class="version">v{item.version}</span>{/if}
      </button>
      <ArtifactTab artifact={item} />
    </div>
  {/each}
  {#each displayed as item (`${item.entryId}:${item.index}`)}
    <div class="artifact-row">
      <button
        class="artifact"
        onclick={() => ondisplay?.(item)}
        title="open {item.title}"
      >
        <Icon name="eye" size={14} />
        <span class="verb">displayed</span>
        <span class="title">{item.title}</span>
      </button>
    </div>
  {/each}
  {#if open}
    <div class="steps">
      {#each keyed as { step, key, thought } (key)}
        {#if step.kind === 'thinking'}
          {@const streaming = step.key.startsWith('live:')}
          <div class="step" data-kind="thought" data-entry={step.key}>
            <button
              class="line"
              aria-expanded={whole.has(thought)}
              onclick={() => toggle(thought)}
            >
              <span class="status"><Icon name="thought-bubble" /></span>
              <span class="summary">{gist(step.text, streaming)}</span>
              {#if step.ms}<span class="took">
                  {formatElapsed(step.ms)}
                </span>{/if}
            </button>
            {#if whole.has(thought)}
              <div class="detail">
                <Markdown text={step.text} {streaming} />
              </div>
            {/if}
          </div>
        {:else if step.kind === 'assistant'}
          <div class="step" data-kind="note" data-entry={step.key}>
            <Markdown
              text={step.text}
              streaming={step.key.startsWith('live:')}
            />
          </div>
        {:else if step.kind === 'tool'}
          <ToolStep
            entry={step.entry}
            name={step.name}
            trace={step.trace}
            workspace={session?.workspace ?? ''}
            done={step.done}
            {transcript}
          />
        {:else if step.kind === 'progress'}
          <div class="step" data-status="running">
            <p class="line">
              <span class="status">
                <span class="spinner" role="status" aria-label="running"></span>
              </span>
              {#if step.name === 'python' && step.title}
                <span class="intent">{step.title}</span>
              {:else}
                <span class="name">{step.name}</span>
                <span class="summary">{progressLabel(step)}</span>
              {/if}
            </p>
          </div>
        {/if}
      {/each}
    </div>
  {/if}
  {#if pictures.length}
    <div class="pictures" bind:this={strip} onscroll={onStripScroll}>
      <ImageGallery {pictures} label="Tool image">
        {#snippet children(open)}
          {#each pictures as picture, index (index)}
            {@const thumb = thumbnailSource(picture)}
            <a
              href={mediaUrl(picture.src) ?? '#'}
              onclick={(event) => open(event, index)}
              onkeydown={(event) => {
                if (event.key === 'Enter') event.stopPropagation();
              }}
              target={mediaUrl(picture.src) ? '_blank' : undefined}
              rel="noopener noreferrer"
              title="Tool image #{index + 1}"
            >
              <img
                src={mediaUrl(thumb.src)}
                srcset={mediaUrl(thumb.src) ? thumb.srcset : undefined}
                {@attach daemonMedia(thumb.src)}
                alt="Tool image #{index + 1}"
                width={picture.width}
                height={picture.height}
                loading="lazy"
                decoding="async"
                onload={onImageLoad}
              />
            </a>
          {/each}
        {/snippet}
      </ImageGallery>
    </div>
  {/if}
  {#if clips.length}
    <Clips {clips} label="Tool clip" />
  {/if}
</div>

<style>
  /* The trace's own size; what it holds, thoughts and prose too, inherits it. */
  .work {
    display: grid;
    gap: var(--space-1);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    line-height: 1.45;
  }
  .pictures {
    display: flex;
    flex-wrap: nowrap;
    align-items: flex-start;
    gap: var(--space-4);
    margin-top: var(--space-2);
    overflow-x: auto;
    overscroll-behavior-x: contain;
    scrollbar-width: thin;
    padding-bottom: var(--space-1);
  }
  .pictures a {
    flex: none;
    display: block;
    height: 112px;
    line-height: 0;
    border-radius: var(--r-md);
    overflow: hidden;
    background: var(--well);
    box-shadow: var(--sunk);
  }
  .pictures img {
    display: block;
    width: auto;
    height: 100%;
    max-width: 260px;
    object-fit: contain;
  }
  .line {
    display: flex;
    align-items: baseline;
    gap: var(--space-4);
    width: calc(100% + 12px);
    min-width: 0;
    margin: 0;
    margin-inline: -6px;
    padding: 3px 6px;
    color: var(--muted);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  button.line {
    cursor: pointer;
  }
  button.line:hover {
    color: var(--text);
    background: var(--hover);
  }
  /* The chevron turns about its centre, over the rail. Its ink ends at 16.7
     of 24 pointing right and at 19.5 pointing down, so the words keep 8px
     from the ink in both: they move as it turns. */
  .line :global(.chev) {
    align-self: center;
    margin-inline-end: -4.27px;
    translate: 0 0.075em;
    transition:
      transform var(--dur-base) var(--ease-out),
      margin var(--dur-base) var(--ease-out);
  }
  .line[aria-expanded='true'] :global(.chev) {
    margin-inline-end: -2.64px;
    transform: rotate(90deg);
  }
  .text {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .failed {
    flex: none;
    color: var(--danger);
  }
  .head {
    display: flex;
    align-items: center;
    gap: var(--space-1);
    min-width: 0;
  }
  .head .line {
    flex: 1;
    width: auto;
  }
  .counts {
    flex: none;
    margin-inline-end: -6px;
    padding: 3px 6px;
    font: inherit;
    font-variant-numeric: tabular-nums;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  .counts:hover {
    background: var(--hover);
  }
  .added {
    color: var(--success);
  }
  .removed {
    color: var(--danger);
  }
  /* Steps hang on a rail under the chevron. */
  .steps {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    gap: 1px;
    margin-inline-start: 6px;
    padding-inline-start: 14px;
    border-inline-start: 1px solid var(--line);
  }
  .step {
    min-width: 0;
  }
  .step .summary {
    min-width: 0;
    overflow: hidden;
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.25;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .step .intent {
    min-width: 0;
    overflow: hidden;
    color: var(--text);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .step .took {
    margin-inline-start: auto;
    padding-inline-start: var(--space-4);
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    line-height: 1.25;
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .step .name {
    flex: none;
    color: var(--text);
    font-weight: var(--weight-medium);
  }
  /* The bubble ends at 22.3 of 24. Keep 8px from the ink to the words. */
  .step .status {
    display: flex;
    flex: none;
    align-self: center;
    align-items: center;
    translate: 0 0.075em;
    justify-content: flex-end;
    width: 13px;
    height: 16px;
    color: var(--accent);
  }
  [data-kind='thought'] .status {
    color: inherit;
  }
  [data-kind='thought'] .status :global(.icon) {
    margin-inline-end: -1.12px;
  }
  [data-kind='thought'] > .line {
    font-style: italic;
  }
  [data-kind='thought'] .summary {
    font-family: var(--sans);
    font-size: inherit;
    line-height: inherit;
  }
  .detail {
    margin: var(--space-2) 0 var(--space-4);
    margin-inline-start: 24px;
    color: var(--muted);
    font-style: italic;
    line-height: 1.6;
  }
  [data-kind='note'] {
    padding: 3px 0;
    color: color-mix(in oklab, var(--text) 85%, var(--surface));
  }
  .artifact-row {
    display: flex;
    align-items: center;
    width: fit-content;
    max-width: 100%;
    margin-inline: -6px;
  }
  @media (hover: hover) and (pointer: fine) {
    .artifact-row:not(:hover):not(:focus-within) :global(.tab) {
      opacity: 0;
    }
  }
  .artifact {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    min-width: 0;
    padding: 3px 8px 3px 6px;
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
  .artifact:hover {
    color: var(--text);
    background: var(--hover);
  }
  .artifact :global(.icon) {
    color: var(--accent);
  }
  .artifact .title {
    min-width: 0;
    overflow: hidden;
    color: var(--accent);
    font-weight: var(--weight-medium);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .artifact .version {
    flex: none;
    color: var(--faint);
    font-variant-numeric: tabular-nums;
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
    .line :global(.chev) {
      transition: none;
    }
    .spinner {
      animation-duration: 2.4s;
    }
  }
</style>
