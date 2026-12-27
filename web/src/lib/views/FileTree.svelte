<script lang="ts">
  import { onMount } from 'svelte';
  import { SvelteMap, SvelteSet } from 'svelte/reactivity';
  import { browseFiles, type Directory } from '../api';
  import Icon from '../ui/foundation/Icon.svelte';

  // The project as a tree, each folder read from the daemon the first time
  // it opens. Changed files carry their status letter, and a folder the
  // number of changed files under it.
  type Item = Directory['items'][number];

  let {
    machine,
    root,
    marks,
    active,
    onopen,
  }: {
    machine: string;
    root: string;
    /** Changed files by absolute path, with their status letter. */
    marks: ReadonlyMap<string, string>;
    active: string | null;
    onopen: (path: string) => void;
  } = $props();

  const listings = new SvelteMap<string, Item[] | { problem: string }>();
  const opened = new SvelteSet<string>();
  const controller = new AbortController();

  function load(dir: string) {
    if (listings.has(dir)) return;
    listings.set(dir, []);
    browseFiles(dir, machine, controller.signal).then(
      (read) => listings.set(dir, read.items as Item[]),
      (failure) =>
        listings.set(dir, { problem: String(failure?.message ?? failure) }),
    );
  }

  onMount(() => {
    load(root);
    return () => controller.abort();
  });

  function toggle(dir: string) {
    if (opened.has(dir)) opened.delete(dir);
    else {
      opened.add(dir);
      load(dir);
    }
  }

  // Changed files under each folder, counted once per change of `marks`.
  const changedBelow = $derived.by(() => {
    const counts = new Map<string, number>();
    for (const path of marks.keys()) {
      for (
        let slash = path.indexOf('/', 1);
        slash !== -1;
        slash = path.indexOf('/', slash + 1)
      ) {
        const dir = path.slice(0, slash);
        counts.set(dir, (counts.get(dir) ?? 0) + 1);
      }
    }
    return counts;
  });

  function changedUnder(dir: string) {
    return changedBelow.get(dir) ?? 0;
  }
</script>

{#snippet level(dir: string, depth: number)}
  {@const items = listings.get(dir)}
  {#if items && 'problem' in items}
    <p class="quiet" style:padding-left="{12 + depth * 14}px">
      (｡•︿•｡) {items.problem}
    </p>
  {:else if items}
    {#each items as item (item.location)}
      {#if item.kind !== 'file'}
        {@const count = changedUnder(item.location)}
        <button
          class="row dir"
          class:dim={item.hidden || item.ignored}
          style:padding-left="{12 + depth * 14}px"
          aria-expanded={opened.has(item.location)}
          onclick={() => toggle(item.location)}
        >
          <Icon
            name="chevron-right"
            class={opened.has(item.location) ? 'twisty open' : 'twisty'}
          />
          <span class="name">{item.name}</span>
          {#if count}<span class="count">{count}</span>{/if}
        </button>
        {#if opened.has(item.location)}{@render level(
            item.location,
            depth + 1,
          )}{/if}
      {:else}
        {@const mark = marks.get(item.location)}
        <button
          class="row"
          class:dim={item.hidden || item.ignored}
          aria-current={active === item.location ? 'true' : undefined}
          style:padding-left="{30 + depth * 14}px"
          onclick={() => onopen(item.location)}
          title={item.location}
        >
          <span class="name">{item.name}</span>
          {#if mark}<span class="mark mark-{mark}">{mark}</span>{/if}
        </button>
      {/if}
    {/each}
  {/if}
{/snippet}

<div class="tree" role="tree">{@render level(root, 0)}</div>

<style>
  .tree {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    gap: 1px;
  }
  /* The artifact's item, dense as the rail's. */
  .row {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    min-width: 0;
    min-height: 28px;
    padding: var(--space-1) var(--space-4);
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  .row:hover {
    background: var(--hover);
  }
  .row:focus-visible {
    outline-offset: -2px;
  }
  .row[aria-current='true'] {
    color: var(--accent);
    background: var(--accent-soft);
  }
  .dim .name {
    color: var(--muted);
  }
  .name {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .row :global(.twisty) {
    --icon: 12px;
    color: var(--muted);
    transition: transform var(--dur-base) var(--ease-out);
  }
  .row :global(.twisty.open) {
    transform: rotate(90deg);
  }
  .count,
  .mark {
    flex: none;
    margin-inline-start: auto;
    color: var(--accent);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    font-weight: var(--weight-medium);
    font-variant-numeric: tabular-nums;
  }
  .mark-A,
  .mark-U {
    color: var(--success);
  }
  .mark-D {
    color: var(--danger);
  }
  .quiet {
    margin: var(--space-2) 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  @media (prefers-reduced-motion: reduce) {
    .row :global(.twisty) {
      transition: none;
    }
  }
</style>
