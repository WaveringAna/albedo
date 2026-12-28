<!-- A named wait. Say what is loading, and show what has arrived beside it. -->
<script lang="ts">
  import type { Snippet } from 'svelte';
  import Icon from '../foundation/Icon.svelte';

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
  <Icon name="clock" />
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
</style>
