<script lang="ts">
  import Button from '../ui/parts/Button.svelte';
  import Switch from '../ui/parts/Switch.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import { tick, type Snippet } from 'svelte';
  import { cubicOut } from 'svelte/easing';
  import {
    ApiError,
    type RankedProvider,
    type RankedProviderChange,
  } from '../api';

  // Providers in the order they are tried: the top one that is on is asked,
  // and the rest are fallbacks. The order is global (extensions.json).
  // Changes show at once and go to the daemon one at a time, in order; the
  // list is read again once they are all through, or when one fails.
  let {
    active = true,
    label,
    alloff,
    read: fetchProviders,
    write,
    missing,
    empty,
  }: {
    active?: boolean;
    /** Names the list for a screen reader. */
    label: string;
    /** What happens while every provider is off. */
    alloff: string;
    read: (signal: AbortSignal) => Promise<RankedProvider[]>;
    write: (name: string, change: RankedProviderChange) => Promise<unknown>;
    /** Shown when the extension that owns the order is off. */
    missing: Snippet;
    empty: Snippet;
  } = $props();

  let providers = $state.raw<RankedProvider[]>([]);
  let loaded = $state(false);
  let off = $state(false);
  let problem = $state('');
  let queued = 0;
  let queue: Promise<unknown> = Promise.resolve();
  let controller: AbortController | undefined;
  let list = $state<HTMLElement>();
  // Rows glide to their new places; people who ask for less motion get none.
  // Like svelte's flip, but the measured move is divided by the canvas zoom:
  // the window may be scaled, and the translate applies before that scale.
  const still =
    typeof matchMedia === 'function' &&
    matchMedia('(prefers-reduced-motion: reduce)').matches;
  function glide(
    node: HTMLElement,
    { from, to }: { from: DOMRect; to: DOMRect },
  ) {
    const scale = node.offsetWidth ? to.width / node.offsetWidth : 1;
    const dx = (from.left - to.left) / scale;
    const dy = (from.top - to.top) / scale;
    if (still || (!dx && !dy)) return { duration: 0 };
    return {
      duration: 220,
      easing: cubicOut,
      css: (_t: number, u: number) =>
        `transform: translate(${u * dx}px, ${u * dy}px)`,
    };
  }

  const firstOn = $derived(
    providers.find((provider) => provider.enabled)?.name,
  );
  const ranks = $derived.by(() => {
    const out = new Map<string, number>();
    for (const provider of providers)
      if (provider.enabled) out.set(provider.name, out.size + 1);
    return out;
  });

  // Read again whenever the section is shown: the TUI's page
  // changes the same order.
  $effect(() => {
    if (active) load();
  });
  $effect(() => () => controller?.abort());

  async function load() {
    if (queued) return;
    controller?.abort();
    const read = new AbortController();
    controller = read;
    try {
      const next = await fetchProviders(read.signal);
      if (read.signal.aborted || queued) return;
      providers = next;
      off = false;
    } catch (error) {
      if (read.signal.aborted) return;
      if (error instanceof ApiError && error.status === 404) {
        off = true;
        providers = [];
      } else problem = error instanceof Error ? error.message : String(error);
    } finally {
      if (!read.signal.aborted) loaded = true;
    }
  }

  function local(name: string, change: RankedProviderChange): RankedProvider[] {
    const at = providers.findIndex((provider) => provider.name === name);
    if (at < 0) return providers;
    if (change === 'toggle')
      return providers.map((provider, index) =>
        index === at ? { ...provider, enabled: !provider.enabled } : provider,
      );
    const to = change === 'up' ? at - 1 : at + 1;
    if (to < 0 || to >= providers.length) return providers;
    const next = [...providers];
    [next[at], next[to]] = [next[to], next[at]];
    return next;
  }

  async function change(
    name: string,
    kind: RankedProviderChange,
    focus?: string,
  ) {
    const next = local(name, kind);
    if (next === providers) return;
    problem = '';
    providers = next;
    if (focus) {
      // A keyed move can take focus with the row; put it back on the control.
      await tick();
      list
        ?.querySelector<HTMLElement>(
          `[data-name="${CSS.escape(name)}"] [data-control="${focus}"]`,
        )
        ?.focus();
    }
    queued++;
    queue = queue.then(async () => {
      try {
        await write(name, kind);
      } catch (error) {
        problem = error instanceof Error ? error.message : String(error);
      } finally {
        queued--;
        if (!queued) await load();
      }
    });
  }

  function keydown(event: KeyboardEvent, name: string) {
    if (!event.altKey || event.ctrlKey || event.metaKey) return;
    if (event.key !== 'ArrowUp' && event.key !== 'ArrowDown') return;
    event.preventDefault();
    const control =
      (event.target as HTMLElement).closest<HTMLElement>('[data-control]')
        ?.dataset.control ?? 'toggle';
    change(name, event.key === 'ArrowUp' ? 'up' : 'down', control);
  }
