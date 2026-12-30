<!--
  A choice between a few things that each need a sentence: one card apiece, side
  by side, stacked where there is no room. A radiogroup with roving focus, like
  Segmented, which is the part for choices a word can name. A card that can't be
  picked says why in place of its line.
-->
<script lang="ts" generics="T extends string">
  import Icon from '../foundation/Icon.svelte';
  import type { IconName } from '../foundation/icons';

  let {
    options,
    value = $bindable(),
    label,
    disabled = false,
  }: {
    options: {
      value: T;
      label: string;
      desc: string;
      /** What the choice holds; `lead` marks the ones only it has. */
      icons?: { name: IconName; lead?: boolean }[];
      disabled?: boolean;
    }[];
    value: T;
    label: string;
    disabled?: boolean;
  } = $props();

  function move(event: KeyboardEvent, index: number) {
    const step = { ArrowRight: 1, ArrowDown: 1, ArrowLeft: -1, ArrowUp: -1 }[
      event.key
    ];
    if (!step) return;
    event.preventDefault();
    const cards = (event.currentTarget as HTMLElement).parentElement!.children;
    for (let n = 1; n < options.length; n++) {
      const next = (index + step * n + options.length * n) % options.length;
      if (options[next].disabled) continue;
      value = options[next].value;
      (cards[next] as HTMLElement).focus();
      return;
    }
  }
</script>

<div class="cards" role="radiogroup" aria-label={label}>
  {#each options as option, index (option.value)}
    <button
      type="button"
      role="radio"
      aria-checked={option.value === value}
      tabindex={option.value === value ? 0 : -1}
      disabled={disabled || option.disabled}
      onclick={() => (value = option.value)}
      onkeydown={(event) => move(event, index)}
    >
      {#if option.icons}
        <span class="icons" aria-hidden="true">
          {#each option.icons as icon (icon.name)}
            <span class="tile" class:lead={icon.lead}>
              <Icon name={icon.name} />
            </span>
          {/each}
        </span>
      {/if}
      <span class="label">{option.label}</span>
      <span class="desc">{option.desc}</span>
    </button>
  {/each}
</div>

<style>
  .cards {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(min(100%, 200px), 1fr));
    gap: var(--space-4);
  }
  button {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    padding: var(--space-5);
    color: var(--text);
    font: inherit;
    text-align: start;
    background: var(--field);
    border: 0;
    border-radius: var(--r-lg);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  button[aria-checked='true'] {
    background: var(--accent-soft);
    box-shadow: inset 0 0 0 1.5px var(--accent);
  }
  button:focus-visible {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
  }
  button:disabled {
    cursor: not-allowed;
  }
  button:disabled :is(.icons, .label) {
    opacity: 0.5;
  }
  .icons {
    display: flex;
    gap: var(--space-2);
    margin-bottom: var(--space-3);
  }
  .tile {
    display: grid;
    place-items: center;
    width: var(--h-md);
    height: var(--h-md);
    color: var(--muted);
    background: var(--raised);
    border-radius: var(--r-md);
    box-shadow: var(--rise);
  }
  .tile.lead {
    color: var(--on-accent);
    background: var(--accent);
  }
  .label {
    font-weight: var(--weight-medium);
  }
  .desc {
    color: var(--muted);
    text-wrap: pretty;
  }
</style>
