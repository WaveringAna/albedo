// A home multiplexes its live follows over one WebSocket, and each follow
// resumes after its last fully handled batch.
import type { components } from '../api.gen';
import {
  apiHome,
  sessionTarget,
  defaultHome,
  type ApiHome,
  type ApiSocket,
} from './transport';

type Schema = components['schemas'];
type SessionEvent = Extract<
  Schema['SessionEvent'],
  { type: keyof typeof sessionPayloads }
>;
export type CollectionEvent = Schema['CollectionBatch']['events'][number];

type Snapshot = Partial<
  Pick<
    Schema['ResetBatch']['snapshot'],
    | 'status'
    | 'usage'
    | 'history'
    | 'active_output'
    | 'current_progress'
    | 'shell_commands'
    | 'side_question'
  >
>;

// A reset supplies the starting snapshot for any following events.
export type SessionBatch = Pick<
  Schema['SessionBatch'],
  'generation' | 'cursor'
> &
  (
    | { kind: 'reset'; snapshot: Snapshot; events: SessionEvent[] }
    | { kind: 'replay'; events: SessionEvent[] }
  );

const RETRY = { first: 500, most: 5000 };
type FollowState = {
  key?: string;
  background: boolean;
  onState: (connected: boolean) => void;
  delay: number;
  retry?: ReturnType<typeof setTimeout>;
};

type Subscription =
  | {
      kind: 'session';
      sessionId: string;
      onBatch: (batch: SessionBatch) => void;
      after?: {
        after_generation: Schema['Generation'];
        after_seq: Schema['Counter'];
      };
    }
  | { kind: 'list'; onEvents: (events: CollectionEvent[]) => void };
type Follow = FollowState & Subscription;

export type IdleWatch = {
  generation: string;
  cursor: number;
  position: number;
  usage?: Snapshot['usage'];
};

/** Only renew a clean baseline when a whole turn has landed. The cache
 * checks the durable position again before storing this cursor. */
export function completedWatch(
  previous: IdleWatch | undefined,
  batch: SessionBatch,
  position: number | null,
  usage: Snapshot['usage'] | null,
): IdleWatch | undefined {
  if (batch.kind === 'reset') return idleWatch(batch);
  if (
    !previous ||
    previous.generation !== batch.generation ||
    batch.events.some(
      (e) => e.type === 'side_question' || e.type === 'shell_command',
    )
  )
    return;
  if (
    !position ||
    position <= previous.position ||
    batch.cursor <= previous.cursor ||
    batch.events.at(-1)?.type !== 'turn_completed'
  )
    return previous;
  const status = batch.events.findLast((e) => e.type === 'status')?.data;
  if (status?.phase !== 'idle' || status.blocking_reason || status.compaction)
    return previous;
  return {
    generation: batch.generation,
    cursor: batch.cursor,
    position,
    usage: usage ?? undefined,
  };
}

/** Only a clean idle reset is reproducible without retaining live or queued content. */
export function idleWatch(batch: SessionBatch): IdleWatch | undefined {
  if (batch.kind !== 'reset' || batch.events.length) return;
  const s = batch.snapshot;
  if (
    s.status?.phase !== 'idle' ||
    s.status.blocking_reason ||
    s.status.compaction ||
    s.active_output?.length ||
    s.current_progress?.length ||
    s.shell_commands?.length ||
    s.side_question ||
    !s.history?.high_water
  )
    return;
  return {
    generation: batch.generation,
    cursor: batch.cursor,
    position: s.history.high_water,
    usage: s.usage,
  };
}

/** A wire value as it arrives: the schema's field names, nothing checked yet. */
type Unchecked<T> = { [Field in keyof T]?: unknown };

function record<T = Record<string, unknown>>(
  value: unknown,
): value is Unchecked<T> {
  return !!value && typeof value === 'object' && !Array.isArray(value);
}

function counter(value: unknown): value is number {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0;
}

function strings(value: unknown): value is string[] {
  return (
    Array.isArray(value) && value.every((item) => typeof item === 'string')
  );
}

function optional(value: unknown, valid: (value: unknown) => boolean) {
  return value == null || valid(value);
}

function string(value: unknown): value is string {
  return typeof value === 'string';
}