</script>

{#if problem}<div class="alert" role="alert">
    <Icon name="circle-alert" />{problem}
  </div>{/if}
{#if !loaded}<p class="muted">Loading providers…</p>
{:else if off}{@render missing()}
{:else if !providers.length}{@render empty()}
{:else}
  {#if !firstOn}<div class="alert" data-tone="warning" role="status">
      <Icon name="triangle-alert" />{alloff}
    </div>{/if}
  <ol class="providers" aria-label={label} bind:this={list}>
    {#each providers as provider, index (provider.name)}
      <!-- svelte-ignore a11y_no_noninteractive_element_interactions (Alt+arrows move the row whose control has focus) -->
      <li
        data-name={provider.name}
        class:off={!provider.enabled}
        animate:glide
        onkeydown={(event) => keydown(event, provider.name)}
      >
        <span class="rank" aria-hidden="true">
          {provider.enabled ? ranks.get(provider.name) : '–'}
        </span>
        <div class="who">
          <strong title={provider.name}>{provider.label}</strong>
        </div>
        <div class="moves">
          <Button
            variant="ghost"
            size="sm"
            icon="arrow-up"
            data-control="up"
            label={`Move ${provider.label} up`}
            title="Move up (Alt+↑)"
            disabled={index === 0}
            onclick={() => change(provider.name, 'up', 'up')}
          />
          <Button
            variant="ghost"
            size="sm"
            icon="arrow-down"
            data-control="down"
            label={`Move ${provider.label} down`}
            title="Move down (Alt+↓)"
            disabled={index === providers.length - 1}
            onclick={() => change(provider.name, 'down', 'down')}
          />
        </div>
        <Switch
          data-control="toggle"
          checked={provider.enabled}
          aria-label={`${provider.enabled ? 'Turn off' : 'Turn on'} ${provider.label}`}
          onclick={(event) => {
            event.preventDefault();
            change(provider.name, 'toggle');
          }}
        />
      </li>
    {/each}
  </ol>
{/if}

<style>
  p {
    margin: 0;
  }
  .muted {
    color: var(--muted);
    line-height: 1.5;
  }
  .alert {
    display: flex;
    gap: var(--space-5);
    padding: 10px 12px;
    background: var(--danger-soft);
    border-radius: var(--r-lg);
  }
  .alert > :global(.icon) {
    flex: none;
    margin-top: 1px;
    color: var(--danger);
  }
  .alert[data-tone='warning'] {
    background: var(--warning-soft);
  }
  .alert[data-tone='warning'] > :global(.icon) {
    color: var(--warning);
  }
  /* The order is one lifted card of rows split by rules. */
  .providers {
    display: flex;
    flex-direction: column;
    max-width: 520px;
    margin: 0;
    padding: var(--space-3) var(--space-6);
    list-style: none;
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  li {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    min-width: 0;
    padding: 10px 0;
  }
  li + li {
    border-top: 1px solid var(--line);
  }
  .rank {
    display: grid;
    flex: none;
    place-items: center;
    width: var(--h-sm);
    height: var(--h-sm);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    background: var(--field);
    border-radius: var(--r-full);
  }
  li.off .rank {
    color: var(--faint);
    background: none;
  }
  .who {
    display: flex;
    flex: 1;
    flex-direction: column;
    gap: 3px;
    min-width: 0;
  }
  strong {
    font-weight: var(--weight-medium);
  }
  li.off strong {
    color: var(--muted);
  }
  .moves {
    display: flex;
    gap: var(--space-1);
  }
  @container settings (max-width: 520px) {
    .providers {
      padding-inline: var(--space-5);
    }
    li {
      gap: var(--space-4);
    }
  }
</style>
