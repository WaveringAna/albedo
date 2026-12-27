<script lang="ts">
  import type { BrowserWindow, WindowProps } from '../board/board.svelte';
  import { windowBoard } from '../board/boards.svelte';
  import { mesh } from '../pairing/mesh.svelte';
  import { windowTitle } from '../tiles/title';
  import BrowserView from '../views/BrowserView.svelte';
  import WindowFrame from './WindowFrame.svelte';

  // The agent's browser, on the canvas: what the session's kernel runs, drawn
  // as a canvas this window drives. Which browser it shows, and whether it
  // takes the person's input, are kept in the window's own data so a reload
  // puts the window back as it was.
  let { id, data, selected }: WindowProps<BrowserWindow> = $props();
  const getBoard = windowBoard();
  const board = $derived(getBoard());
  const title = $derived(
    mesh.title(data.sessionId, windowTitle({ type: 'browser', data })),
  );
</script>

<WindowFrame {id} selected={!!selected} {title}>
  <BrowserView
    sessionId={data.sessionId}
    browserId={data.browserId}
    targetId={data.targetId ?? null}
    locked={data.locked}
    onbrowser={(browserId) => board?.setBrowserWindow(id, { browserId })}
    onlock={(locked) => board?.setBrowserWindow(id, { locked })}
  />
</WindowFrame>
