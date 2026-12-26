import { sendMessage, uuidv7 } from '../api';
import { artifacts } from '../runtime/artifacts.svelte';
import { sessions } from './sessions.svelte';
import type { Board, NoteWindow } from '../board/board.svelte';
import { place } from '../ui/format';
import { prefs } from '../ui/prefs.svelte';
import { tidy } from '../ui/quote';

// Sending notes: each says what it was tied to, then what was written. Notes
// for one session go as one message, after whatever the person typed; a note
// tied to a chat window itself is just a message, written somewhere roomier,
// and one tied to an artifact says which artifact and version it is about,
// and which part of its page.

function quoted(quote: string): string {
  return tidy(quote)
    .split('\n')
    .map((line) => `> ${line}`)
    .join('\n');
}

/** Which artifact a window shows, and the version: the one tied to, else the one on screen. */
function artifactOf(board: Board, window: string, version?: number): string {
  const info = board.artifactWindowInfo(window);
  if (!info) return 'the artifact';
  const shown = artifacts.get(info.artifact);
  const at = version ?? info.version ?? shown?.version;
  return `the artifact “${shown?.title ?? info.artifact}”${at ? ` (v${at})` : ''}`;
}

function part(board: Board, note: NoteWindow): string {
  const { target, text } = note.data;
  if (!target) return text.trim();
  if (target.kind === 'window') {
    return board.artifactWindowInfo(target.window)
      ? `On ${artifactOf(board, target.window)}:\n\n${text.trim()}`
      : text.trim();
  }
  if (target.kind === 'element' || target.kind === 'passage')
    return `On ${artifactOf(board, target.window, target.version)}, at \`${target.selector}\`:\n${quoted(target.quote)}\n\n${text.trim()}`;
  if (target.kind === 'entry' || target.kind === 'text')
    return `On this:\n${quoted(target.quote)}\n\n${text.trim()}`;
  const lines =
    target.start === target.end
      ? `${target.start}`
      : `${target.start}-${target.end}`;
  return `${target.path}:${lines}${target.side === 'deletions' ? ' (removed lines)' : ''}\n\`\`\`diff\n${target.quote}\n\`\`\`\n${text.trim()}`;
}

/** What a window on the board is called where a note names it. */
export function windowName(board: Board, window: string): string {
  const node = board.windowSummary(window);
  if (node.kind === 'closed') return 'a closed window';
  if (node.kind === 'settings') return 'the settings window';
  if (node.kind === 'usage') return 'the usage window';
  if (node.kind === 'stats') return 'the stats window';
  const sid = node.sessionId;
  const name =
    (sid ? sessions.byId.get(sid)?.name : undefined) || 'untitled session';
  if (node.kind === 'artifact')
    return `the artifact “${artifacts.get(node.artifact!)?.title ?? '…'}”`;
  if (node.kind === 'display') return `“${node.title || 'display'}” in ${name}`;
  if (node.kind === 'trace') return `the trace of ${name}`;
  if (node.kind === 'agents') return `the sessions ${name} started`;
  if (node.kind === 'extensions') return `the extensions of ${name}`;
  if (node.kind === 'chip')
    return `the ${node.chip === 'model' ? 'context' : node.chip} of ${name}`;
  if (node.kind === 'browser') return `the browser of ${name}`;
  if (node.kind === 'pty')
    return node.cwd
      ? `the terminal in ${place(node.cwd)}`
      : `the terminal of ${name}`;
  return node.kind === 'review'
    ? `the review of ${name}`
    : node.kind === 'terminal'
      ? `a terminal of ${name}`
      : name;
}

/** Whether a note can be sent: it has words and is tied into some session. */
export function sendable(board: Board, note: NoteWindow): boolean {
  return (
    !!note.data.text.trim() &&
    !!note.data.target &&
    !!board.sessionOf(note.data.target.window)
  );
}

/**
 * The notes waiting to go with a session's next message, ones kept `alone`
 * among them: unsent, written, tied into any of its windows. Notes on the
 * chat itself come first, then each other window's in board order, each
 * window's from the top.
 */
export function drafts(
  board: Pick<Board, 'list' | 'sessionOf' | 'placedOf' | 'floats'>,
  session: string,
): NoteWindow[] {
  const order = (window: string) => {
    const index = board.list.findIndex((node) => node.id === window);
    return board.list[index]?.type === 'session' ? -1 : index;
  };
  const at = (note: NoteWindow) =>
    board.placedOf(note.id) ??
    board.floats.find((float) => float.tile.window === note.id) ?? {
      x: 0,
      y: 0,
    };
  return board.list
    .filter(
      (node): node is NoteWindow =>
        node.type === 'note' &&
        !node.data.sent &&
        !!node.data.text.trim() &&
        !!node.data.target &&
        board.sessionOf(node.data.target.window) === session,
    )
    .sort(
      (a, b) =>
        order(a.data.target!.window) - order(b.data.target!.window) ||
        at(a).y - at(b).y ||
        at(a).x - at(b).x,
    );
}

/** One message: an opening line, then each note with what it is on. */
export function compose(board: Board, notes: NoteWindow[], lead = ''): string {
  return [lead.trim(), ...notes.map((note) => part(board, note))]
    .filter(Boolean)
    .join('\n\n');
}

/** Marks sent notes as sent, or closes them when `prefs.closeNotes` is on. */
export function finishNotes(board: Board, notes: NoteWindow[]): void {
  for (const note of notes) {
    if (prefs.closeNotes) board.remove(note.id);
    else board.updateNote(note.id, { sent: true, alone: false });
  }
}

/** Sends notes, one message per session, with an optional opening line; marks them sent. */
export async function sendNotes(
  board: Board,
  notes: NoteWindow[],
  lead = '',
): Promise<void> {
  const bySession = new Map<string, NoteWindow[]>();
  for (const note of notes.filter((candidate) => sendable(board, candidate))) {
    const session = board.sessionOf(note.data.target!.window)!;
    bySession.set(session, [...(bySession.get(session) ?? []), note]);
  }
  for (const [session, group] of bySession) {
    await sendMessage(session, uuidv7(), compose(board, group, lead));
    finishNotes(board, group);
  }
}

/** Sends every note waiting on the board that is not kept alone, one message per session. */
export function sendAllNotes(board: Board): Promise<void> {
  return sendNotes(
    board,
    board
      .notedSessions()
      .flatMap((session) =>
        drafts(board, session).filter((note) => !note.data.alone),
      ),
  );
}
