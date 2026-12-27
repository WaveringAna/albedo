import {
  ApiError,
  dropQueued,
  editInput,
  getShellCommand,
  holdInput,
  readContentBatch,
  readHistory,
  readQueue,
  releaseInput,
  reportCompactionSettled,
  sendContinue,
  sendMessage,
  setSessionFollowActive,
  uploadMedia,
  uuidv7,
  type CompactionProgress,
  type ContentPart,
  type HistoryEntry,
  type MessageImage,
  type Phase,
  type QueueCollection,
  type QueueItem,
  type SkillLoad,
  type ShellCommand,
} from '../api';
import { oneLine, type Trace } from './burst';
import {
  appendLive,
  type Live,
  type LiveFrame,
} from '../ui/foundation/liveText';
import { summarizeJobNote } from '../runtime/job-note';
import {
  attachmentBytes,
  resolve,
  type Attached,
  type AttachedFile,
} from '../chat/attachments';
import { Draft, draftOf } from '../chat/drafts';
import type { Usage } from './context';
import { follow, type SessionBatch } from '../api/stream';
import { sessionKey, sessionTarget } from '../api/transport';
import type { components } from '../api.gen';
import { formatGap, outcome, type Mood } from './moods';
import { withStarted, type Started, type StartedGroup } from './agentTree';
import { isNotWaiting, renewalDelay, waitingSend } from './queueEdit';

// One session's transcript as the chat shows it. Entries arrive as history
// pages; blocks are what the chat draws. Content a page only referenced is
// fetched when needed: messages and shell receipts at once, tool output on opening.

/** Why a turn failed: the error's own words, and all it said. */
type Failure = { text: string; detail: string };

export type Block =
  | {
      kind: 'user';
      key: string;
      text: string;
      images: Picture[];
      /** Cards for the generic files sent, from the payload or the entry's metadata. */
      files: { name: string; size: number }[];
      from: string | null;
      mail?: {
        senderId: string | null;
        /** From a webhook or an extension's channel, not an agent. */
        external: boolean;
        /** A child's answer to its parent. */
        answer: boolean;
      } | null;
      turnType?: HistoryEntry['turn_type'];
      gap: string | null;
      at: number;
      state: 'sending' | 'sent' | 'seen' | 'failed';
      error?: string;
      skill?: string;
    }
  | {
      kind: 'assistant';
      key: string;
      text: string;
      speaker?: string;
      plate: boolean;
      frame?: LiveFrame;
      phase: HistoryEntry['phase'];
      /** When the entry was written; a reply still streaming has none. */
      at?: number;
    }
  | { kind: 'thinking'; key: string; text: string; ms: number | null }
  | {
      kind: 'tool';
      key: string;
      name: string;
      entry: HistoryEntry;
      done: boolean;
      trace?: Trace;
      failed: boolean;
    }
  | {
      kind: 'note';
      key: string;
      text: string;
      title?: string;
      jobSummary?: string;
    }
  | { kind: 'compaction'; key: string; text: string }
  | ({ kind: 'failure'; key: string } & Failure)
  | {
      kind: 'end';
      key: string;
      turnId: string | null;
      from: number;
      mood: Mood;
      seed: number;
      elapsedMs: number;
      tools: number;
      text: string;
      changed: { files: number; added: number; removed: number };
    }
  | {
      kind: 'progress';
      key: string;
      name: string;
      title?: string | null;
      preview: string;
    }
  | { kind: 'shell'; key: string; command: ShellCommand };

/** An artifact a cell made or revised: its id, the version, and its title. */
export interface Made {
  id: string;
  version: number;
  title: string;
}

/** The artifacts a trace says its cell made or revised. */
export function madeIn(trace: Trace | undefined, owner: string): Made[] {
  return (trace?.activities ?? []).flatMap((activity) =>
    activity.kind === 'artifact' && activity.artifact
      ? [
          {
            id: sessionKey(sessionTarget(owner).machine, activity.artifact.id),
            version: activity.artifact.version,
            title: activity.target,
          },
        ]
      : [],
  );
}

/** Content a cell showed with `display()`. */
export interface Displayed {
  entryId: string;
  index: number;
  title: string;
  description: string;
  detail: string;
}

/** The `display` activities a cell's trace recorded, in order. */
export function displayedIn(
  entryId: string,
  trace: Trace | undefined,
): Displayed[] {
  let index = 0;
  return (trace?.activities ?? []).flatMap((activity) =>
    activity.kind === 'display'
      ? [
          {
            entryId,
            index: index++,
            title: activity.title || oneLine(activity.target) || 'content',
            description: activity.description ?? '',
            detail: activity.detail ?? '',
          },
        ]
      : [],
  );
}

// stream notes stay where they arrived across later turns, and after is null until initial load finishes
interface LiveNote {
  id: string;
  origin: string;
  text: string;
  after: number | null;
}

/** A tool call running now, as its progress reports it. */
interface Progress {
  id: string;
  /** The model's id for the call, which its tool_call entry carries too. */
  call: string;
  name: string;
  title?: string | null;
  preview: string;
}

interface Turn {
  id: string | null;
  /** The turn's first history position, where a review starts reading. */
  from: number;
  /** Whether a turn with this id began earlier, before a shell command split it. */
  resumed: boolean;
  start: number;
  last: number;
  tools: number;
  answered: boolean;
  files: Set<string>;
  added: number;
  removed: number;
  /** The turn's last reply, which its copy action copies. */
  text: string;
}

/** What `#read` hands `#tail`: history's blocks, its still-open turn and speaker, and the calls and shell commands it shows. */
interface Read {
  blocks: Block[];
  turn: Turn | null;
  speaker: string;
  called: Set<string>;
  durable: Set<string>;
  notesFrom: number;
}

/**
 * Whether two blocks hold the same values, two levels down: deeper values
 * (an entry's content, a trace's steps) count as the same only when they are
 * the same objects, which they are until the entry is replaced.
 */
function alike(a: unknown, b: unknown, depth = 2): boolean {
  if (Object.is(a, b)) return true;
  if (
    depth === 0 ||
    !a ||
    !b ||
    typeof a !== 'object' ||
    typeof b !== 'object' ||
    Array.isArray(a) !== Array.isArray(b)
  )
    return false;
  const keys = Object.keys(a);
  return (
    keys.length === Object.keys(b).length &&
    keys.every((key) =>
      alike(
        (a as Record<string, unknown>)[key],
        (b as Record<string, unknown>)[key],
        depth - 1,
      ),
    )
  );
}

/**
 * A value worked out once per entry: entries are replaced, never changed, so
 * `#read`, which walks every entry on each change, reads it from here.
 */
function perEntry<K extends object, V>(compute: (key: K) => V): (key: K) => V {
  const known = new WeakMap<K, V>();
  return (key) => {
    if (known.has(key)) return known.get(key)!;
    const value = compute(key);
    known.set(key, value);
    return value;
  };
}

/** The pause before your message that earns a "later" note, as in the TUI. */
const AWAY_MS = 30 * 60_000;

/** A turn's run of thinking and tool use, drawn as one collapsible step list. */
export type Group =
  { kind: 'work'; key: string; steps: Block[] } | StartedGroup | Block;

/** an audio or video clip uses this too, told apart by `mime`. */
export interface Picture {
  src: string;
  width?: number;
  height?: number;
  mime?: string;
}

/**
 * Thumbnail URLs for `src` / `srcset` (DPR 1 and 2), requesting daemon-fitted
 * variants (`edge` 256 or 512) when the stored image is larger.
 */
