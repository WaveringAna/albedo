<script lang="ts">
  import { useSvelteFlow } from '@xyflow/svelte';
  import type { Board } from './board/board.svelte';

  // Renders nothing: it sits inside <SvelteFlow> so it can reach the flow's
  // helpers and hand them to the board while its canvas is on screen.
  let { board, canvas }: { board: Board; canvas: string } = $props();
  const flow = useSvelteFlow();

  $effect(() => {
    const owner = board;
    const id = canvas;
    owner.attach(id, flow);
    return () => owner.detach(id, flow);
  });
</script>