function number(value: unknown) {
  return typeof value === 'number' && Number.isFinite(value);
}

function compaction(value: unknown) {
  return (
    record<Schema['CompactionProgress']>(value) &&
    string(value.strategy) &&
    string(value.stage) &&
    counter(value.completed) &&
    optional(value.total, counter) &&
    optional(value.active, counter) &&
    string(value.started_at)
  );
}

function reason(value: unknown) {
  return (
    record<Schema['SafeReason']>(value) &&
    string(value.code) &&
    string(value.detail)
  );
}

function status(value: unknown) {
  return (
    record<Schema['SessionStatus']>(value) &&
    optional(value.phase, string) &&
    optional(value.run_id, string) &&
    optional(value.interrupt_requested, boolean) &&
    optional(value.blocking_reason, reason) &&
    optional(value.compaction, compaction)
  );
}

function progress(value: unknown) {
  return (
    record<Schema['ToolProgress']>(value) &&
    string(value.call_id) &&
    optional(value.tool_call_id, string) &&
    string(value.name) &&
    optional(value.title, string) &&
    optional(
      value.preview,
      (preview) =>
        record<Schema['ProgressPreview']>(preview) && string(preview.text),
    )
  );
}

function usage(value: unknown) {
  if (!record<Schema['Usage']>(value)) return false;
  const counters = [
    value.prompt_tokens,
    value.cached_prompt_tokens,
    value.cache_write_tokens,
    value.completion_tokens,
    value.total_tokens,
    value.cache_miss_tokens,
    value.cache_drift_tokens,
  ];
  return (
    counters.every((item) => optional(item, counter)) &&
    optional(value.model, string) &&
    optional(value.observed_at, string) &&
    optional(value.elapsed_ms, number) &&
    optional(value.tokens_per_second, number) &&
    optional(
      value.spent,
      (cost) =>
        record<Schema['Cost']>(cost) && number(cost.usd) && string(cost.basis),
    ) &&
    optional(value.size, record) &&
    Array.isArray(value.cache_fade) &&
    value.cache_fade.every(
      (step) =>
        record<Schema['Usage']['cache_fade'][number]>(step) &&
        string(step.at) &&
        optional(step.cached_tokens, counter),
    )
  );
}

function snapshotOf(value: unknown): Snapshot {
  if (
    !record<Snapshot>(value) ||
    !optional(value.status, status) ||
    !optional(value.usage, usage) ||
    !optional(
      value.history,
      (history) =>
        record<Schema['HistoryPage']>(history) &&
        optional(history.high_water, counter),
    ) ||
    !optional(
      value.active_output,
      (outputs) =>
        Array.isArray(outputs) &&
        outputs.every(
          (output) =>
            record<Schema['ActiveOutput']>(output) &&
            string(output.kind) &&
            string(output.message_id) &&
            optional(output.text, string),
        ),
    ) ||
    !optional(
      value.current_progress,
      (items) => Array.isArray(items) && items.every(progress),
    ) ||
    !optional(value.shell_commands, Array.isArray)
  )
    throw new Error('invalid stream snapshot');
  return value as Snapshot;
}

function activity(value: unknown) {
  return (
    record<Schema['Activity']>(value) &&
    optional(value.observed_at, string) &&
    optional(
      value.lines,
      (lines) =>
        Array.isArray(lines) &&
        lines.every(
          (line) =>
            record<Schema['Activity']['lines'][number]>(line) &&
            string(line.kind) &&
            string(line.text),
        ),
    ) &&
    optional(
      value.latest_answer,
      (answer) =>
        record<NonNullable<Schema['Activity']['latest_answer']>>(answer) &&
        string(answer.message_id),
    ) &&
    optional(
      value.latest_input,
      (input) =>
        record<NonNullable<Schema['Activity']['latest_input']>>(input) &&
        string(input.input_id) &&
        string(input.source),
    ) &&
    optional(
      value.current_request,
      (request) =>
        record<Schema['AgentRequest']>(request) &&
        string(request.input_id) &&
        string(request.text),
    ) &&
    optional(value.latest_progress, string)
  );
}

