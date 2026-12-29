import type { IdleWatch } from '../api/stream';
import type { ContentPart, HistoryEntry, Session } from '../api';

// The board layout has its own store. This replaceable snapshot contains only
// enough durable rows to draw recently opened windows while their follows start.
const key = 'albedo.workspace.v1';
const maxAge = 24 * 60 * 60 * 1000;
const maxChars = 512 * 1024;
const maxTail = 64 * 1024;
const maxEntries = 32;
const maxSessions = 24;
export { maxSessions as workspaceSessionLimit };

type Summaries = { list: Session[]; agents: Session[] };
type Tail = {
  id: string;
  at: number;
  entries: HistoryEntry[];
  watch?: IdleWatch;
  more: boolean;
  failures: Record<string, { text: string; detail: string }>;
};
type Workspace = {
  owner: string;
  summaries?: Summaries & { at: number; filter: string };
  tails: Tail[];
};

let current: Workspace | undefined;
let signerKey: string;
let pending: ReturnType<typeof setTimeout> | undefined;

function fresh(at: number) {
  const age = Date.now() - at;
  return Number.isFinite(at) && age >= 0 && age < maxAge;
}

function validPart(part: ContentPart, session: string) {
  switch (part?.kind) {
    case 'text':
      return typeof part.text === 'string';
    case 'json':
      return typeof part.field === 'string';
    case 'reference':
      return (
        typeof part.reference?.field === 'string' &&
        typeof part.reference.url === 'string' &&
        !/%(?![A-Fa-f0-9]{2})/.test(part.reference.url) &&
        part.reference.url.startsWith(
          `/sessions/${session}/history/content?entries=`,
        )
      );
    case 'image':
      return (
        typeof part.image?.mime_type === 'string' &&
        typeof part.image.reference?.url === 'string' &&
        part.image.reference.url.startsWith(`/sessions/${session}/history/`)
      );
    default:
      return false;
  }
}

function validTail(tail: Tail): boolean {
  if (
    !tail ||
    typeof tail.id !== 'string' ||
    !/^[\w-]+$/.test(tail.id) ||
    !fresh(tail.at) ||
    typeof tail.more !== 'boolean' ||
    !Array.isArray(tail.entries) ||
    !tail.entries.length ||
    tail.entries.length > maxEntries ||
    !tail.failures ||
    !Object.values(tail.failures).every(
      (f) => typeof f?.text === 'string' && typeof f.detail === 'string',
    )
  )
    return false;
  const seen = new Set<string>();
  let last = 0;
  for (const row of tail.entries) {
    if (
      !row ||
      typeof row.id !== 'string' ||
      seen.has(row.id) ||
      !Number.isSafeInteger(row.position) ||
      row.position < last ||
      ![
        'user',
        'assistant',
        'thinking',
        'tool',
        'note',
        'continuation',
        'compaction',
        'image_fit',
      ].includes(row.kind) ||
      typeof row.content_complete !== 'boolean' ||
      !Array.isArray(row.content) ||
      !row.content.every((part) => validPart(part, tail.id)) ||
      (row.files != null &&
        (!Array.isArray(row.files) ||
          !row.files.every(
            (file) =>
              typeof file?.name === 'string' &&
              Number.isSafeInteger(file.size) &&
              file.size >= 0,
          ))) ||
      (row.mail && typeof row.mail.sender_label !== 'string') ||
      (row.tool && typeof row.tool.name !== 'string')
    )
      return false;
    last = row.position;
    seen.add(row.id);
  }
  return true;
}

function validSummary(row: Session) {
  return (
    typeof row?.id === 'string' &&
    /^[\w-]+$/.test(row.id) &&
    typeof row.name === 'string' &&
    typeof row.workspace === 'string' &&
    typeof row.location?.path === 'string' &&
    typeof row.status?.phase === 'string' &&
    typeof row.preferences?.pinned === 'boolean' &&
    typeof row.preview?.text === 'string' &&
    Array.isArray(row.activity?.lines) &&
    Array.isArray(row.current_progress)
  );
}

/** Called only after the companion has accepted this signer's grant. */
export function openWorkspace(owner: string, storageKey: string) {
  if (current?.owner === owner) return;
  clearTimeout(pending);
  pending = undefined;
  signerKey = storageKey;
  current = { owner, tails: [] };
  try {
    if (localStorage.getItem(signerKey) !== owner) return;
    const raw = localStorage.getItem(key);
    if (!raw) return;
    if (raw.length <= maxChars) {
      const saved: Workspace = JSON.parse(raw);
      if (saved?.owner === owner && Array.isArray(saved.tails)) {
        current.tails = saved.tails.filter(validTail).slice(0, maxSessions);
        const s = saved.summaries;
        if (
          s &&
          fresh(s.at) &&
          Array.isArray(s.list) &&
          Array.isArray(s.agents) &&
          s.list.length + s.agents.length <= maxSessions &&
          s.list.every(validSummary) &&
          s.agents.every(validSummary)
        )
          current.summaries = s;
        if (
          current.tails.length !== saved.tails.length ||
          current.summaries !== s
        )
          schedule();
        return;
      }
    }
    localStorage.removeItem(key);
  } catch {
    // Discard unreadable JSON. A blocked store may also reject removal.
    forgetWorkspace();
    current = { owner, tails: [] };
  }
}

