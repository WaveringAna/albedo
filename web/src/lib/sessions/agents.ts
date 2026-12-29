import { listFamily, listStarted, type Session } from '../api';
import { FAMILY_MS, familyDelay } from '../transcript/agentTree';
import { busy } from '../transcript/live.svelte';
import type { IconName } from '../ui/foundation/icons';
import type { SessionState } from './overview';
import { sessions } from './sessions.svelte';
import { pairedTransport } from '../api/transport';
import { doing } from './triage';

// The agents a session started (robot-docs/agent-sessions.md). A family is read whole
// from its root, so a button in any window of it and the overview window show the
// same agents, and they share one read of it rather than each making their own
// (`familyDelay` says how often; a turn starting or ending reads it at once, `pokeFamily`).
// The sessions one session started, which can be roots of their own, are read
// the same way for the rows its chat shows (`watchStarted`).

/** Gets the family, or null when the first read failed and there is nothing to show yet. */
type Listener = (family: Session[] | null) => void;

interface Watch {
  listeners: Set<Listener>;
  /** The newest family read, and its text: a read that changes nothing tells no one. */
  last: Session[] | null;
  signature: string;
  poke: () => void;
  stop: () => void;
}

type Read = (id: string, signal: AbortSignal) => Promise<Session[]>;

const families = new Map<string, Watch>();
const started = new Map<string, Watch>();

function start(id: string, read: Read): Watch {
  let timer: ReturnType<typeof setTimeout>;
  let reading = false;
  let again = false;
  let scheduled = false;
  const abort = new AbortController();
  const watch: Watch = {
    listeners: new Set(),
    last: null,
    signature: '',
    poke: () => {
      if (scheduled) return;
      scheduled = true;
      queueMicrotask(() => {
        scheduled = false;
        if (!abort.signal.aborted) void tick();
      });
    },
    stop: () => {},
  };

  const tick = async () => {
    clearTimeout(timer);
    // A tab that is hidden reads nothing; its return does (`shown`).
    if (document.hidden) return;
    if (reading) {
      again = true;
      return;
    }
    let delay = FAMILY_MS.retry;
    reading = true;
    const family = await read(id, abort.signal).catch(() => null);
    reading = false;
    if (abort.signal.aborted) return;
    if (family) {
      // A session with no live worker (a closed agent) is stamped with the read's own time; that is no change.
      const signature = JSON.stringify(family, (key, value) =>
        key === 'observed_at' ? undefined : value,
      );
      if (signature !== watch.signature) {
        watch.signature = signature;
        watch.last = family;
        sessions.refreshAgents(family);
        for (const listener of watch.listeners) listener(family);
      }
      delay = familyDelay(family, id, busy, busy(sessions.byId.get(id)));
    } else if (!watch.last) {
      for (const listener of watch.listeners) listener(null);
    }
    if (again) {
      again = false;
      delay = 0;
    }
    timer = setTimeout(tick, delay);
  };

  // A tab coming back reads the family now rather than after the long wait.
  const shown = () => !document.hidden && watch.poke();
  document.addEventListener('visibilitychange', shown);
  watch.stop = () => {
    clearTimeout(timer);
    abort.abort();
    document.removeEventListener('visibilitychange', shown);
  };
  if (pairedTransport()) {
    // Starting the chat and its agent button also request a read. One
    // pending refresh serves all of them while the chat restores its text.
    scheduled = true;
    timer = setTimeout(() => {
      scheduled = false;
      void tick();
    }, 1250);
  } else watch.poke();
  return watch;
}

/**
 * Follows a family while something shows it; `on` gets the newest read at
 * once if there is one, and each read that changes something after. Every
 * window of a family shares the one read.
 */
export function watchFamily(rootId: string, on: Listener): () => void {
  return follow(families, rootId, listFamily, on);
}

/** Follows the sessions a session started, children and peers, as `watchFamily` does a family. */
export function watchStarted(sessionId: string, on: Listener): () => void {
  return follow(started, sessionId, listStarted, on);
}

function follow(
  watches: Map<string, Watch>,
  id: string,
  read: Read,
  on: Listener,
): () => void {
  let watch = watches.get(id);
  if (!watch) watches.set(id, (watch = start(id, read)));
  watch.listeners.add(on);
  if (watch.last) on(watch.last);
  const mine = watch;
  return () => {
    mine.listeners.delete(on);
    if (!mine.listeners.size) {
      mine.stop();
      if (watches.get(id) === mine) watches.delete(id);
    }
  };
}

/** Reads a family now, if anything is following it. */
export function pokeFamily(rootId: string) {
  families.get(rootId)?.poke();
}

/** Reads the sessions a session started now, if anything is following them. */
export function pokeStarted(sessionId: string) {
  started.get(sessionId)?.poke();
}

/** What an agent is doing, in a word. One the person archived is closed out once its turn ends. */
export function stateOf(session: Session): SessionState {
  if (session.closed) return 'closed';
  if (busy(session)) return 'working';
  return session.preferences.archived ? 'closed' : 'idle';
}

/** The icon beside a session's name that says how it is getting on. */
export function markOf(session: Session): IconName {
  if (session.status.blocking_reason) return 'circle-alert';
  return stateOf(session) === 'closed' ? 'circle-check' : 'message-circle';
}

/** The line under a session's name: the obstacle, the work in hand, or the last it said. */
export function sayingOf(session: Session): string {
  const blocked = session.status.blocking_reason;
  if (blocked) return blocked.detail || blocked.code;
  const said = doing(session);
  const state = stateOf(session);
  if (state === 'working') return said || state;
  const word = state === 'closed' && !session.closed ? 'archived' : state;
  return [word, said].filter(Boolean).join(' · ');
}
