import type { Session } from '../api';

// The agents of a family as a list below one session, with nothing but the
// sessions themselves to go on, how often to read them, and where the sessions
// a session started go in its transcript.

const oldestFirst = (a: Session, b: Session) =>
  (a.created_at ?? '').localeCompare(b.created_at ?? '') ||
  a.id.localeCompare(b.id);

function pushMap<K, V>(map: Map<K, V[]>, key: K, value: V) {
  let list = map.get(key);
  if (!list) map.set(key, (list = []));
  list.push(value);
}

/** Each parent's children, oldest first. */
function childrenOf(family: Session[]): Map<string, Session[]> {
  const children = new Map<string, Session[]>();
  for (const session of [...family].sort(oldestFirst)) {
    if (session.parent_id) pushMap(children, session.parent_id, session);
  }
  return children;
}

/** When the agent's latest turn started or ended, in ms; creation stands in for none. */
function latest(session: Session): number {
  return Date.parse(session.activity_at ?? session.created_at ?? '') || 0;
}

/** Every agent below a session, depth first, in `childrenOf` order. */
export function descendants(family: Session[], id: string): Session[] {
  const children = childrenOf(family);
  const found: Session[] = [];
  const walk = (parent: string) => {
    for (const child of children.get(parent) ?? []) {
      found.push(child);
      walk(child.id);
    }
  };
  walk(id);
  return found;
}

/**
 * The agents below a session that have a turn in hand, however deep, the one
 * that moved most recently first.
 */
export function workingBelow(
  family: Session[],
  id: string,
  working: (session: Session) => boolean,
): Session[] {
  return descendants(family, id)
    .filter((agent) => !agent.closed && working(agent))
    .sort((a, b) => latest(b) - latest(a));
}

/**
 * How soon a family is read again, in ms: closely while an agent works or its
 * root has a turn in hand (that is when agents are started), and rarely at
 * rest. The events socket follows only roots, so a family is polled.
 */
export const FAMILY_MS = {
  working: 2000,
  turn: 3000,
  agents: 6000,
  none: 30_000,
  retry: 6000,
};

export function familyDelay(
  family: Session[],
  rootId: string,
  working: (session: Session) => boolean,
  rootWorking: boolean,
): number {
  // The family holds its root, whose turn is the `turn` pace and not an agent working.
  const agents = family.filter((session) => session.id !== rootId);
  if (agents.some(working)) return FAMILY_MS.working;
  if (rootWorking) return FAMILY_MS.turn;
  return agents.length ? FAMILY_MS.agents : FAMILY_MS.none;
}

// The sessions a session started, placed in its transcript. The daemon's
// record of who started whom is the only source, so one an agent spawned in a
// turn and one a click made without a turn read the same.

/** A session another one started, and when, in ms. */
export interface Started {
  id: string;
  at: number;
}

/** What of a transcript's group its place depends on. */
interface GroupPlace {
  kind: string;
  key: string;
  at?: number | null;
  seed?: number;
}

/** The sessions started between two messages, by id. */
export interface StartedGroup {
  kind: 'started';
  key: string;
  ids: string[];
}

/** When a group was written; undefined when it does not say. */
function writtenAt(group: GroupPlace): number | undefined {
  if (group.kind === 'user') return group.at || undefined;
  // A reply still streaming has no time yet: it is newer than everything else.
  if (group.kind === 'assistant')
    return (
      group.at || (group.key.startsWith('live:') ? Number.MAX_VALUE : undefined)
    );
  // A sign-off is seeded by its turn's last moment, so what the turn started
  // stays above it.
  if (group.kind === 'end') return group.seed || undefined;
  return undefined;
}

/**
 * The groups with a row for the sessions started between each two messages:
 * after the work that started them, before the message that followed. Sessions
 * started in one gap share a row, oldest first. While older pages are still to
 * load (`more`), one from before the first message shown is left out, since
 * its place is not loaded.
 */
export function withStarted<G extends GroupPlace>(
  groups: G[],
  started: Started[],
  more: boolean,
): (G | StartedGroup)[] {
  if (!started.length) return groups;
  const waiting = [...started].sort(
    (a, b) => a.at - b.at || a.id.localeCompare(b.id),
  );
  const woven: (G | StartedGroup)[] = [];
  let first = true;
  const place = (before: number) => {
    let count = 0;
    while (count < waiting.length && waiting[count].at < before) count++;
    const ids = waiting.splice(0, count).map((session) => session.id);
    if (ids.length && !(first && more))
      woven.push({ kind: 'started', key: `started:${ids[0]}`, ids });
    first = false;
  };
  for (const group of groups) {
    const at = writtenAt(group);
    if (at !== undefined) place(at);
    woven.push(group);
  }
  place(Infinity);
  return woven;
}