export function forgetWorkspace() {
  current = undefined;
  clearTimeout(pending);
  pending = undefined;
  try {
    localStorage.removeItem(key);
  } catch {
    /* storage blocked */
  }
}

function schedule() {
  pending ??= setTimeout(flushWorkspace, 200);
}

export function flushWorkspace() {
  if (!pending || !current) return;
  clearTimeout(pending);
  pending = undefined;
  try {
    // Another tab may have replaced the pairing before this page saw its event.
    if (localStorage.getItem(signerKey) !== current.owner) return;
    let data = JSON.stringify(current);
    while (data.length > maxChars && current.tails.length) {
      current.tails.pop();
      data = JSON.stringify(current);
    }
    if (data.length > maxChars) return forgetWorkspace();
    localStorage.setItem(key, data);
  } catch {
    // Leave room for the user's layout and drafts when the origin fills up.
    forgetWorkspace();
  }
}

export function readSummaries(filter: string): Summaries {
  const saved = current?.summaries;
  return saved?.filter === filter && fresh(saved.at)
    ? saved
    : { list: [], agents: [] };
}

// getSession returns more than a summary. Do not persist the queue, active
// output, shell commands, prompt bodies or any new fields it acquires.
function summary(s: Session): Session {
  return {
    id: s.id,
    name: s.name,
    automatic_name: s.automatic_name,
    configuration_etag: s.configuration_etag,
    assistant_name: s.assistant_name,
    workspace: s.workspace,
    location: s.location,
    root_id: s.root_id,
    parent_id: s.parent_id,
    role: s.role,
    address: s.address,
    depth: s.depth,
    closed: s.closed,
    preferences: s.preferences,
    created_at: s.created_at,
    activity_at: s.activity_at,
    provider_profile: s.provider_profile,
    model: s.model,
    effort: s.effort,
    tier: s.tier,
    fast: s.fast,
    cyber_access: s.cyber_access,
    status: s.status,
    preview: s.preview,
    activity: {
      ...s.activity,
      lines: [],
      current_request: null,
      latest_progress: null,
    },
    current_progress: [],
    cursor: s.cursor,
    moved: s.moved,
    move_pending: s.move_pending,
  };
}

export function writeSummaries(filter: string, { list, agents }: Summaries) {
  if (!current) return;
  const rows = list.slice(0, maxSessions).map(summary);
  current.summaries = {
    filter,
    at: Date.now(),
    list: rows,
    agents: agents.slice(0, maxSessions - rows.length).map(summary),
  };
  schedule();
}

export function evictSession(id: string) {
  if (!current) return;
  current.tails = current.tails.filter((t) => t.id !== id);
  const s = current.summaries;
  if (s) {
    s.list = s.list.filter((row) => row.id !== id);
    s.agents = s.agents.filter((row) => row.id !== id);
  }
  schedule();
}

export function readTail(id: string) {
  return current?.tails.find((t) => t.id === id && fresh(t.at));
}

// A tool may have been expanded when the tab closed. Keep its identity and
// the fields the content route can restore, never the expanded payload.
function forStorage(session: string, row: HistoryEntry): HistoryEntry {
  if (row.kind !== 'tool') return row;
  const content = row.content.map((part): ContentPart => {
    if (part.kind === 'reference' || part.kind === 'image') return part;
    const field = part.kind === 'json' ? part.field : part.kind;
    const url = `/sessions/${session}/history/content?entries=${encodeURIComponent(row.id + ':' + field)}`;
    return { kind: 'reference', reference: { url, field, bytes: 0 } };
  });
  return { ...row, content, content_complete: false };
}

export function writeTail(
  id: string,
  rows: HistoryEntry[],
  more: boolean,
  failures: Tail['failures'],
  watch?: IdleWatch,
) {
  if (!current || !rows.length) return;
  const tail: Tail = { id, at: Date.now(), entries: [], more, failures: {} };
  let chars = 0;
  let i = rows.length;
  // A position can name several calls. The before cursor cannot recover
  // half a position, so admit the whole group or leave it for scrollback.
  while (i > 0 && tail.entries.length < maxEntries) {
    let start = i - 1;
    while (start && rows[start - 1].position === rows[i - 1].position) start--;
    if (i - start + tail.entries.length > maxEntries) break;
    const group = rows.slice(start, i);
    if (
      group.some(
        (row) => row.kind === 'shell_command' || row.tool?.status === 'running',
      )
    )
      break;
    const saved = group.map((row) => forStorage(id, row));
    chars += JSON.stringify(saved).length;
    if (chars > maxTail) break;
    tail.entries.unshift(...saved);
    i = start;
  }
  tail.more ||= i > 0;
  if (watch && watch.position === rows.at(-1)?.position) tail.watch = watch;
  for (const row of tail.entries) {
    if (row.turn_id && failures[row.turn_id])
      tail.failures[row.turn_id] = failures[row.turn_id];
  }
  current.tails = current.tails.filter((t) => t.id !== id);
  if (tail.entries.length && JSON.stringify(tail).length <= maxTail)
    current.tails.unshift(tail);
  current.tails.length = Math.min(current.tails.length, maxSessions);
  schedule();
}
