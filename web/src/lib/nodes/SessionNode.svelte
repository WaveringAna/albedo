<script lang="ts">
  import { sessionTarget } from '../api/transport';
  import { copyText } from '../api';
  import type {
    ChipKind,
    SessionWindow,
    WindowProps,
  } from '../board/board.svelte';
  import SessionChat from '../pairing/SessionChat.svelte';
  import ReplicaDialog from '../pairing/ReplicaDialog.svelte';
  import type { Panel } from '../chat/panel';
  import ContextChip from '../chat/ContextChip.svelte';
  import ModelPicker from '../chat/ModelPicker.svelte';
  import { place } from '../ui/format';
  import { windowBoard } from '../board/boards.svelte';
  import { busy } from '../transcript/live.svelte';
  import { prefs } from '../ui/prefs.svelte';
  import { notifications } from '../sessions/notifications.svelte';
  import AgentsButton from '../AgentsButton.svelte';
  import ArtifactsButton from '../ArtifactsButton.svelte';
  import SkillsButton from '../SkillsButton.svelte';
  import JobsButton from '../JobsButton.svelte';
  import ExportButton from '../sessions/export/ExportButton.svelte';
  import { sessionExports } from '../sessions/export/exports.svelte';
  import { serviceEnabled } from '../runtime/services.svelte';
  import EditorServersButton from '../EditorServersButton.svelte';
  import SessionMarks from '../sessions/SessionMarks.svelte';
  import { sessions } from '../sessions/sessions.svelte';
  import BrowsersButton from '../BrowsersButton.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
  import WindowFrame from './WindowFrame.svelte';

  let { id, data, selected }: WindowProps<SessionWindow> = $props();
  const session = $derived(sessions.byId.get(data.sessionId));
  const target = $derived(sessionTarget(data.sessionId));
  const blocked = $derived(sessions.mesh.blocked(data.sessionId));
  const copy = $derived(sessions.mesh.copies.get(data.sessionId));
  let replicate = $state(false);
  const working = $derived(busy(session));
  const rootId = $derived(session?.root_id ?? data.sessionId);
  const reading = $derived(sessions.readings.get(data.sessionId));
  const getBoard = windowBoard();
  const board = $derived(getBoard());
  const docked = (chip: ChipKind) => !board?.hasChip(id, chip);
  // compact composer moves model and context up, unless bars are compact too, then the composer rests
  const raised = $derived(prefs.compactComposer && !prefs.compactBars);
  const rests = $derived(prefs.compactComposer && prefs.compactBars);

  $effect(() => {
    const sid = data.sessionId;
    return () => sessions.clearReading(sid);
  });
  /**
   * What the chat asks to open beside it, on the board: each is a window of
   * its own, tied to this one by `parent`. The chat takes its own path only
   * when nothing here answers, which is on the phone.
   */
  function opened(panel: Panel) {
    switch (panel.kind) {
      case 'artifact':
        return board?.openArtifact(panel.id, data.sessionId, panel.version, id);
      case 'display':
        return board?.openDisplay(
          data.sessionId,
          panel.entryId,
          panel.index,
          panel.title,
          panel.detail,
          id,
        );
      case 'review':
        return board?.openReview(
          data.sessionId,
          panel.turnId,
          panel.from,
          id,
          panel.jump?.path,
        );
      case 'job':
        return board?.openTerminal(data.sessionId, panel.job, id);
      case 'command':
        return board?.openShellCommand(data.sessionId, panel.commandId, id);
      case 'terminal':
        return board?.openPty({
          cwd: session?.workspace,
          sessionId: data.sessionId,
          parent: id,
        });
      case 'browser':
        return board?.openBrowser(
          data.sessionId,
          id,
          panel.browserId,
          panel.targetId,
        );
    }
  }

  // An agent's window is not in the list of sessions a person started, so its
  // record is read when the board opens it again.
  let missing = $state(false);
  $effect(() => {
    if (blocked) replicate = false;
    if (session) missing = false;
    else if (sessions.loaded)
      sessions.ensure(data.sessionId).then((found) => (missing = !found));
  });
</script>

