<script lang="ts">
  import Separator from '../../src/lib/ui/parts/Separator.svelte';
</script>

<div>
  <span>read before you left</span>
  <Separator label="new" />
  <span>came while you were away</span>
</div>

<style>
  div {
    display: grid;
    gap: var(--space-6);
    width: min(480px, 100%);
  }
</style>
