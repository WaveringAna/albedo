<script lang="ts">
  import type { SelectedLineRange } from '@pierre/diffs';
  import { diffKey, diffs, quoteLines } from '../sessions/anchors';
  import { sendMessage, uuidv7 } from '../api';
  import type { ReviewWindow, WindowProps } from '../board/board.svelte';
  import { windowBoard } from '../board/boards.svelte';
  import type { ChangedFile } from '../transcript/changeset';
  import { sendNotes } from '../sessions/notes';
  import { sessions } from '../sessions/sessions.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Textarea from '../ui/parts/Textarea.svelte';
  import DiffClient from '../views/DiffClient.svelte';
  import WindowFrame from './WindowFrame.svelte';

  // The session's diff client as a window on the canvas. The margin beside
  // any line (drag for several), in a diff or a file, leaves a note out on
  // the canvas beside the window, tied to those lines; "send review" sends
  // every note tied into this window as one message.
  let { id, data, selected }: WindowProps<ReviewWindow> = $props();
  const session = $derived(sessions.byId.get(data.sessionId));

  let files = $state.raw<ChangedFile[] | null>(null);
  let node = $state<HTMLElement>();
  let summary = $state('');
  let sending = $state(false);
  let problem = $state('');
  // Where the last press in the window was, so a note lands level with the line it came from.
  let pointerY = 0;

  const getBoard = windowBoard();
  const board = $derived(getBoard());
  const notes = $derived(board?.notesOn(id) ?? []);
  const waiting = $derived(
    notes.filter((note) => !note.data.sent && note.data.text.trim()),
  );
  const added = $derived(
    files?.reduce((sum, file) => sum + file.added, 0) ?? 0,
  );
  const removed = $derived(
    files?.reduce((sum, file) => sum + file.removed, 0) ?? 0,
  );

  /** Leaves a note beside the window, level with the lines it is about. */
  function comment(path: string, change: number, range: SelectedLineRange) {
    const active = board;
    const known = diffs.get(diffKey(id, path, change));
    if (!active || !node || !known) return;
    const side = range.endSide ?? range.side ?? 'additions';
    const [start, end] =
      range.start <= range.end
        ? [range.start, range.end]
        : [range.end, range.start];
    active.noteBeside(
      {
        kind: 'lines',
        window: id,
        path,
        change,
        side,
        start,
        end,
        quote: quoteLines(known.diff, side, start, end),
      },
      pointerY - 16,
    );
  }

  async function send() {
    const active = board;
    if (!active || (!waiting.length && !summary.trim())) return;
    sending = true;
    problem = '';
    try {
      if (waiting.length)
        await sendNotes(
          active,
          waiting,
          `Review of your changes:${summary.trim() ? `\n\n${summary.trim()}` : ''}`,
        );
      else
        await sendMessage(
          data.sessionId,
          uuidv7(),
          `Review of your changes:\n\n${summary.trim()}`,
        );
      summary = '';
    } catch (failure) {
      problem = String((failure as Error).message ?? failure);
    } finally {
      sending = false;
    }
  }

  const counts = $derived.by(() => {
    const byPath = new Map<string, number>();
    for (const note of notes) {
      const target = note.data.target;
      if (target?.kind === 'lines' && !note.data.sent)
        byPath.set(target.path, (byPath.get(target.path) ?? 0) + 1);
    }
    return byPath;
  });

  function count(path: string) {
    return counts.get(path) ?? 0;
  }
</script>

<div
  class="review-node"
  bind:this={node}
  onpointerdowncapture={(event) => (pointerY = event.clientY)}
>
  <WindowFrame
    {id}
    selected={!!selected}
    title="changes · {sessions.mesh.title(data.sessionId, session?.name)}"
  >
    {#snippet meta()}
      {#if files}
        <span>{files.length} {files.length === 1 ? 'file' : 'files'}</span>
        <span class="counts">
          <span class="added">+{added}</span>
          <span class="removed">−{removed}</span>
        </span>
      {/if}
    {/snippet}

    <div class="review">
      <DiffClient
        sessionId={data.sessionId}
        workspace={session?.workspace ?? ''}
        turn={data.turnId ? { turnId: data.turnId, from: data.from } : null}
        scope={data.scope ?? (data.turnId ? 'turn' : 'uncommitted')}
        onscope={(scope) => board?.setReviewScope(id, scope)}
        jump={data.jump}
        keyOf={(path, change) => diffKey(id, path, change)}
        oncomment={comment}
        {count}
        onfiles={(found) => (files = found)}
      />
    </div>
    {#if files?.length || waiting.length}
      <footer class="send">
        <Textarea
          compact
          aria-label="overall review"
          bind:value={summary}
          rows={1}
          placeholder={waiting.length
            ? 'overall, optional'
            : 'overall, or + beside a line to leave a note'}
          onkeydown={(event) =>
            event.key === 'Escape' && event.currentTarget.blur()}
        />
        {#if problem}<span class="problem" title={problem}>not sent</span>{/if}
        <Button
          variant="primary"
          disabled={!waiting.length && !summary.trim()}
          busy={sending}
          onclick={send}
        >
          send review{waiting.length ? ` ${waiting.length}` : ''}
        </Button>
      </footer>
    {/if}
  </WindowFrame>
</div>

<style>
  .review-node {
    position: relative;
    display: flex;
    width: 100%;
    height: 100%;
  }
  .review {
    flex: 1;
    min-height: 0;
  }
  .counts {
    font-variant-numeric: tabular-nums;
  }
  .added {
    color: var(--success);
  }
  .removed {
    color: var(--danger);
  }
  .send {
    display: flex;
    align-items: flex-end;
    gap: var(--space-4);
    padding: var(--space-5) var(--space-6);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    border-top: 1px solid var(--line);
  }
  .send :global(.textarea) {
    flex: 1;
    max-height: 140px;
  }
  .problem {
    align-self: center;
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
</style>