type PayloadCheck = (data: Record<string, unknown>) => boolean;
/** A check per event type, reading only fields that the event's schema has. */
type PayloadChecks<Event extends { type: string; data: unknown }> = {
  [Type in Event['type']]: (
    data: Unchecked<Extract<Event, { type: Type }>['data']>,
  ) => boolean;
};

function boolean(value: unknown) {
  return typeof value === 'boolean';
}

function delta(data: Unchecked<Schema['SessionTextEvent']['data']>) {
  return string(data.message_id) && string(data.text);
}

const sessionPayloads = {
  status,
  usage,
  text: delta,
  thinking: delta,
  error: (data) => optional(data.run_id, string) && string(data.message),
  invalidate: (data) => string(data.kind) && string(data.url),
  // The consumers already validate the receipt and the exchange.
  shell_command: (data) => data.shell_command !== undefined,
  side_question: (data) => data.side_question !== undefined,
  tool_progress: (data) => optional(data.progress, progress),
  tool: (data) => string(data.progress_call_id),
  committed: (data) =>
    optional(data.high_water, counter) &&
    optional(data.replaces_all_live, boolean) &&
    optional(data.replaces_live_ids, strings),
  turn_completed: (data) =>
    string(data.run_id) &&
    optional(
      data.outcome,
      (outcome) =>
        record<Schema['SafeReason']>(outcome) && string(outcome.detail),
    ),
  note: (data) => string(data.origin) && string(data.text),
  // The transcript reads only that a message committed, then rereads history.
  message: () => true,
} satisfies Partial<PayloadChecks<Schema['SessionEvent']>>;

const collectionPayloads: PayloadChecks<CollectionEvent> = {
  ready: () => true,
  overflow: () => true,
  reset: (data) => optional(data.reason, string),
  activity: (data) =>
    string(data.session_id) &&
    optional(
      data.cursor,
      (cursor) =>
        record<Schema['Cursor']>(cursor) &&
        string(cursor.generation) &&
        counter(cursor.sequence),
    ) &&
    optional(
      data.current_progress,
      (items) => Array.isArray(items) && items.every(progress),
    ) &&
    optional(data.status, status) &&
    optional(data.activity, activity),
  mail: (data) =>
    string(data.mail_id) &&
    string(data.receiver_session_id) &&
    optional(data.sender_session_id, string) &&
    boolean(data.notifies),
  invalidate: (data) =>
    optional(data.urls, strings) &&
    optional(data.session_ids, strings) &&
    optional(data.scope_dirty, boolean),
};

// Check what consumers read. A future event type may advance the cursor
// even when this browser has no consumer for its payload.
function decodeEvents<Event>(
  values: unknown[],
  checks: Record<string, PayloadCheck>,
  sequenced = false,
): Event[] {
  const events: Event[] = [];
  for (const value of values) {
    if (!record(value) || !string(value.type))
      throw new Error('invalid stream event');
    const { type, data } = value;
    if (sequenced && (type === 'reset' || type === 'failure'))
      throw new Error('misplaced session batch event');
    if (!Object.hasOwn(checks, type)) continue;
    if (
      !record(data) ||
      !checks[type](data) ||
      (sequenced && !counter(value.sequence))
    )
      throw new Error(`invalid stream event: ${type}`);
    events.push(value as Event);
  }
  return events;
}

function sessionBatchOf(
  value: Unchecked<Schema['ResetBatch']>,
  events: unknown[],
): SessionBatch {
  const { generation, cursor } = value;
  if (typeof generation !== 'string' || !generation || !counter(cursor))
    throw new Error('invalid session batch cursor');
  const first: unknown = events[0];
  if (record<Schema['ResetEvent']>(first) && first.type === 'reset') {
    if (
      !optional(
        first.data,
        (data) =>
          record<Schema['ResetEvent']['data']>(data) &&
          optional(data.reason, string),
      )
    )
      throw new Error('invalid stream reset');
    return {
      kind: 'reset',
      generation,
      cursor,
      snapshot: snapshotOf(value.snapshot),
      events: decodeEvents<SessionEvent>(
        events.slice(1),
        sessionPayloads,
        true,
      ),
    };
  }
  if (value.snapshot !== undefined) throw new Error('snapshot without reset');
  return {
    kind: 'replay',
    generation,
    cursor,
    events: decodeEvents<SessionEvent>(events, sessionPayloads, true),
  };
}

