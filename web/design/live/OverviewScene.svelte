<!-- What one session started, as its window on the board lists it. -->
<script lang="ts">
  import { watchServices } from '../../src/lib/runtime/services.svelte';
  import AgentsView from '../../src/lib/views/AgentsView.svelte';

  $effect(() => watchServices());
</script>

<div class="window">
  <AgentsView sessionId="lead" onopen={() => {}} onartifact={() => {}} />
</div>

<style>
  .window {
    display: flex;
    width: min(440px, 100%);
    height: 560px;
    overflow: hidden;
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
  }
</style>
