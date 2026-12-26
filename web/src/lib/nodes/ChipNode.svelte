<script lang="ts">
  import ArtifactsButton from '../ArtifactsButton.svelte';
  import { type ChipWindow, type WindowProps } from '../board/board.svelte';
  import { boards } from '../board/boards.svelte';
  import ContextChip from '../chat/ContextChip.svelte';
  import ModelPicker from '../chat/ModelPicker.svelte';
  import JobsButton from '../JobsButton.svelte';
  import SkillsButton from '../SkillsButton.svelte';
  import { busy } from '../transcript/live.svelte';
  import { sessions } from '../sessions/sessions.svelte';
  import AgentsView from '../views/AgentsView.svelte';
  import WindowFrame from './WindowFrame.svelte';

  // A chat title-bar chip torn off onto the canvas, tied to the chat window it
  // came from. Closing it removes the window and docks the chip back into the
  // chat's title bar.
  let { id, data, selected }: WindowProps<ChipWindow> = $props();
  const session = $derived(sessions.byId.get(data.sessionId));
  const working = $derived(busy(session));
  const reading = $derived(sessions.readings.get(data.sessionId));
  const title = $derived(data.chip);

  $effect(() => {
    if (!session && sessions.loaded) sessions.ensure(data.sessionId);
  });
</script>

<WindowFrame {id} selected={!!selected} {title} autoHeight>
  {#if data.chip === 'model'}
    {#if session}
      <ModelPicker {session} down inline />
    {/if}
  {:else if data.chip === 'context'}
    {#if session}
      <ContextChip
        {session}
        usage={reading?.usage ?? null}
        entries={reading?.entries ?? []}
        inline
      />
    {/if}
  {:else if data.chip === 'artifacts'}
    <ArtifactsButton
      sessionId={data.sessionId}
      busy={working}
      inline
      onopen={(artifact) =>
        boards.board?.openArtifact(
          artifact.id,
          data.sessionId,
          artifact.version,
          data.parent,
        )}
    />
  {:else if data.chip === 'skills'}
    <SkillsButton sessionId={data.sessionId} busy={working} inline />
  {:else if data.chip === 'agents'}
    <AgentsView
      sessionId={data.sessionId}
      onopen={(picked) => (
        sessions.adopt(picked),
        boards.board?.openSession(picked.id, data.parent)
      )}
      onartifact={(artifact) =>
        boards.board?.openArtifact(
          artifact.id,
          artifact.session_id,
          artifact.version,
          data.parent,
        )}
    />
  {:else if data.chip === 'jobs'}
    <JobsButton
      sessionId={data.sessionId}
      inline
      onopen={(job) =>
        boards.board?.openTerminal(data.sessionId, job, data.parent)}
    />
  {/if}
</WindowFrame>
