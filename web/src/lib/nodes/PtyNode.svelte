<script lang="ts">
  import type { PtyWindow, WindowProps } from '../board/board.svelte';
  import type { TerminalReady } from '../runtime/terminals.svelte';
  import { mesh } from '../pairing/mesh.svelte';
  import Button from '../ui/parts/Button.svelte';
  import { place } from '../ui/format';
  import { shells, windowTitle } from '../tiles/title';
  import Badge from '../ui/parts/Badge.svelte';
  import PtyView from '../views/PtyView.svelte';
  import WindowFrame from './WindowFrame.svelte';

  let { id, data, selected }: WindowProps<PtyWindow> = $props();

  let ready = $state<TerminalReady | null>(null);
  let exitCode = $state<number | null>(null);
  let attached = $state('');
  const pending = $derived(data.shared && attached !== data.terminalId);

  const cwd = $derived(ready?.cwd ?? data.cwd ?? '');
  const shell = $derived(ready?.shell ?? 'sh');
  const running = $derived(ready ? ready.state === 'running' : true);
  const title = $derived(
    mesh.title(data.terminalId, windowTitle({ type: 'pty', data })),
  );
</script>

<WindowFrame {id} selected={!!selected} {title}>
  {#snippet meta()}
    {#if cwd}
      <span class="place" title={cwd}>
        <span class="place-text">{place(cwd)}</span>
      </span>
    {/if}
    {#if ready}
      <span
        class="status"
        title={running
          ? `${shell} running`
          : `exited with code ${exitCode ?? 0}`}
      >
        <Badge tone={running ? 'success' : 'danger'} dot>
          {running ? shell : `exit ${exitCode ?? 0}`}
        </Badge>
      </span>
    {/if}
  {/snippet}

  {#if pending}
    <div class="attach">
      <Button icon="terminal" onclick={() => (attached = data.terminalId)}>
        connect to terminal
      </Button>
      <span>if the shell is gone, this starts a new one.</span>
    </div>
  {:else}
    <PtyView
      terminalId={data.terminalId}
      cwd={data.shared ? undefined : data.cwd}
      sessionId={data.sessionId}
      windowId={id}
      onready={(found) => {
        ready = found;
        shells.set(found.id, { cwd: found.cwd, shell: found.shell });
      }}
      onexit={(code) => (exitCode = code)}
    />
  {/if}
</WindowFrame>

<style>
  .attach {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: var(--space-4);
    margin: auto;
    padding: var(--space-6);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    text-align: center;
  }

  /* Where the shell runs, drawn as a neutral badge that gives way to the title. */
  .place {
    display: inline-flex;
    flex: 0 1 auto;
    align-items: center;
    min-width: 40px;
    max-width: 160px;
    height: var(--h-xs);
    padding: 0 7px;
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
    background: var(--field);
    border-radius: var(--r-full);
  }

  .place-text {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }

  .status {
    display: inline-flex;
    flex: none;
  }
</style>
