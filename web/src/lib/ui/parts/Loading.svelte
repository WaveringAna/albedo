<!-- A named wait. Say what is loading, and show what has arrived beside it. -->
<script lang="ts">
  import type { Snippet } from 'svelte';

  let {
    fill = false,
    children,
  }: {
    /** Centres the wait in an area that has nothing else to show yet. */
    fill?: boolean;
    children: Snippet;
  } = $props();
</script>

<div class="loading" class:fill role="status">
  <span class="spinner" aria-hidden="true"></span>
  <span>{@render children()}</span>
</div>

<style>
  .loading {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    padding: var(--space-3) var(--space-4);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .loading.fill {
    flex-direction: column;
    justify-content: center;
    gap: 10px;
    height: 100%;
    min-height: 180px;
    margin: auto 0;
  }
  .spinner {
    flex: none;
    width: 16px;
    height: 16px;
    border: 1.75px solid color-mix(in oklab, currentColor 22%, transparent);
    border-top-color: currentColor;
    border-radius: 50%;
    animation: spin 680ms linear infinite;
  }
  @keyframes spin {
    to {
      transform: rotate(360deg);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .spinner {
      animation: none;
    }
  }
</style>
