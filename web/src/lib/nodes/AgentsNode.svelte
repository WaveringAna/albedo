<script lang="ts">
  import type { AgentsWindow, WindowProps } from '../board/board.svelte';
  import { windowBoard } from '../board/boards.svelte';
  import { sessions } from '../sessions/sessions.svelte';
  import AgentsView from '../views/AgentsView.svelte';
  import WindowFrame from './WindowFrame.svelte';

  // What one session started, beside the chat it was asked from; a session or
  // an artifact picked in it opens as a window beside this one.
  let { id, data, selected }: WindowProps<AgentsWindow> = $props();
  const session = $derived(sessions.byId.get(data.sessionId));
  const getBoard = windowBoard();
  const board = $derived(getBoard());
</script>

<WindowFrame
  {id}
  selected={!!selected}
  title="started by {session?.name || 'untitled session'}"
>
  <AgentsView
    sessionId={data.sessionId}
    onopen={(picked) => {
      sessions.adopt(picked);
      board?.openSession(picked.id, id);
    }}
    onartifact={(artifact) =>
      board?.openArtifact(
        artifact.id,
        artifact.session_id,
        artifact.version,
        id,
      )}
  />
</WindowFrame>