type EventStream = ReturnType<typeof createStream>;
const streams = new WeakMap<ApiHome, EventStream>();

/** All follows for a home share its event socket, even across retries. */
export function eventStream(home: ApiHome) {
  let stream = streams.get(home);
  if (!stream) {
    stream = createStream(home);
    streams.set(home, stream);
  }
  return stream;
}

function createStream(home: ApiHome) {
  let nextKey = 0;
  let socket: ApiSocket | null = null;
  let socketDelay = RETRY.first;
  let opening: ReturnType<typeof setTimeout> | undefined;
  let heartbeat: ReturnType<typeof setInterval> | undefined;
  let reconnect: ReturnType<typeof setTimeout> | undefined;
  const follows = new Set<Follow>();
  const attachments = new Map<string, Follow>();

  function forgetAttachment(follow: Follow) {
    if (follow.key) attachments.delete(follow.key);
    follow.key = undefined;
  }

  function disconnected(follow: Follow) {
    clearTimeout(follow.retry);
    follow.retry = undefined;
    forgetAttachment(follow);
    follow.onState(false);
  }

  function clearSocketTimers() {
    clearTimeout(opening);
    clearInterval(heartbeat);
  }

  function closeSocket() {
    clearSocketTimers();
    clearTimeout(reconnect);
    reconnect = undefined;
    const previous = socket;
    socket = null;
    previous?.close();
    for (const follow of follows.values()) disconnected(follow);
  }

  function active(follow: Follow) {
    return !document.hidden || follow.background;
  }

  function hasActive() {
    return [...follows.values()].some(active);
  }

  function visibilityChanged() {
    if (!hasActive()) closeSocket();
    else {
      for (const follow of follows.values()) {
        if (!active(follow) && follow.key) {
          if (socket?.readyState === WebSocket.OPEN)
            socket.send(JSON.stringify({ key: follow.key, type: 'stop' }));
          disconnected(follow);
        }
      }
      ensureSocket();
      for (const follow of follows.values())
        if (active(follow)) sendFollow(follow);
    }
  }

  function retrySocket() {
    clearSocketTimers();
    socket = null;
    for (const follow of follows.values()) disconnected(follow);
    if (!hasActive()) return;
    reconnect = setTimeout(ensureSocket, socketDelay);
    socketDelay = Math.min(RETRY.most, socketDelay * 2);
  }

  function ensureSocket() {
    if (!hasActive() || socket) return;
    clearTimeout(reconnect);
    reconnect = undefined;
    let ws: ApiSocket;
    try {
      ws = home.openApiSocket('/events');
    } catch {
      // A restored board can ask before its paired machine is discovered.
      retrySocket();
      return;
    }
    socket = ws;
    let lastMessage = Date.now();
    opening = setTimeout(() => ws.close(), 5000);

    ws.onopen = () => {
      if (socket !== ws || !hasActive()) {
        ws.close();
        return;
      }
      clearTimeout(opening);
      socketDelay = RETRY.first;
      heartbeat = setInterval(() => {
        if (Date.now() - lastMessage > 45000) ws.close();
        else if (ws.readyState === WebSocket.OPEN)
          ws.send(JSON.stringify({ type: 'ping' }));
      }, 15000);
      for (const follow of follows.values()) sendFollow(follow);
    };
    ws.onmessage = (event) => {
      if (socket !== ws) return;
      lastMessage = Date.now();
      try {
        receive(String(event.data));
      } catch {
        ws.close();
      }
    };
    ws.onerror = () => ws.close();
    ws.onclose = () => {
      if (socket === ws) retrySocket();
    };
  }

  function sendFollow(follow: Follow) {
    if (
      !active(follow) ||
      follow.key ||
      !socket ||
      socket.readyState !== WebSocket.OPEN
    )
      return;
    clearTimeout(follow.retry);
    follow.retry = undefined;
    const key = `tab-${++nextKey}`;
    const value =
      follow.kind === 'list'
        ? { key, type: 'sessions' }
        : {
            key,
            type: 'session',
            session_id: follow.sessionId,
            tail: 0,
            ...follow.after,
          };
    socket.send(JSON.stringify(value));
    follow.key = key;
    attachments.set(key, follow);
  }

  function consume(follow: Follow, value: unknown) {
    if (!follows.has(follow) || !active(follow)) return;
    if (!record<Schema['ResetBatch']>(value) || !Array.isArray(value.events))
      throw new Error('invalid stream batch');
    const first: unknown = value.events[0];
    if (record(first) && first.type === 'failure') return;
    if (follow.kind === 'session') {
      const batch = sessionBatchOf(value, value.events);
      follow.onBatch(batch);
      follow.after = {
        after_generation: batch.generation,
        after_seq: batch.cursor,
      };
    } else {
      follow.onEvents(
        decodeEvents<CollectionEvent>(value.events, collectionPayloads),
      );
    }
    follow.delay = RETRY.first;
    if (follows.has(follow)) follow.onState(true);
  }

  function receive(raw: string) {
    let value: unknown;
    try {
      value = JSON.parse(raw);
    } catch {
      return;
    }
    if (!record(value) || typeof value.key !== 'string') return;
    const follow = attachments.get(value.key);
    if (!follow) return;
    if ('batch' in value) {
      consume(follow, value.batch);
    } else if (value.end || value.failure) {
      disconnected(follow);
      if (!follows.has(follow) || !active(follow)) return;
      const wait = follow.delay;
      follow.delay = Math.min(RETRY.most, follow.delay * 2);
      follow.retry = setTimeout(() => {
        follow.retry = undefined;
        if (!follows.has(follow) || !active(follow)) return;
        ensureSocket();
        sendFollow(follow);
      }, wait);
    }
  }

  function subscribe(
    subscription: Subscription,
    onState: (connected: boolean) => void,
    background = false,
  ): () => void {
    const follow: Follow = {
      ...subscription,
      background,
      onState,
      delay: RETRY.first,
    };
    if (!follows.size)
      document.addEventListener('visibilitychange', visibilityChanged);
    follows.add(follow);
    try {
      ensureSocket();
      // onopen handles pending follows; an open socket needs this one now.
      sendFollow(follow);
    } catch (error) {
      stop();
      throw error;
    }
    return stop;

    function stop() {
      if (!follows.delete(follow)) return;
      if (!follows.size)
        document.removeEventListener('visibilitychange', visibilityChanged);
      const key = follow.key;
      forgetAttachment(follow);
      clearTimeout(follow.retry);
      if (key && socket?.readyState === WebSocket.OPEN) {
        socket.send(JSON.stringify({ key, type: 'stop' }));
      }
      if (!hasActive()) closeSocket();
    }
  }

  function follow(
    sessionId: string,
    onBatch: (batch: SessionBatch) => void,
    onState: (connected: boolean) => void,
    saved?: IdleWatch,
  ): () => void {
    let after;
    if (
      saved &&
      typeof saved.generation === 'string' &&
      /^[a-zA-Z0-9_-]{22}$/.test(saved.generation) &&
      counter(saved.cursor) &&
      counter(saved.position) &&
      optional(saved.usage, usage)
    ) {
      onBatch({
        kind: 'reset',
        generation: saved.generation,
        cursor: saved.cursor,
        events: [],
        snapshot: {
          status: {
            phase: 'idle',
            run_id: null,
            interrupt_requested: false,
            blocking_reason: null,
          },
          usage: saved.usage,
          history: {
            high_water: saved.position,
            items: [],
            older: null,
            newer: null,
          },
        },
      });
      after = { after_generation: saved.generation, after_seq: saved.cursor };
    }
    return subscribe({ kind: 'session', sessionId, onBatch, after }, onState);
  }

  function followSessions(
    onEvents: (events: CollectionEvent[]) => void,
    onState: (connected: boolean) => void,
    background = false,
  ): () => void {
    return subscribe({ kind: 'list', onEvents }, onState, background);
  }

  return { follow, followSessions };
}

export const follow: EventStream['follow'] = (key, onBatch, onState, saved) => {
  const { machine, id } = sessionTarget(key);
  return eventStream(apiHome(machine)).follow(
    id,
    onBatch,
    onState,
    machine ? undefined : saved,
  );
};

export const followSessions: EventStream['followSessions'] = (...args) =>
  eventStream(defaultHome).followSessions(...args);
