<script lang="ts">
  import Menu from '../Menu.svelte';
  import type { components } from '../api.gen';

  type Tier = components['schemas']['Tier'];

  let {
    tiers,
    value,
    defaultTier = null,
    onpick,
  }: {
    tiers: Tier[];
    value: string | null;
    defaultTier?: string | null;
    onpick: (tier: string | null) => void;
  } = $props();

  let open = $state(false);
  let host = $state<HTMLElement>();
  const options = $derived(
    tiers.filter(
      (tier, index) =>
        tiers.findIndex((other) => other.id === tier.id) === index,
    ),
  );
  const chosen = $derived(
    value ? options.find((tier) => tier.id === value) : undefined,
  );
  const unsupported = $derived(value !== null && options.length > 0 && !chosen);
  const label = $derived(value ? (chosen?.label ?? value) : 'default');
  const defaultLabel = $derived(
    defaultTier
      ? (options.find((tier) => tier.id === defaultTier)?.label ?? defaultTier)
      : null,
  );

  function pick(tier: string | null) {
    onpick(tier);
    open = false;
  }
</script>

<span class="tier nodrag" bind:this={host} class:open>
  <button
    type="button"
    class="word"
    class:problem={unsupported}
    aria-label={`Tier: ${label}${unsupported ? ', not offered by this model' : value ? '' : ', provider default'}`}
    aria-haspopup="menu"
    aria-expanded={open}
    onclick={() => (open = !open)}
  >
    {label}
  </button>
  <Menu bind:open {host} label="tier" float>
    <button
      type="button"
      role="menuitemradio"
      aria-checked={value === null}
      class="item"
      onclick={() => pick(null)}
    >
      default
      <span class="note">
        {defaultLabel
          ? `provider default: ${defaultLabel}`
          : 'provider default'}
      </span>
    </button>
    {#if unsupported}
      <button
        type="button"
        role="menuitemradio"
        aria-checked="true"
        class="item"
        onclick={() => pick(value)}
      >
        {value}
        <span class="note">not offered any more</span>
      </button>
    {/if}
    {#each options as tier (tier.id)}
      <button
        type="button"
        role="menuitemradio"
        aria-checked={value === tier.id}
        class="item"
        onclick={() => pick(tier.id)}
      >
        {tier.label}
        {#if tier.detail}<span class="note">{tier.detail}</span>{/if}
      </button>
    {/each}
  </Menu>
</span>

<style>
  .tier {
    position: relative;
    display: inline-flex;
    min-width: 0;
  }
  .tier.open {
    z-index: 35;
  }
  .word {
    height: var(--h-sm);
    padding: 0 var(--space-4);
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1;
    white-space: nowrap;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      color var(--dur-quick) ease,
      background-color var(--dur-quick) ease;
  }
  .word[aria-expanded='true'] {
    color: var(--text);
    background: var(--hover);
  }
  @media (hover: hover) {
    .word:hover {
      color: var(--text);
      background: var(--hover);
    }
  }
  .word:focus-visible {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
  }
  .word.problem {
    color: var(--danger);
  }
  @media (max-width: 760px) {
    .word {
      min-height: 44px;
    }
  }
</style>