export function thumbnailSource(picture: Picture): {
  src: string;
  srcset?: string;
} {
  if (!picture.src.startsWith('/api/')) return { src: picture.src };
  const edge =
    picture.width && picture.height
      ? Math.max(picture.width, picture.height)
      : undefined;
  if (edge !== undefined && edge <= 256) return { src: picture.src };
  const sep = picture.src.includes('?') ? '&' : '?';
  const small = `${picture.src}${sep}edge=256`;
  if (edge !== undefined && edge <= 512) {
    return { src: small, srcset: `${small} 1x, ${picture.src} 2x` };
  }
  return { src: small, srcset: `${small} 1x, ${picture.src}${sep}edge=512 2x` };
}

interface Pending {
  id: string;
  text: string;
  images: Attached[];
  files: AttachedFile[];
  at: number;
  continuation?: boolean;
  observedAnswer?: string;
  /** The daemon has it, waiting for the loop to take it into the conversation. */
  accepted?: boolean;
  error?: string;
}

/** The images an entry carries; the daemon serves each under its reference. */
export const picturesOf = perEntry((entry: HistoryEntry): Picture[] =>
  entry.content.flatMap((part) =>
    part.kind === 'image' && part.image.reference
      ? [
          {
            src: `/api${part.image.reference.url}`,
            width: part.image.width,
            height: part.image.height,
            mime: part.image.mime_type,
          },
        ]
      : [],
  ),
);

const textOf = perEntry((content: ContentPart[]): string =>
  content.map((part) => (part.kind === 'text' ? part.text : '')).join(''),
);
/** File cards come only from the entry's metadata; text that looks like a label is prose. */
const filesOf = perEntry(
  (entry: HistoryEntry): { name: string; size: number }[] =>
    (entry.files ?? []).map(({ name, size }) => ({ name, size })),
);

/** The value of a JSON field of an entry, if the page carried it inline. */
export function jsonField(entry: HistoryEntry, field: string): unknown {
  for (const part of entry.content)
    if (part.kind === 'json' && part.field === field) return part.value;
  return undefined;
}

function traceOf(entry: HistoryEntry): Trace | undefined {
  for (const part of entry.content)
    if (part.kind === 'trace') return part.trace;
  return undefined;
}

/** A python cell that raised, read from its result envelope. */
export const failedTool = perEntry((entry: HistoryEntry): boolean => {
  const result = jsonField(entry, 'result');
  if (typeof result !== 'string') return false;
  try {
    return JSON.parse(result)?.status === 'error';
  } catch {
    return false;
  }
});

function progressOf(
  progress: components['schemas']['ToolProgress'] | null,
): Progress {
  return {
    id: progress?.call_id ?? '',
    call: progress?.tool_call_id ?? '',
    name: progress?.name ?? 'tool',
    title: progress?.title ?? undefined,
    preview: progress?.preview?.text ?? '',
  };
}

/** An error as one line: the message inside the provider's JSON body when it carries one. */
function failureLine(detail: string): string {
  const body = detail.slice(detail.indexOf('{'), detail.lastIndexOf('}') + 1);
  // The stream's error quotes the body inside the transport's own words.
  for (const candidate of [body, body.replaceAll('\\"', '"')]) {
    try {
      const parsed = JSON.parse(candidate);
      const message = parsed?.error?.message ?? parsed?.message;
      if (typeof message === 'string' && message.trim()) return message.trim();
    } catch {}
  }
  return detail.trim().split('\n')[0];
}

const failureOf = (detail: string): Failure => ({
  text: failureLine(detail),
  detail: detail.trim(),
});

/** Entries whose text the chat shows as soon as it opens, so their references are read with their page. */
const TEXT_KINDS = new Set([
  'user',
  'assistant',
  'thinking',
  'note',
  'compaction',
  'shell_command',
]);

const byPosition = (a: HistoryEntry, b: HistoryEntry) =>
  a.position - b.position;

/**
 * `added`, sorted and new, joined to `entries` in history order. A page is
 * older or newer than everything loaded; only a read that raced another lands
 * in between and needs the whole list sorted.
 */
function joined(
  entries: HistoryEntry[],
  added: HistoryEntry[],
): HistoryEntry[] {
  if (!entries.length || added[0].position > entries.at(-1)!.position)
    return [...entries, ...added];
  if (added.at(-1)!.position < entries[0].position)
    return [...added, ...entries];
  return [...entries, ...added].sort(byPosition);
}

const at = perEntry((entry: HistoryEntry) =>
  entry.created_at ? Date.parse(entry.created_at) : 0,
);

function shellCommandOf(value: unknown): ShellCommand | null {
  if (!value || typeof value !== 'object') return null;
  const command = value as Record<string, unknown>;
  if (
    typeof command.id !== 'string' ||
    typeof command.command !== 'string' ||
    !['running', 'completed', 'cancelled', 'interrupted', 'failed'].includes(
      String(command.status),
    ) ||
    (command.exit_code !== null && typeof command.exit_code !== 'number') ||
    typeof command.output !== 'string' ||
    typeof command.output_bytes !== 'number' ||
    typeof command.truncated !== 'boolean' ||
    (command.error !== null && typeof command.error !== 'string') ||
    (command.history_seq !== null && typeof command.history_seq !== 'number') ||
    (command.delivery !== undefined &&
      !['unknown', 'pending', 'delivered', 'detached'].includes(
        String(command.delivery),
      ))
  )
    return null;
  return {
    ...(value as ShellCommand),
    delivery: (command.delivery as ShellCommand['delivery']) ?? 'unknown',
  };
}

/** HTTP admission replies can lag behind completion/ACK events. Neither may undo an acknowledgment. */
function mergeShell(previous: ShellCommand, next: ShellCommand): ShellCommand {
  const stale =
    next.delivery !== 'detached' &&
    (previous.delivery === 'detached' ||
      (previous.delivery === 'delivered' && next.delivery !== 'delivered') ||
      (previous.status !== 'running' && next.status === 'running') ||
      (previous.history_seq !== null && next.history_seq === null) ||
      previous.output_bytes > next.output_bytes);
  const latest = stale ? previous : next;
  // Reset/events carry a smaller head than hydrated history; keep the richer preview.
  const output =
    previous.output.length > next.output.length ? previous.output : next.output;
  return latest.output === output ? latest : { ...latest, output };
}

function storedRef(part: ContentPart) {
  return part.kind === 'reference' && !part.reference.field.startsWith('image-')
    ? part.reference
    : null;
}

/** What tool results that just arrived made or displayed, reading the traces their page only referenced. */
async function surfacedBy(
  entries: HistoryEntry[],
  session: string,
): Promise<{ made: Made[]; displayed: Displayed[] }> {
  const results = entries.filter(
    (entry) => entry.kind === 'tool' && entry.tool?.status !== 'running',
  );
  const referencing = results.filter((entry) =>
    entry.content.some(
      (part) => part.kind === 'reference' && part.reference.field === 'trace',
    ),
  );
  const traced = new Map(
    (await hydrateAll(referencing)).map((entry) => [entry.id, entry]),
  );
  return {
    made: results.flatMap((entry) =>
      madeIn(traceOf(traced.get(entry.id) ?? entry), session),
    ),
    displayed: results.flatMap((entry) =>
      displayedIn(entry.id, traceOf(traced.get(entry.id) ?? entry)),
    ),
  };
}

/** The batch content route takes at most this many selectors a read. */
const BATCH = 200;
const contentRoute = /^\/sessions\/([^/]+)\/history\/content\?entries=([^&]+)$/;

/** A reference's session and its `id:field` selector on the batch content route. */
function contentRef(
  url: string,
): { session: string; entryId: string; spec: string } | null {
  const match = contentRoute.exec(url);
  if (!match) return null;
  const spec = decodeURIComponent(match[2]);
  return { session: match[1], entryId: spec.split(':')[0], spec };
}