{#snippet chips(under: boolean)}
  {#if under !== raised && !rests}{@render context(under)}{/if}
  {#if under !== raised && session && docked('model')}
    <span class="chip-slot nodrag" data-chip="model">
      <ModelPicker {session} down={!under} />
    </span>
  {/if}
  {#if under === prefs.compactBars && docked('artifacts')}
    <span class="chip-slot nodrag" data-chip="artifacts">
      <ArtifactsButton
        sessionId={data.sessionId}
        busy={working}
        up={under}
        onopen={(artifact) =>
          board?.openArtifact(
            artifact.id,
            data.sessionId,
            artifact.version,
            id,
          )}
      />
    </span>
  {/if}
  {#if under === prefs.compactBars && docked('skills')}
    <span class="chip-slot nodrag" data-chip="skills">
      <SkillsButton sessionId={data.sessionId} busy={working} up={under} />
    </span>
  {/if}
  {#if under === prefs.compactBars && docked('agents')}
    <span class="chip-slot nodrag" data-chip="agents">
      <AgentsButton
        sessionId={data.sessionId}
        {rootId}
        busy={working}
        up={under}
        onopen={() => board?.openAgents(data.sessionId, id)}
      />
    </span>
  {/if}
  {#if under === prefs.compactBars && session}
    <span class="chip-slot nodrag">
      <BrowsersButton
        sessionId={data.sessionId}
        up={under}
        onopen={({ browserId, targetId }) =>
          board?.openBrowser(data.sessionId, id, browserId, targetId)}
      />
    </span>
  {/if}
  {#if under === prefs.compactBars && session?.acp}
    <span class="chip-slot nodrag">
      <EditorServersButton
        sessionId={data.sessionId}
        acp
        busy={working}
        up={under}
      />
    </span>
  {/if}
  {#if under === prefs.compactBars && docked('jobs')}
    <span class="chip-slot nodrag" data-chip="jobs">
      <JobsButton
        sessionId={data.sessionId}
        up={under}
        onopen={(job) => board?.openTerminal(data.sessionId, job, id)}
      />
    </span>
  {/if}
  {#if under === prefs.compactBars && sessionExports.of(data.sessionId)}
    <span class="chip-slot nodrag">
      <ExportButton sessionId={data.sessionId} />
    </span>
  {/if}
{/snippet}
{#snippet context(under: boolean)}
  {#if session && docked('context')}
    <span class="chip-slot nodrag" data-chip="context">
      <ContextChip
        {session}
        usage={reading?.usage ?? null}
        entries={reading?.entries ?? []}
        down={!under}
      />
    </span>
  {/if}
{/snippet}
{#snippet terminal()}
  {#if session}
    <Button
      variant="ghost"
      size="sm"
      icon="terminal"
      class="nodrag"
      label="Open a terminal in {place(session.workspace)}"
      title="Open a terminal in {session.workspace}"
      onclick={() =>
        board?.openPty({
          cwd: session.workspace,
          sessionId: data.sessionId,
          parent: id,
        })}
    />
  {/if}
{/snippet}
{#snippet bar()}{@render chips(false)}{/snippet}
{#snippet menu()}
  <SessionMarks {session} />
  {#if session && !target.machine && sessions.mesh.peers.size}
    <button class="item" role="menuitem" onclick={() => (replicate = true)}>
      <Icon name="copy" />offline copies…
    </button>
  {/if}
  <button
    class="item"
    role="menuitem"
    onclick={() => board?.openExtensions(data.sessionId, id)}
  >
    <Icon name="plug" />extensions
  </button>
  <button class="item" role="menuitem" onclick={() => copyText(target.id)}>
    <Icon name="copy" />copy session id
  </button>
  {#if serviceEnabled('export', data.sessionId)}
    <button
      class="item"
      role="menuitem"
      onclick={() => sessionExports.open(data.sessionId)}
    >
      <Icon name="file-archive" />export this session
    </button>
  {/if}
{/snippet}
{#snippet below()}{@render chips(
    true,
  )}{#if prefs.compactBars}{@render terminal()}{/if}{/snippet}
{#snippet resting()}{@render context(true)}{/snippet}

<WindowFrame
  {id}
  selected={!!selected}
  unread={notifications.unread.has(data.sessionId)}
  attention={notifications.flashing.has(data.sessionId)}
  title={sessions.mesh.title(data.sessionId, copy?.name ?? session?.name)}
  place={session ? place(session.workspace) : undefined}
  menu={blocked ? undefined : menu}
  meta={blocked || prefs.compactBars ? undefined : bar}
  tools={blocked || prefs.compactBars ? undefined : terminal}
>
  {#if blocked || session || !missing}
    <SessionChat
      sessionId={data.sessionId}
      {session}
      windowId={id}
      chips={raised ? undefined : below}
      glance={rests ? resting : undefined}
      {rests}
      onusage={(next, items) =>
        sessions.recordReading(data.sessionId, next, items)}
      onopen={opened}
    />
  {:else}
    <p class="gone">
      <span aria-hidden="true">(・_・;)</span> this session is no longer on the daemon
    </p>
  {/if}
</WindowFrame>
{#if replicate}
  <ReplicaDialog
    sessionId={data.sessionId}
    onclose={() => (replicate = false)}
  />
{/if}

<style>
  .chip-slot {
    display: contents;
  }

  .gone {
    margin: var(--space-7);
    color: var(--muted);
  }
</style>
