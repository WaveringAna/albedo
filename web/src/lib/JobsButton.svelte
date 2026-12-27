<script lang="ts">
  import { serviceEnabled } from './runtime/services.svelte';
  import type { Job } from './api';
  import { ago } from './ui/format';
  import { headline, outcome, watchJobs } from './runtime/jobs.svelte';
  import MenuButton from './MenuButton.svelte';
  import Icon from './ui/foundation/Icon.svelte';

  // The session's background jobs: an activity pulse (not a prompt: that is a live terminal), with how many are
  // running, that lists them (finished ones too, while the kernel still has
  // their output). Nothing shows until the session has had a job.
  let {
    sessionId,
    onopen,
    up = false,
    inline = false,
  }: {
    sessionId: string;
    onopen: (job: string) => void;
    up?: boolean;
    inline?: boolean;
  } = $props();
  const enabled = $derived(serviceEnabled('run', sessionId));
  let jobs = $state<Job[]>([]);
  let listed = $state(false);
  let expanded = $state<Record<string, boolean>>({});
  // When each job last wrote, as far as this list has seen: the record only
  // counts bytes, so a count that grew between reads is output just now.
  const heard = new Map<string, { bytes: number; at: number }>();
  const lastOutput = (job: Job) => heard.get(job.id)?.at ?? job.started_at;
  const sortOrder = (a: Job, b: Job) =>
    Number(b.state === 'running') - Number(a.state === 'running') ||
    lastOutput(b) - lastOutput(a);
  const groups = $derived.by(() => {
    const sorted = [...jobs].sort(sortOrder);
    const ids = new Set(sorted.map((j) => j.id));
    return sorted
      .filter((j) => !j.parent_id || !ids.has(j.parent_id))
      .map((root) => {
        const nested = sorted.filter((j) => j.parent_id === root.id);
        return {
          root,
          runningChildren: nested.filter((j) => j.state === 'running'),
          exitedChildren: nested.filter((j) => j.state !== 'running'),
        };
      });
  });
  const running = $derived(
    groups.filter((g) => g.root.state === 'running').length,
  );

  $effect(() => {
    if (!enabled) {
      jobs = [];
      heard.clear();
      return;
    }
    return watchJobs(sessionId, (found) => {
      const now = Date.now();
      for (const job of found) {
        const seen = heard.get(job.id);
        if (!seen || seen.bytes !== job.bytes)
          heard.set(job.id, {
            bytes: job.bytes,
            at: seen ? now : (job.ended_at ?? job.started_at),
          });
      }
      jobs = found;
    });
  });
</script>

{#if enabled && (jobs.length || inline)}
  <MenuButton
    label="background jobs"
    count={running}
    live={running > 0}
    {up}
    {inline}
    bind:open={listed}
  >
    {#snippet icon()}<Icon name="activity" />{/snippet}
    {#each groups as { root, runningChildren, exitedChildren } (root.id)}
      {@render jobRow(root)}
      {#if runningChildren.length || exitedChildren.length}
        <li class="tree-branch">
          <ul class="children">
            {#each runningChildren as child (child.id)}
              {@render jobRow(child)}
            {/each}
            {#if exitedChildren.length}
              {@const isOpen = !!expanded[root.id]}
              <li>
                <button
                  type="button"
                  class="collapse-toggle"
                  aria-expanded={isOpen}
                  onclick={() => (expanded[root.id] = !expanded[root.id])}
                >
                  <span class="command">
                    <Icon name="chevron-right" size={12} />
                    {exitedChildren.length} finished command{exitedChildren.length ===
                    1
                      ? ''
                      : 's'}
                  </span>
                </button>
                {#if isOpen}
                  <ul class="children">
                    {#each exitedChildren as child (child.id)}
                      {@render jobRow(child)}
                    {/each}
                  </ul>
                {/if}
              </li>
            {/if}
          </ul>
        </li>
      {/if}
    {/each}
  </MenuButton>
{/if}

{#snippet jobRow(job: Job)}
  <li data-chip-target="terminal:{sessionId}:{job.id}">
    <button onclick={() => ((listed = false), onopen(job.id))}>
      <span
        class="command"
        class:cell={job.kind === 'cell'}
        title={job.command}
      >
        {headline(job.command, job.kind)}
      </span>
      <span
        class="outcome"
        class:running={job.state === 'running'}
        class:failed={job.state === 'exited' &&
          (job.exit_code !== 0 || job.timed_out)}
      >
        {outcome(job)}
      </span>
      <span class="when">{ago(new Date(lastOutput(job)).toISOString())}</span>
    </button>
  </li>
{/snippet}

<style>
  .command {
    overflow: hidden;
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .outcome {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .outcome.running {
    color: var(--accent);
  }
  .outcome.failed {
    color: var(--danger);
  }
  .command.cell {
    font-family: var(--sans);
  }
  .tree-branch {
    --rail-line: var(--edge);
  }
  .children {
    margin: 0;
    padding: 0 0 0 18px;
    list-style: none;
  }
  .children > li,
  .children > li > button {
    position: relative;
  }
  .children > li:not(:last-child)::before,
  .children > li:last-child > button::before,
  .children > li > button::after {
    position: absolute;
    left: -9px;
    background: var(--rail-line);
    content: '';
    pointer-events: none;
  }
  .children > li:not(:last-child)::before {
    top: 0;
    bottom: 0;
    width: 1px;
  }
  .children > li:last-child > button::before {
    top: 0;
    bottom: 50%;
    width: 1px;
  }
  .children > li > button::after {
    top: 50%;
    width: 7px;
    height: 1px;
  }
  .collapse-toggle {
    color: var(--muted);
  }
  .collapse-toggle :global(.icon) {
    vertical-align: -1px;
    transition: transform var(--dur-base) var(--ease-out);
  }
  .collapse-toggle[aria-expanded='true'] :global(.icon) {
    transform: rotate(90deg);
  }
</style>
