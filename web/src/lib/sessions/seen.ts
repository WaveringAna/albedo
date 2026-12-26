import type { HistoryEntry } from '../api';
import type { Block, Group } from '../transcript/transcript.svelte';

// How far each chat has been read, so text that arrives while nobody looks at
// it can be marked new when they come back. Kept by session in this browser:
// in memory for its other windows, and in localStorage for its next visit.

const KEY = 'albedo.seen.v1:';
/** A chat unread this long opens unmarked; the session may be gone. */
const STALE_MS = 30 * 24 * 60 * 60 * 1000;

/** What had been shown when a chat was last looked at. */
export interface Seen {
  /** The last history position shown. */
  position: number;
  /** How much reply text was streaming after it, in characters. */
  text: number;
  /** How many stretches of thinking were streaming after it. */
  thoughts: number;
  /** The calls running after it, by the model's id for each. */
  calls: string[];
}

interface Shown {
  entries: readonly HistoryEntry[];
  live: readonly { after: number; kind: 'text' | 'thinking'; text: string }[];
  progress: readonly { call: string }[];
}

/** What a chat showing all of this has shown. */
export function seenIn({ entries, live, progress }: Shown): Seen {
  const seen: Seen = {
    // History past the start of live output is held back until it replaces it.
    position: Math.min(
      entries.at(-1)?.position ?? 0,
      live[0]?.after ?? Infinity,
    ),
    text: 0,
    thoughts: 0,
    calls: progress.map((item) => item.call),
  };
  for (const item of live) {
    const length = item.text.trim().length;
    if (item.kind === 'text') seen.text += length;
    else if (length) seen.thoughts++;
  }
  return seen;
}

/** Where each entry landed, by id. A finished call landed where it began. */
export function landings(
  entries: readonly HistoryEntry[],
): Map<string, number> {
  const calls = new Map<string, number>();
  const found = new Map<string, number>();
  for (const entry of entries) {
    const call = entry.tool?.tool_call_id;
    if (call && !calls.has(call)) calls.set(call, entry.position);
    found.set(entry.id, (call && calls.get(call)) || entry.position);
  }
  return found;
}

/**
 * The key of the first group holding something `seen` did not, or null. A
 * reply that grew counts, as does a stretch of work that is new from its first
 * step. Your own messages, sign-offs and more steps on work already shown do
 * not.
 */
export function firstUnseen(
  groups: readonly Group[],
  landed: ReadonlyMap<string, number>,
  seen: Seen,
): string | null {
  let { text, thoughts } = seen;
  const calls = new Set(seen.calls);
  const fresh = (block: Block): boolean => {
    const streaming = block.key.startsWith('live:');
    const position = streaming ? Infinity : (landed.get(block.key) ?? 0);
    if (position <= seen.position) return false;
    switch (block.kind) {
      case 'assistant': {
        // Text that was streaming is the first to land after what was shown.
        const length = block.text.trim().length;
        const grown = length > text;
        text = Math.max(0, text - length);
        return grown;
      }
      case 'thinking':
        return thoughts-- <= 0;
      case 'tool':
        return !calls.has(block.entry.tool?.tool_call_id ?? '');
      case 'user':
        return !!block.mail || block.from !== null;
      case 'note':
        return true;
      default:
        return false;
    }
  };
  for (const group of groups) {
    // Sessions it started follow the step that started them, which counts.
    if (group.kind === 'started') continue;
    if (group.kind !== 'work') {
      if (fresh(group)) return group.key;
      continue;
    }
    // Every step is read, since each takes its share of what was streaming.
    const [first] = group.steps.map(fresh);
    if (first) return group.key;
  }
  return null;
}

/** The one that has read further. */
function further(a: Seen | null, b: Seen | null): Seen | null {
  if (!a || !b) return a ?? b;
  if (a.position !== b.position) return a.position > b.position ? a : b;
  return a.text >= b.text ? a : b;
}

const memory = new Map<string, Seen>();

function saved(session: string): Seen | null {
  try {
    const value = JSON.parse(localStorage.getItem(KEY + session) ?? 'null');
    return typeof value?.position === 'number' &&
      typeof value.text === 'number' &&
      typeof value.thoughts === 'number' &&
      Array.isArray(value.calls)
      ? value
      : null;
  } catch {
    return null;
  }
}

/** Drops the places in chats nobody came back to. */
function prune() {
  for (const key of Object.keys(localStorage)) {
    if (!key.startsWith(KEY)) continue;
    const at = JSON.parse(localStorage.getItem(key) ?? 'null')?.at;
    if (!(Date.now() - at < STALE_MS)) localStorage.removeItem(key);
  }
}

/** How far `session` was read in any window of this browser, or null if it never was. */
export function lastSeen(session: string): Seen | null {
  return further(memory.get(session) ?? null, saved(session));
}

export function recordSeen(session: string, seen: Seen) {
  memory.set(session, seen);
}

/** Keeps what was recorded for the next visit. */
export function saveSeen(session: string) {
  const seen = lastSeen(session);
  if (!seen) return;
  try {
    prune();
    localStorage.setItem(
      KEY + session,
      JSON.stringify({ ...seen, at: Date.now() }),
    );
  } catch {}
}
