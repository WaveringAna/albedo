<script lang="ts">
  import Loading from '../../src/lib/ui/parts/Loading.svelte';
</script>

<div class="column">
  <div class="list">
    <p>opus 5</p>
    <p>sonnet 5</p>
    <Loading>loading models from proxy…</Loading>
  </div>
  <div class="list"><Loading fill>loading models…</Loading></div>
</div>

<style>
  .column {
    display: grid;
    gap: var(--space-8);
    width: min(360px, 100%);
  }
  .list {
    padding: var(--space-3);
    background: var(--surface);
    border-radius: var(--r-lg);
  }
  p {
    margin: 0;
    padding: var(--space-3) var(--space-4);
  }
</style>