/**
 * A stored JSON field as its part, or as its text when it does not parse (a
 * reference the batch read left out reads as ''): one bad field must not keep
 * the rest of the page from showing.
 */
function stored(field: string, raw: string): ContentPart {
  try {
    const value = JSON.parse(raw);
    return field === 'trace'
      ? { kind: 'trace', trace: value }
      : { kind: 'json', field, value };
  } catch {
    return { kind: 'text', text: raw };
  }
}

/**
 * Replaces the entries' references with the content they name, in order:
 * every reference is read through the batch content route by `(entry_id, field)`,
 * one walk per session and 200 selectors.
 */
export async function hydrateAll(
  entries: HistoryEntry[],
  signal?: AbortSignal,
): Promise<HistoryEntry[]> {
  const bySession = new Map<string, Set<string>>();
  for (const entry of entries) {
    for (const part of entry.content) {
      const ref = storedRef(part);
      if (!ref) continue;
      const parsed = contentRef(ref.url);
      if (!parsed) continue;
      let specs = bySession.get(parsed.session);
      if (!specs) {
        specs = new Set();
        bySession.set(parsed.session, specs);
      }
      specs.add(parsed.spec);
    }
  }
  const loaded = new Map<string, Record<string, string>>();
  const reads: Promise<void>[] = [];
  for (const [session, specSet] of bySession) {
    const specs = [...specSet];
    for (let start = 0; start < specs.length; start += BATCH) {
      const chunk = specs.slice(start, start + BATCH);
      reads.push(
        readContentBatch(session, chunk, signal).then((fields) => {
          for (const [entryId, entryFields] of fields) {
            const key = `${session}:${entryId}`;
            loaded.set(key, { ...(loaded.get(key) ?? {}), ...entryFields });
          }
        }),
      );
    }
  }
  await Promise.all(reads);
  return entries.map((entry) => {
    if (!entry.content.some(storedRef))
      return { ...entry, content_complete: true };
    const content = entry.content.map((part): ContentPart => {
      const ref = storedRef(part);
      if (!ref) return part;
      const { url, field } = ref;
      const parsed = contentRef(url);
      const raw = parsed
        ? (loaded.get(`${parsed.session}:${parsed.entryId}`)?.[field] ?? '')
        : '';
      return field === 'text'
        ? { kind: 'text', text: raw }
        : stored(field, raw);
    });
    return { ...entry, content, content_complete: true };
  });
}

interface Editing {
  id: string;
  draft: Draft;
}

/** Different views of one session share the daemon's hold for a row. */
const queueEditors = new Set<string>();

function errorText(error: unknown): string {
  return String((error as Error).message ?? error);
}

export class Transcript {
  entries = $state.raw<HistoryEntry[]>([]);
  pending = $state.raw<Pending[]>([]);
  quickReplyFeedback = $state('');
  loading = $state(true);
  /** Whether the session is busy, so its newest turn is not signed off yet. */
  running = $state(false);
  /** The phase the stream last reported, fresher than the session list's. */
  phase = $state<Phase | null>(null);
  blockingReason = $state<string | null>(null);
  /** Live compaction progress the stream last reported, fresher than the session list's. */
  compaction = $state<CompactionProgress | null>(null);
  streaming = $state(false);
  live = $state.raw<Live[]>([]);
  #frame?: LiveFrame;
  frameEligible?: () => boolean;
  #notes = $state.raw<LiveNote[]>([]);
  progress = $state.raw<Progress[]>([]);
  shellCommands = $state.raw<ShellCommand[]>([]);
  /** What waits in the session's inbox, in the order it will be read. */
  queue = $state.raw<QueueItem[]>([]);
  queueTotal = $state(0);
  queueError = $state<string | null>(null);
  /** The waiting message being edited, with its own draft. */
  editing = $state.raw<Editing | null>(null);
  editPending = $state<'holding' | 'saving' | 'releasing' | null>(null);
  #editAbandoned = false;
  #renewing: Promise<void> | undefined;
  #queueRead = 0;
  #queueEnabled = false;
  #queueRequested = false;
  #lease: ReturnType<typeof setTimeout> | undefined;
  #stop: (() => void) | null = null;
  #settle: ReturnType<typeof setTimeout> | undefined;
  #streamPosition: number | null = null;
  #visibleThrough = $derived(this.live[0]?.after ?? Infinity);
  /** Live output ids history has committed, kept until a read that began after their commit succeeds. */
  #replacing = new Set<string>();
  more = $state(false);
  error = $state<string | null>(null);
  /**
   * Artifacts made or revised since the chat opened, oldest first, so the
   * chat can open them as they arrive; history read on opening never adds.
   */
  made = $state.raw<Made[]>([]);
  /** Blocks shown with `display()` since the chat opened, oldest first; history read on opening never adds. */
  displayed = $state.raw<Displayed[]>([]);

  /** Why turns failed, by run id: from history turn outcomes and stream events. */
  failures = $state.raw<Record<string, Failure>>({});

  /** The newest request's usage, from the stream's snapshot and its usage events; null before the first. */
  usage = $state.raw<Usage | null>(null);

  #history = $derived(this.#read());
  blocks = $derived(
    this.#keep([...this.#history.blocks, ...this.#tail(this.#history)]),
  );
  /** Whether mid-turn prose folds into the work around it. */
  #collapse = () => false;
  /** The sessions this one started, which the chat follows (`watchStarted`). */
  started = $state.raw<Started[]>([]);
  groups = $derived(
    this.#keepGroups(
      withStarted(
        group(this.blocks, this.#collapse()),
        this.started,
        this.more,
      ),
    ),
  );
  /** Last time's blocks and groups by key, which `#keep` and `#keepGroups` reuse. */
  #shown = new Map<string, Block>();
  #shownGroups = new Map<string, Group>();
  /** Your newest message, until a reply follows it, so the chat can say whether the model has it. */
  receipt = $derived(this.#receipt());

  #expanding = new Set<string>();
  /** Entries asked to expand since the last read began, and the read that will take them. */
  #asked = new Map<string, HistoryEntry>();
  #expansion: Promise<void> | null = null;
  /** The ids `entries` holds, so a page is checked against them without a pass over all of it. */
  #ids = new Set<string>();
  /** The history read in flight, which a poll during it shares, and whether one asked while it ran. */
  #reading: Promise<void> | null = null;
  #again = false;
  #shellRefresh: AbortController | undefined;

  constructor(
    readonly sessionId: string,
    collapse: () => boolean = () => false,
    /** The chat's side-question store, fed from resets and `side_question` events. */
    readonly sideQuestions?: {
      applyReset(value: unknown): void;
      applyEvent(value: unknown): void;
    },
    readonly userQuestions?: {
      readonly waiting: boolean;
      refresh(forceOpen?: boolean): Promise<void>;
    },
  ) {
    this.#collapse = collapse;
  }

  /** Controls recall notes already in the transcript as well as incoming notes. */
  showHonchoRecall = $state(false);

  #visibleNotes = $derived(
    this.showHonchoRecall
      ? this.#notes
      : this.#notes.filter((note) => note.origin !== 'honcho'),
  );

  #note(key: string, text: string, origin: unknown): Block {
    if (origin === 'honcho')
      return {
        kind: 'note',
        key,
        title: 'Honcho observations',
        text: text
          .trim()
          .replace(/^## Explicit Observations[ \t]*(?:\r?\n|$)/, '')
          .trimStart(),
      };
    return { kind: 'note', key, text };
  }

  trackShell(command: ShellCommand) {
    const previous = this.shellCommands.find((item) => item.id === command.id);
    this.shellCommands = [
      ...this.shellCommands.filter((item) => item.id !== command.id),
      previous ? mergeShell(previous, command) : command,
    ];
  }

  /** The first page's read, which a poll that starts during it waits for rather than reading the same page. */
  #opening: Promise<void> | null = null;

