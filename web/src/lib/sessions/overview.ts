import type { Artifact, Session } from '../api';

// The overview of what one session started (views/AgentsView.svelte): which
// group each session is listed in, in what order, and what it made. Nothing
// here reads the daemon or the page, so the tests run it alone.

export type SessionState = 'working' | 'idle' | 'closed';

export interface OverviewRow {
  session: Session;
  /** The agent it hangs under, when that is not the session the overview is of. */
  parent: Session | undefined;
  artifacts: Artifact[];
}

export interface OverviewGroup {
  state: SessionState;
  rows: OverviewRow[];
}

/** Agents below a session and the peers it started, each once; the family's copy wins. */
export function gather(below: Session[], started: Session[]): Session[] {
  const found = new Map(below.map((session) => [session.id, session]));
  for (const session of started)
    if (!found.has(session.id)) found.set(session.id, session);
  return [...found.values()];
}

function latest(session: Session): number {
  return Date.parse(session.activity_at ?? session.created_at ?? '') || 0;
}

/**
 * The groups that have a session in them, working first and closed last. In
 * each, a blocked session leads, then the one that moved last. A session in
 * `held` keeps the place it has there, so no row moves under the pointer.
 */
export function overviewGroups(
  sessions: Session[],
  options: {
    state: (session: Session) => SessionState;
    query?: string;
    artifacts?: Artifact[];
    held?: readonly string[];
  },
): OverviewGroup[] {
  const { state, query = '', artifacts = [], held = [] } = options;
  const byId = new Map(sessions.map((session) => [session.id, session]));
  const made = new Map<string, Artifact[]>();
  for (const artifact of artifacts) {
    const list = made.get(artifact.session_id);
    if (list) list.push(artifact);
    else made.set(artifact.session_id, [artifact]);
  }
  const places = new Map(held.map((id, at) => [id, at]));
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);

  const rows = sessions
    .map((session) => ({
      session,
      parent: session.parent_id ? byId.get(session.parent_id) : undefined,
      artifacts: made.get(session.id) ?? [],
    }))
    .filter((row) => {
      const text = [
        row.session.name,
        row.session.model,
        ...row.artifacts.map((artifact) => artifact.title),
      ]
        .join('\n')
        .toLowerCase();
      return words.every((word) => text.includes(word));
    })
    .sort((a, b) => {
      const [first, second] = [a, b].map((row) => places.get(row.session.id));
      if (first !== undefined && second !== undefined) return first - second;
      return (
        Number(!!b.session.status.blocking_reason) -
          Number(!!a.session.status.blocking_reason) ||
        latest(b.session) - latest(a.session) ||
        a.session.id.localeCompare(b.session.id)
      );
    });
  return (['working', 'idle', 'closed'] as const)
    .map((group) => ({
      state: group,
      rows: rows.filter((row) => state(row.session) === group),
    }))
    .filter((group) => group.rows.length);
}