  load(preview = false): Promise<void> {
    return (this.#opening ??= this.#load(preview));
  }

  async #load(preview: boolean) {
    try {
      // The daemon divides its inline byte budget among the returned entries.
      // A small page often includes the latest reply without a second read.
      await this.#loadPage(preview ? { limit: 6 } : undefined);
      this.error = null;
    } catch (error) {
      this.error = errorText(error);
    } finally {
      const tail = this.entries.at(-1)?.position ?? 0;
      if (this.#notes.some((note) => note.after === null)) {
        this.#notes = this.#notes.map((note) =>
          note.after === null ? { ...note, after: tail } : note,
        );
      }
      this.loading = false;
    }
  }

  async loadOlder(signal?: AbortSignal) {
    const first = this.entries[0];
    if (first && this.more)
      await this.#loadPage({ before: first.position }, signal);
  }

  async #loadPage(
    at?: Parameters<typeof readHistory>[1],
    signal?: AbortSignal,
  ) {
    const page = await readHistory(this.sessionId, at, signal);
    const fresh = page.items.filter((entry) => !this.#ids.has(entry.id));
    this.#merge(await this.#hydrateText(fresh, signal));
    this.#mergeOutcomes(page.turn_outcomes);
    this.more = page.older !== null;
  }

  #mergeOutcomes(
    outcomes?: Record<string, components['schemas']['SafeReason']>,
  ) {
    const entries = Object.entries(outcomes ?? {});
    if (!entries.length) return;
    const failures = { ...this.failures };
    for (const [run, reason] of entries)
      failures[run] = failureOf(reason.detail);
    this.failures = failures;
  }

  /**
   * Adds the entries the chat does not have yet, in history order, and
   * returns them. Reads overlap (a poll racing the first load, or a load
   * after a reconnect), so an entry may arrive twice; a duplicate key would
   * stop the whole chat from updating.
   */
  #merge(arrived: HistoryEntry[]): HistoryEntry[] {
    const added = arrived
      .filter((entry) => !this.#ids.has(entry.id))
      .sort(byPosition);
    for (const entry of added) this.#ids.add(entry.id);
    if (added.length) {
      this.entries = joined(this.entries, added);
    }
    // Initial hydration may finish after a reset that had no loaded rows yet.
    if (this.#stop && added.some((entry) => entry.kind === 'shell_command'))
      void this.#refreshShells();
    return added;
  }

  /**
   * Reads everything after the newest entry, then drops the live output that
   * committed before the read began. A poll while one runs shares it, and it
   * reads once more, since what that caller was told committed may have
   * landed after its request went out.
   */
  poll(): Promise<void> {
    if (this.#reading) {
      this.#again = true;
      return this.#reading;
    }
    return (this.#reading = this.#readNewer().finally(
      () => (this.#reading = null),
    ));
  }

  async #readNewer() {
    // A read racing the first load may return history from before the chat
    // opened; only what follows that load counts as arriving.
    const opened = !this.loading;
    await this.#opening;
    do {
      this.#again = false;
      const committed = new Set(this.#replacing);
      for (;;) {
        const last = this.entries.at(-1);
        const page = await readHistory(
          this.sessionId,
          last ? { after: last.position } : {},
        );
        const fresh = page.items.filter((entry) => !this.#ids.has(entry.id));
        this.#mergeOutcomes(page.turn_outcomes);
        if (fresh.length) {
          const hydrated = await this.#hydrateText(fresh);
          const surfaced = opened
            ? await surfacedBy(hydrated, this.sessionId)
            : { made: [], displayed: [] };
          const arrived = this.#merge(hydrated);
          if (surfaced.made.length)
            this.made = [...this.made, ...surfaced.made];
          if (surfaced.displayed.length)
            this.displayed = [...this.displayed, ...surfaced.displayed];
          const answered = new Set(arrived.map((entry) => entry.input_id));
          this.pending = this.pending.filter((send) => !answered.has(send.id));
        }
        // A poll can establish the newest-page window after opening failed or
        // returned an empty history.
        if (!last) {
          this.more = page.older !== null;
          this.error = null;
        }
        if (!page.newer || !fresh.length) break;
      }
      // Without a stream boundary we cannot divide durable output between
      // retired segments and newer ones. Hand the whole burst over together.
      if (
        this.#streamPosition !== null ||
        this.live.every((item) => committed.has(item.id))
      )
        this.#dropLive(committed);
    } while (this.#again);
  }

  /** Follows the session's stream: live output as it is written, and history as it commits. */
  attach() {
    this.#stop ??= follow(
      this.sessionId,
      (batch) => this.#apply(batch),
      (connected) => {
        if (this.streaming !== connected) {
          this.streaming = connected;
          setSessionFollowActive(this.sessionId, connected);
          if (!connected) reportCompactionSettled(this.sessionId);
        }
      },
    );
  }

  detach() {
    this.#frame?.cancel();
    this.#stop?.();
    this.#stop = null;
    if (this.streaming) {
      this.streaming = false;
      setSessionFollowActive(this.sessionId, false);
      reportCompactionSettled(this.sessionId);
    }
    clearTimeout(this.#settle);
    this.#shellRefresh?.abort();
    this.#editAbandoned = true;
    if (this.editing && !this.editPending) {
      void this.#closeEdit(this.editing, true);
    }
  }

  /** A reset may have missed an ACK for an older, already loaded history row. */
  async #refreshShells() {
    this.#shellRefresh?.abort();
    const abort = (this.#shellRefresh = new AbortController());
    const pending = new Set(
      this.entries.flatMap((entry) => {
        if (entry.kind !== 'shell_command') return [];
        const part = entry.content.find(
          (part) => part.kind === 'json' && part.field === 'shell_command',
        );
        const command =
          part?.kind === 'json' ? shellCommandOf(part.value) : null;
        return command?.delivery === 'pending' ? [command.id] : [];
      }),
    );
    // Serial reads bound in-flight work even when many idle receipts were loaded.
    for (const id of pending) {
      if (abort.signal.aborted) return;
      try {
        const command = await getShellCommand(this.sessionId, id, abort.signal);
        if (abort.signal.aborted) return;
        this.trackShell(command);
      } catch {
        /* Preserve the last observation; the next reconnect or event can refresh it. */
      }
    }
  }

  #applyStatus(status?: components['schemas']['SessionStatus']) {
    this.phase = status?.phase ?? null;
    this.compaction = status?.compaction ?? null;
    this.blockingReason = status?.blocking_reason?.detail ?? null;
  }

  #applyReset(snapshot: Extract<SessionBatch, { kind: 'reset' }>['snapshot']) {
    this.#frame?.cancel();
    this.#applyStatus(snapshot.status);
    // A usage object with no measurement and no spend is not usage. A
    // spend alone still shows the cost of the session.
    if (snapshot.usage)
      this.usage =
        snapshot.usage.observed_at || snapshot.usage.spent
          ? snapshot.usage
          : null;
    this.#streamPosition = snapshot.history?.high_water ?? null;
    this.live = (snapshot.active_output ?? []).flatMap((output) =>
      output.kind === 'text' || output.kind === 'thinking'
        ? [
            {
              id: output.message_id,
              after: this.#streamPosition ?? this.entries.at(-1)?.position ?? 0,
              kind: output.kind,
              text: output.text ?? '…',
            },
          ]
        : [],
    );
    this.progress = (snapshot.current_progress ?? []).map(progressOf);
    this.shellCommands = (snapshot.shell_commands ?? []).flatMap(
      (command: unknown) => {
        const checked = shellCommandOf(command);
        return checked ? [checked] : [];
      },
    );
    this.sideQuestions?.applyReset(snapshot.side_question ?? null);
    void this.#refreshShells();
    this.#commit(null);
    void this.refreshQueue();
    void this.userQuestions?.refresh();
  }

  #apply(batch: SessionBatch) {
    if (batch.kind === 'reset') {
      this.#applyReset(batch.snapshot);
      reportCompactionSettled(this.sessionId);
    }
    for (const event of batch.events) {
      switch (event.type) {
        case 'invalidate':
          if (event.data.kind === 'compaction')
            reportCompactionSettled(this.sessionId, event.data.url);
          if (
            event.data.kind === 'extension' &&
            event.data.url?.endsWith('/queue')
          )
            void this.refreshQueue();
          if (
            event.data.kind === 'extension' &&
            event.data.url?.startsWith('/extensions/questions/')
          )
            void this.userQuestions?.refresh();
          break;
        case 'status':
          this.#applyStatus(event.data);
          if (this.phase === 'idle') this.#commit(null);
          break;
        case 'usage':
          this.usage = event.data;
          break;
        case 'error':
          if (event.data.run_id)
            this.failures = {
              ...this.failures,
              [event.data.run_id]: failureOf(event.data.message ?? ''),
            };
          break;
        case 'turn_completed':
          if (event.data.outcome)
            this.#mergeOutcomes({ [event.data.run_id]: event.data.outcome });
          break;
        case 'text':
        case 'thinking': {
          const at = this.live.findIndex(
            (item) => item.id === event.data.message_id,
          );
          const next = appendLive(
            this.live[at],
            event.data.message_id,
            event.type,
            event.data.text,
            this.#streamPosition ?? this.entries.at(-1)?.position ?? 0,
            this.#frame,
            this.frameEligible,
          );
          if (next.frame && next.frame !== this.live[at]?.frame)
            this.#frame = next.frame;
          this.live =
            at < 0
              ? [...this.live, next]
              : this.live.map((item, index) => (index === at ? next : item));
          break;
        }
        case 'shell_command': {
          const shell = shellCommandOf(event.data.shell_command);
          if (shell) this.trackShell(shell);
          break;
        }
        case 'side_question':
          this.sideQuestions?.applyEvent(event.data.side_question);
          break;
        case 'tool_progress': {
          const next = progressOf(event.data.progress);
          this.progress = [
            ...this.progress.filter((item) => item.id !== next.id),
            next,
          ];
          break;
        }
        case 'tool':
          this.progress = this.progress.filter(
            (item) => item.id !== event.data.progress_call_id,
          );
          this.#commit(null);
          break;
        case 'committed':
          this.#streamPosition = event.data.high_water ?? null;
          this.#commit(
            event.data.replaces_all_live
              ? 'all'
              : (event.data.replaces_live_ids ?? []),
          );
          break;
        case 'message':
          this.#commit(null);
          // An answer given somewhere this client hears no notice from, such
          // as a Discord card, still arrives as a message.
          if (this.userQuestions?.waiting) void this.userQuestions.refresh();
          break;
        case 'note':
          this.#pushNote(event.data);
          this.#commit(null);
          break;
      }
    }
  }

  #pushNote({
    origin,
    text,
  }: components['schemas']['SessionNoteEvent']['data']) {
    if (origin === 'agent' || !text.trim()) return;
    this.#notes = [
      ...this.#notes,
      {
        id: `note:${this.#notes.length}`,
        origin,
        text,
        after: this.loading ? null : (this.entries.at(-1)?.position ?? 0),
      },
    ];
  }

  /**
   * Reads what committed, then drops the live output it replaces, so a reply
   * never blinks out between its last delta and its history entry.
   */
  #commit(replaces: 'all' | string[] | null) {
    // Events arrive in bursts (a commit, then its tool, then a status), so
    // one read serves them all; what each burst replaces adds up. A model
    // commit retires everything streamed so far and a resting session has
    // nothing left streaming, but output that starts later is not theirs.
    const retired =
      replaces === 'all' || this.phase === 'idle'
        ? this.live.map((item) => item.id)
        : (replaces ?? []);
    for (const id of retired) this.#replacing.add(id);
    clearTimeout(this.#settle);
    this.#settle = setTimeout(async () => {
      // A failed read keeps the live output; the next poll drops it once history has it.
      try {
        await this.poll();
      } catch {
        // Idle cleanup is independent of whether durable history is reachable.
      }
      if (this.phase === 'idle') {
        this.progress = [];
      }
    }, 60);
  }

  #dropLive(committed: Set<string>) {
    if (!committed.size) return;
    for (const id of committed) this.#replacing.delete(id);
    this.live = this.live.filter((item) => {
      if (!committed.has(item.id)) return true;
      item.frame?.cancel();
      return false;
    });
  }

  async send(
    text: string,
    images: Attached[] = [],
    files: AttachedFile[] = [],
    observedAnswer?: string,
  ) {
    const continuation =
      observedAnswer === undefined &&
      text.trim() === '.' &&
      !images.length &&
      !files.length;
    const send: Pending = {
      id: uuidv7(),
      text: continuation ? '.' : text,
      images,
      files,
      at: Date.now(),
      continuation,
      observedAnswer,
    };
    this.pending = [...this.pending, send];
    return this.#deliver(send);
  }

  async retry(id: string) {
    const send = this.pending.find((candidate) => candidate.id === id);
    if (!send) return;
    this.pending = this.pending.map((candidate) =>
      candidate.id === id ? { ...send, error: undefined } : candidate,
    );
    await this.#deliver(send);
  }

  discard(id: string) {
    this.pending = this.pending.filter((send) => send.id !== id);
  }

  /** Reads the queue again; a read that a later one overtook changes nothing. */
  async refreshQueue() {
    this.#queueRequested = true;
    if (!this.#queueEnabled) return;
    const read = ++this.#queueRead;
    try {
      const queue = await readQueue(this.sessionId);
      if (read === this.#queueRead) this.applyQueue(queue);
    } catch (error) {
      if (read === this.#queueRead)
        this.queueError = String((error as Error).message ?? error);
    }
  }

  enableQueue(enabled: boolean) {
    this.#queueEnabled = enabled;
    if (!enabled) {
      ++this.#queueRead;
      this.queue = [];
      this.queueTotal = 0;
      this.queueError = null;
    } else if (this.#queueRequested) void this.refreshQueue();
  }

  /** The queue an edit answered with; a send it no longer holds was dropped. */
  applyQueue(queue: QueueCollection, dropped: string[] = []) {
    ++this.#queueRead;
    this.queue = queue.items;
    this.queueTotal = queue.total;
    this.queueError = null;
    if (dropped.length)
      this.pending = this.pending.filter((send) => !dropped.includes(send.id));
  }

  /**
   * Whether a person's waiting message can be edited or taken back here: one
   * this client sent, or one the queue holds whole (sent elsewhere, or before
   * a reload).
   */
  own(id: string): boolean {
    return (
      waitingSend(
        this.pending.find((send) => send.id === id),
        this.queue,
      ) || !!this.queue.find((item) => item.id === id)?.editable
    );
  }

  /** What an edit of `id` starts from: this client's copy, or the queue's. */
  #copyOf(
    id: string,
  ): { text: string; images: Attached[]; files: AttachedFile[] } | null {
    const send = this.pending.find((candidate) => candidate.id === id);
    if (send) return send;
    const item = this.queue.find((candidate) => candidate.id === id);
    return item?.editable ? { text: item.text, images: [], files: [] } : null;
  }

  /** The newest of your waiting messages, which the up arrow edits. */
  latestOwn(): string | null {
    return this.queue.findLast((item) => this.own(item.id))?.id ?? null;
  }

  /**
   * Holds a waiting message and loads it into the composer, with the draft
   * stashed until the edit ends. A refusal is said in the composer's notice.
   */
  async beginEdit(id: string) {
    const draft = draftOf(this.sessionId);
    if (queueEditors.has(this.sessionId))
      return this.#say(draft, 'finish the edit in progress first');
    if (!this.own(id))
      return this.#say(draft, "that message isn't waiting any more");

    queueEditors.add(this.sessionId);
    this.#editAbandoned = false;
    this.editPending = 'holding';
    try {
      const hold = await holdInput(this.sessionId, id);
      const send = this.#copyOf(id);
      if (this.#editAbandoned || !send) {
        await this.#releaseHold(id);
        return;
      }
      const editor = new Draft();
      editor.restore([send]);
      editor.requestFocus();
      draft.notice = '';
      this.editing = { id, draft: editor };
      this.#scheduleRenewal(id, hold.lease_ms);
    } catch (error) {
      if (this.#editAbandoned) return;
      if (isNotWaiting(error)) {
        void this.refreshQueue();
        return this.#say(draft, 'the agent already read it; nothing changed');
      }
      this.#say(draft, errorText(error));
    } finally {
      this.editPending = null;
      if (!this.editing) queueEditors.delete(this.sessionId);
    }
  }

  /** Saves the held message in place. An empty composer drops it from the queue. */
  async saveEdit(text: string, images: Attached[], files: AttachedFile[]) {
    const edit = this.editing;
    if (!edit || this.editPending || edit.draft.reading) return;
    this.editPending = 'saving';
    this.#stopRenewal();
    const cancel = !text.trim() && !images.length && !files.length;
    try {
      await this.#renewing;
      if (cancel) {
        this.applyQueue(await dropQueued(this.sessionId, edit.id), [edit.id]);
      } else {
        await editInput(
          this.sessionId,
          edit.id,
          text,
          await this.#upload(images),
          files.map(({ name, data }) => ({ name, data })),
        );
        this.pending = this.pending.map((send) =>
          send.id === edit.id ? { ...send, text, images, files } : send,
        );
        void this.refreshQueue();
      }
      this.#end(edit);
    } catch (error) {
      const draft = draftOf(this.sessionId);
      const gone = isNotWaiting(error);
      draft.restore([{ text, images, files }]);
      this.#say(
        draft,
        gone
          ? 'the message is no longer waiting; your edit is kept as a draft'
          : `couldn't save the edit: ${errorText(error)}`,
      );
      if (gone) {
        void this.refreshQueue();
        this.#end(edit);
      } else {
        await this.#closeEdit(edit, false);
      }
    }
  }

  /** Releases the original message without changing it. */
  cancelEdit() {
    const edit = this.editing;
    if (!edit || this.editPending || edit.draft.reading) return;
    void this.#closeEdit(edit, false);
  }

  /** Cancels one of this client's waiting messages and returns it to the composer; the running turn is left alone. */
  async unsend(id: string) {
    const draft = draftOf(this.sessionId);
    if (queueEditors.has(this.sessionId))
      return this.#say(draft, 'finish the edit in progress first');
    const copy = this.#copyOf(id);
    if (!copy || !this.own(id)) return;
    try {
      const queue = await dropQueued(this.sessionId, id);
      this.take([id]);
      this.applyQueue(queue);
      draft.restore([copy]);
    } catch (error) {
      if (isNotWaiting(error)) {
        void this.refreshQueue();
        return this.#say(draft, 'the agent already read it; nothing changed');
      }
      this.#say(draft, errorText(error));
    }
  }

  #say(draft: Draft, notice: string) {
    draft.notice = notice;
  }

  #stopRenewal() {
    clearTimeout(this.#lease);
    this.#lease = undefined;
  }

  #scheduleRenewal(id: string, leaseMs: number) {
    this.#stopRenewal();
    this.#lease = setTimeout(() => {
      this.#renewing = this.#renew(id);
    }, renewalDelay(leaseMs));
  }

  async #renew(id: string) {
    const edit = this.editing;
    if (!edit || edit.id !== id || this.editPending) return;
    try {
      const hold = await holdInput(this.sessionId, id);
      if (!this.editPending) this.#scheduleRenewal(id, hold.lease_ms);
    } catch (error) {
      if (this.editPending) return;
      if (isNotWaiting(error)) {
        this.editPending = 'releasing';
        void this.refreshQueue();
        await this.#keepEdit(edit);
        this.#say(
          draftOf(this.sessionId),
          'the message is no longer waiting; your edit is kept as a draft',
        );
        this.#end(edit);
      } else {
        this.#scheduleRenewal(id, 3000);
      }
    }
  }

  async #keepEdit(edit: Editing) {
    await edit.draft.attachmentsReady();
    const kept = resolve(edit.draft.text, edit.draft.images);
    if (kept.text.trim() || kept.images.length || edit.draft.files.size) {
      draftOf(this.sessionId).restore([
        { ...kept, files: [...edit.draft.files.values()] },
      ]);
    }
  }

  async #releaseHold(id: string) {
    await releaseInput(this.sessionId, id).catch(() => {});
  }

  async #closeEdit(edit: Editing, keep: boolean) {
    this.editPending = 'releasing';
    this.#stopRenewal();
    await this.#renewing;
    await this.#releaseHold(edit.id);
    if (keep) await this.#keepEdit(edit);
    this.#end(edit);
  }

  #end(edit: Editing) {
    this.#stopRenewal();
    this.#renewing = undefined;
    if (!this.#editAbandoned && edit.draft.focused?.())
      draftOf(this.sessionId).requestFocus();
    this.editing = null;
    this.editPending = null;
    queueEditors.delete(this.sessionId);
  }

  /** Removes the sends the daemon cancelled and returns them in the order they were sent. */
  take(
    ids: string[],
  ): { text: string; images: Attached[]; files: AttachedFile[] }[] {
    const taken = this.pending.filter(
      (send) => ids.includes(send.id) && !send.continuation,
    );
    this.pending = this.pending.filter((send) => !ids.includes(send.id));
    return taken;
  }

  #receipt(): string | null {
    for (const block of this.blocks.toReversed()) {
      if (block.kind === 'assistant' || block.kind === 'failure') return null;
      if (
        block.kind === 'user' &&
        !block.from &&
        !block.mail &&
        block.turnType !== 'agent'
      )
        return block.key;
    }
    return null;
  }

  /** Where a turn starts among the loaded entries, for a review of it. */
  turnStart(turnId: string): number | null {
    return (
      this.entries.find((entry) => entry.turn_id === turnId)?.position ?? null
    );
  }

  /**
   * Puts tool entries' full arguments and output in place of their
   * references. Asks made in the same moment, as every work group a page
   * brings into view makes, share one batched read and one replacement.
   */
  expand(...entries: HistoryEntry[]): Promise<void> {
    for (const entry of entries)
      if (
        !entry.content_complete &&
        !this.#expanding.has(entry.id) &&
        entry.content.some(storedRef)
      )
        this.#asked.set(entry.id, entry);
    if (!this.#asked.size) return Promise.resolve();
    return (this.#expansion ??= new Promise((done) => setTimeout(done)).then(
      () => this.#expandAsked(),
    ));
  }

  async #expandAsked() {
    const waiting = [...this.#asked.values()];
    this.#asked.clear();
    this.#expansion = null;
    for (const entry of waiting) this.#expanding.add(entry.id);
    try {
      const full = new Map(
        (await hydrateAll(waiting)).map((entry) => [entry.id, entry]),
      );
      this.entries = this.entries.map(
        (candidate) => full.get(candidate.id) ?? candidate,
      );
    } finally {
      for (const entry of waiting) this.#expanding.delete(entry.id);
    }
  }

  /** one id per image, kept so a retried send names the same uploads. */
  #uploads = new WeakMap<Attached, string>();

  #upload(images: Attached[]): Promise<MessageImage[]> {
    return Promise.all(
      images.map(async (image) => {
        let id = this.#uploads.get(image);
        if (!id) this.#uploads.set(image, (id = uuidv7()));
        await uploadMedia(
          this.sessionId,
          id,
          attachmentBytes(image),
          image.mime_type,
        );
        return { upload: id };
      }),
    );
  }

  async #deliver(send: Pending) {
    try {
      if (send.continuation) await sendContinue(this.sessionId, send.id);
      else
        await sendMessage(
          this.sessionId,
          send.id,
          send.text,
          await this.#upload(send.images),
          send.files.map(({ name, data }) => ({ name, data })),
          send.observedAnswer,
        );
      this.pending = this.pending.map((candidate) =>
        candidate.id === send.id ? { ...candidate, accepted: true } : candidate,
      );
      return true;
    } catch (error) {
      if (
        error instanceof ApiError &&
        error.code === 'observed_answer_changed'
      ) {
        this.discard(send.id);
        this.quickReplyFeedback =
          'quick reply wasn’t sent because the chat changed.';
        return false;
      }
      const message = String((error as Error).message ?? error);
      this.pending = this.pending.map((candidate) =>
        candidate.id === send.id ? { ...candidate, error: message } : candidate,
      );
      return false;
    }
  }

  // Fetch visible messages and bounded shell receipts up front; tool content waits.
  async #hydrateText(entries: HistoryEntry[], signal?: AbortSignal) {
    const shown = entries.filter((entry) => TEXT_KINDS.has(entry.kind));
    const full = new Map(
      (await hydrateAll(shown, signal)).map((entry) => [entry.id, entry]),
    );
    return entries.map((entry) => full.get(entry.id) ?? entry);
  }

  /**
   * The blocks history makes, and what the tail after it needs: the turn still
   * open at its end, who spoke last, and which calls and shell commands
   * history already shows. Live output changes with every delta, so it stays
   * out of here: `#tail` adds it without another pass over history.
   */
  #read(): Read {
    const results = new Set(
      this.entries.flatMap((entry) =>
        entry.kind === 'tool' && entry.tool && entry.tool.status !== 'running'
          ? [entry.tool.tool_call_id]
          : [],
      ),
    );
    const blocks: Block[] = [];
    let turn = null as Turn | null;
    let previous = 0;
    let speaker = '';

    const liveShells = new Map(
      this.shellCommands.map((command) => [command.id, command]),
    );
    const begun = new Set<string | null>();
    let noteAt = 0;
    const notes = this.#visibleNotes;
    const flushNotes = (beforePosition: number) => {
      while (noteAt < notes.length) {
        const note = notes[noteAt];
        if (note.after === null || note.after >= beforePosition) break;
        blocks.push(this.#note(`note:${note.id}`, note.text, note.origin));
        noteAt++;
      }
    };
    for (const entry of this.entries) {
      if (
        !this.showHonchoRecall &&
        entry.kind === 'note' &&
        jsonField(entry, 'origin') === 'honcho'
      )
        continue;
      // HTTP can see durable output before its stream notification. Keep the
      // live rendition until the read that hands it over to history succeeds.
      if (
        (entry.kind === 'assistant' || entry.kind === 'thinking') &&
        entry.position > this.#visibleThrough
      )
        continue;
      // Mid-turn receipts belong to the surrounding turn. Loose idle receipts
      // still sign it off before shell time starts.
      if (entry.kind === 'shell_command') {
        if (!turn || entry.turn_id === null || entry.turn_id !== turn.id) {
          blocks.push(...this.#ending(turn));
          turn = null;
        }
        flushNotes(entry.position);
        speaker = 'you';
        const part = entry.content.find(
          (item) => item.kind === 'json' && item.field === 'shell_command',
        );
        const recorded =
          part?.kind === 'json' ? shellCommandOf(part.value) : null;
        const live = recorded ? liveShells.get(recorded.id) : undefined;
        const command =
          recorded && live ? mergeShell(recorded, live) : recorded;
        if (command)
          blocks.push({ kind: 'shell', key: `shell:${command.id}`, command });
        if (at(entry)) previous = at(entry);
        continue;
      }
      const text = textOf(entry.content);
      // An entry outside any turn (a system or scheduled note) shows where it landed but
      // does not end the turn around it; that turn would sign off twice.
      const loose = entry.turn_id === null && entry.kind !== 'user';
      if (!turn || (entry.turn_id !== turn.id && !loose)) {
        blocks.push(...this.#ending(turn));
        turn = {
          id: entry.turn_id,
          from: entry.position,
          resumed: begun.has(entry.turn_id),
          start: at(entry),
          last: at(entry),
          tools: 0,
          answered: false,
          files: new Set(),
          added: 0,
          removed: 0,
          text: '',
        };
        begun.add(entry.turn_id);
      }
      flushNotes(entry.position);
      const unownedIdleNote = entry.kind === 'note' && entry.turn_id === null;
      if (!unownedIdleNote) turn.last = Math.max(turn.last, at(entry));
      switch (entry.kind) {
        case 'user': {
          const gap =
            previous && at(entry) - previous >= AWAY_MS
              ? formatGap(at(entry) - previous)
              : null;
          const label = entry.mail?.sender_label?.trim().toLowerCase();
          const from =
            (label || null) ??
            (entry.turn_type && !['user', 'chat'].includes(entry.turn_type)
              ? entry.turn_type
              : null);
          const skill = jsonField(entry, 'skill') as SkillLoad | undefined;
          const mail = entry.mail
            ? {
                senderId: entry.mail.sender_session_id,
                external: entry.mail.external,
                answer: entry.mail.answer,
              }
            : null;
          blocks.push({
            kind: 'user',
            key: entry.id,
            text,
            images: picturesOf(entry),
            files: filesOf(entry),
            from,
            mail,
            turnType: entry.turn_type,
            gap,
            at: at(entry),
            state: 'seen',
            skill: skill?.name,
          });
          speaker = 'you';
          break;
        }
        case 'assistant': {
          if (!text.trim()) break;
          const historicalSpeaker = jsonField(entry, 'speaker');
          blocks.push({
            kind: 'assistant',
            key: entry.id,
            text,
            speaker:
              typeof historicalSpeaker === 'string'
                ? historicalSpeaker
                : 'albedo',
            plate: speaker !== 'albedo',
            phase: entry.phase ?? null,
            at: at(entry),
          });
          speaker = 'albedo';
          turn.answered = true;
          turn.text = text;
          break;
        }
        case 'thinking':
          if (text.trim())
            blocks.push({
              kind: 'thinking',
              key: entry.id,
              text,
              ms: entry.thinking_duration_ms ?? null,
            });
          break;
        case 'tool':
          if (!entry.tool) break;
          if (entry.tool.status === 'running') {
            // An in-flight call shows until its settled entry replaces it.
            if (!results.has(entry.tool.tool_call_id))
              blocks.push({
                kind: 'tool',
                key: entry.id,
                name: entry.tool.name,
                entry,
                done: false,
                failed: false,
              });
            break;
          }
          turn.tools++;
          for (const change of traceOf(entry)?.changes ?? []) {
            turn.files.add(change.path);
            if (change.kind === 'diff') {
              turn.added += change.added;
              turn.removed += change.removed;
            }
          }
          blocks.push({
            kind: 'tool',
            key: entry.id,
            name: entry.tool.name,
            entry,
            done: true,
            trace: traceOf(entry),
            failed: entry.tool.status === 'failed' || failedTool(entry),
          });
          break;
        case 'note':
        case 'image_fit':
          if (text.trim())
            blocks.push(this.#note(entry.id, text, jsonField(entry, 'origin')));
          break;
        case 'compaction':
          blocks.push({ kind: 'compaction', key: entry.id, text });
          break;
      }
      if (at(entry)) previous = at(entry);
    }
    const called = new Set(
      this.entries.flatMap((entry) =>
        entry.kind === 'tool' && entry.tool ? [entry.tool.tool_call_id] : [],
      ),
    );
    const durable = new Set(
      blocks.flatMap((block) =>
        block.kind === 'shell' ? [block.command.id] : [],
      ),
    );
    return { blocks, turn, speaker, called, durable, notesFrom: noteAt };
  }

  /** A turn's sign-off, once the next one starts or the session rests: its failure, then a face. */
  #ending(turn: Turn | null): Block[] {
    const id = turn?.id;
    const failed = id ? this.failures[id] : undefined;
    const ending: Block[] = failed
      ? [{ kind: 'failure', key: `failure:${id}`, ...failed }]
      : [];
    if (!turn || (!turn.answered && !turn.tools)) return ending;
    const elapsedMs = Math.max(0, turn.last - turn.start);
    const changed = {
      files: turn.files.size,
      added: turn.added,
      removed: turn.removed,
    };
    ending.push({
      kind: 'end',
      key: turn.resumed ? `end:${turn.id}:${turn.from}` : `end:${turn.id}`,
      turnId: turn.id,
      from: turn.from,
      mood: outcome(false, false, elapsedMs),
      seed: turn.last,
      elapsedMs,
      tools: turn.tools,
      text: turn.text,
      changed,
    });
    return ending;
  }

  /** What follows history: the open turn's sign-off, live output, running calls and shell commands, and your sends. */
  #tail({ turn, speaker, called, durable, notesFrom }: Read): Block[] {
    const blocks: Block[] = [];
    // Text still live has not committed yet: signing off now would put the
    // sign-off above the answer, timed without it.
    if (!this.running && !this.live.some((item) => item.text.trim()))
      blocks.push(...this.#ending(turn));
    for (const note of this.#visibleNotes.slice(notesFrom))
      blocks.push(this.#note(`note:${note.id}`, note.text, note.origin));
    for (const item of this.live) {
      if (!item.text.trim()) continue;
      if (item.kind === 'thinking')
        blocks.push({
          kind: 'thinking',
          key: `live:${item.id}`,
          text: item.text,
          ms: null,
        });
      else
        blocks.push({
          kind: 'assistant',
          key: `live:${item.id}`,
          text: item.text,
          plate: speaker !== 'albedo',
          ...(item.frame && { frame: item.frame }),
          phase: null,
        });
    }
    // A call whose entry has committed already shows as that entry.
    for (const item of this.progress) {
      if (!called.has(item.call))
        blocks.push({
          kind: 'progress',
          key: `progress:${item.id}`,
          name: item.name,
          title: item.title,
          preview: item.preview,
        });
    }
    for (const command of this.shellCommands)
      if (!durable.has(command.id))
        blocks.push({ kind: 'shell', key: `shell:${command.id}`, command });
    // A send the inbox holds shows in the queue until the session reads it.
    const waiting = new Set(this.queue.map((item) => item.id));
    for (const send of this.pending) {
      if (send.continuation && !send.error) continue;
      if (!send.error && waiting.has(send.id)) continue;
      const images = send.images.map((image) => ({
        src: image.preview,
        mime: image.mime_type,
      }));
      blocks.push({
        kind: 'user',
        key: `pending:${send.id}`,
        text: send.text,
        images,
        // The payload itself, so an unchanged pending block stays the same object.
        files: send.files,
        from: null,
        gap: null,
        at: send.at,
        state: send.error ? 'failed' : send.accepted ? 'sent' : 'sending',
        error: send.error,
      });
    }
    return blocks;
  }

  /**
   * `blocks` with every one equal to last time's block of its key replaced by
   * that block, so the chat's keyed rows see the same object and redraw
   * nothing: a fresh object would re-run each row's template, timestamps and
   * Markdown included, on every page and every delta.
   */
  #keep(blocks: Block[]): Block[] {
    const shown = new Map<string, Block>();
    const kept = blocks.map((block) => {
      const earlier = this.#shown.get(block.key);
      const same = earlier && alike(earlier, block) ? earlier : block;
      shown.set(block.key, same);
      return same;
    });
    this.#shown = shown;
    return kept;
  }

  /**
   * `#keep` for groups: a work group whose steps are all the same objects
   * stays the same group. A page that starts mid-turn names its first work
   * group after its first step, and the group keeps that name once the page
   * before it arrives.
   */
  #keepGroups(groups: Group[]): Group[] {
    const shown = new Map<string, Group>();
    const kept = groups.map((group) => {
      if (group.kind === 'work' && !this.#shownGroups.has(group.key)) {
        const first = group.steps.find((step) =>
          this.#shownGroups.has(`work:from:${step.key}`),
        );
        if (first) group.key = `work:from:${first.key}`;
      }
      const earlier = this.#shownGroups.get(group.key);
      const same =
        group.kind === 'work' &&
        earlier?.kind === 'work' &&
        earlier.steps.length === group.steps.length &&
        earlier.steps.every((step, index) => step === group.steps[index])
          ? earlier
          : group.kind === 'note' &&
              earlier?.kind === 'note' &&
              earlier.text === group.text &&
              earlier.title === group.title &&
              earlier.jobSummary === group.jobSummary
            ? earlier
            : group;
      shown.set(group.key, same);
      return same;
    });
    this.#shownGroups = shown;
    return kept;
  }
}

function group(blocks: Block[], collapse: boolean): Group[] {
  const answers = new Set<string>();
  if (collapse) {
    // A row the daemon labelled final stays out of its work stretch and one
    // labelled commentary folds. An unlabelled row (older, or still streaming)
    // stays out when it is a turn's last prose: its answer, or what a running
    // turn is writing now, until thinking or a tool call follows it. A turn
    // that ended with no final row wrote its last words beside its last call,
    // so its last prose stays out whatever its label.
    let ended = true;
    let closed = false;
    let lastWords: string | null = null;
    let answered = false;
    const close = () => {
      if (lastWords !== null && !answered) answers.add(lastWords);
    };
    for (const block of blocks.toReversed()) {
      if (block.kind === 'end') {
        close();
        ended = closed = true;
        lastWords = null;
        answered = false;
      } else if (block.kind === 'assistant') {
        if (block.phase === 'final' || (block.phase === null && ended))
          answers.add(block.key);
        if (block.phase === 'final') answered = true;
        if (closed && lastWords === null) lastWords = block.key;
        ended = false;
      } else if (
        block.kind === 'user' ||
        block.kind === 'thinking' ||
        block.kind === 'tool' ||
        block.kind === 'progress'
      )
        ended = false;
    }
    close();
  }
  const groups: Group[] = [];
  for (const block of blocks) {
    const last = groups.at(-1);
    if (
      block.kind === 'thinking' ||
      block.kind === 'tool' ||
      block.kind === 'progress' ||
      (collapse && block.kind === 'assistant' && !answers.has(block.key))
    ) {
      if (last?.kind === 'work') last.steps.push(block);
      else
        groups.push({
          kind: 'work',
          key: last ? `work:${last.key}` : `work:from:${block.key}`,
          steps: [block],
        });
    } else if (block.kind === 'note') {
      // Job and cell completions arrive as a run of notes; one row covers them.
      const summary = summarizeJobNote(block.text);
      if (summary === null) groups.push(block);
      else if (last?.kind === 'note' && last.jobSummary) {
        last.text = `${last.text}\n${block.text}`;
        last.jobSummary = summarizeJobNote(last.text) ?? last.jobSummary;
      } else
        groups.push({
          kind: 'note',
          key: block.key,
          text: block.text,
          jobSummary: summary,
        });
    } else groups.push(block);
  }
  return groups;
}
