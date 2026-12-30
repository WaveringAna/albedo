// daemon e2e tests cannot see which inactive-board chats the browser keeps observing
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';
import { flush, get, set, state } from 'svelte/internal/client';

let nextModule = 0;
const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}#${++nextModule}`;
// Node's default SvelteMap is a plain Map. Exercise the browser's invalidation.
const imports = new Map([
  [
    'svelte/reactivity',
    new URL('./index-client.js', import.meta.resolve('svelte/reactivity')).href,
  ],
]);
async function load(name) {
  let code = stripTypeScriptTypes(
    await readFile(
      new URL(`../../../src/lib/${name}`, import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  );
  if (name.includes('.svelte.'))
    code = compileModule(code, { filename: name, generate: 'client' }).js.code;
  const dir = name.includes('/') ? name.slice(0, name.lastIndexOf('/')) : '';
  code = code.replace(/from (['"])(.*?)\1/g, (_, _quote, path) => {
    let key = path;
    if (path.startsWith('.')) {
      const parts = (dir ? dir.split('/') : []).concat(path.split('/'));
      const out = [];
      for (const part of parts) {
        if (!part || part === '.') continue;
        if (part === '..') out.pop();
        else out.push(part);
      }
      key = out.join('/');
    }
    return `from ${JSON.stringify(imports.get(key) ?? imports.get(path) ?? import.meta.resolve(path))}`;
  });
  const url = moduleURL(code);
  imports.set(name.replace(/\.ts$/, ''), url);
  return import(url);
}
const session = (id, parent_id = null) => ({
  id,
  parent_id,
  root_id: parent_id ?? id,
  status: { phase: 'idle', blocking_reason: null },
  activity: { latest_answer: { message_id: 'old' } },
  preferences: { pinned: false, archived: false },
});

async function browser(t, paired = false) {
  const root = session('root');
  const child = session('child', root.id);
  const older = session('older');
  const records = new Map([root, child, older].map((s) => [s.id, s]));
  const reads = [];
  const timers = new Map();
  const listeners = new Map();
  const sent = [];
  let socket;
  let nextTimer = 0;
  const saved = new Map();
  const install = (name, value) => {
    saved.set(name, Object.getOwnPropertyDescriptor(globalThis, name));
    Object.defineProperty(globalThis, name, {
      configurable: true,
      writable: true,
      value,
    });
  };
  t.after(() => {
    for (const [name, descriptor] of saved) {
      if (descriptor) Object.defineProperty(globalThis, name, descriptor);
      else delete globalThis[name];
    }
  });
  install('document', {
    title: 'albedo',
    hidden: false,
    hasFocus: () => true,
    querySelector: () => null,
    addEventListener(name, fn) {
      if (!listeners.has(name)) listeners.set(name, []);
      listeners.get(name).push(fn);
    },
  });
  install('window', { addEventListener() {} });
  install('localStorage', { getItem: () => null });
  install('location', { protocol: 'http:', host: 'fixture' });
  install('setTimeout', (fn, delay) => {
    const id = ++nextTimer;
    timers.set(id, { fn, delay });
    return id;
  });
  install('clearTimeout', (id) => timers.delete(id));
  install('setInterval', () => ++nextTimer);
  install('clearInterval', () => {});
  install(
    'WebSocket',
    class {
      static OPEN = 1;
      readyState = 0;
      constructor() {
        socket = this;
      }
      send(value) {
        sent.push(JSON.parse(value));
      }
      close() {
        this.readyState = 3;
        this.onclose?.();
      }
    },
  );
  const boards = {
    tabs: [{ id: 'background' }, { id: 'here' }],
    active: 'here',
    board: null,
    sessionIds: (id) => (id === 'background' ? ['child', 'older'] : []),
    hasSession: (id) => ['child', 'older'].includes(id),
    referencedSessionIds: () => new Set(['child', 'older']),
  };
  install('__sessionAttention', {
    boards,
    list: async () => ({ items: [records.get('root')], next: null }),
    read: async (id) => {
      reads.push(id);
      return records.get(id);
    },
  });
  imports.set(
    'api',
    moduleURL(`
    export const apiClient = { use() {} };
    export class ApiError extends Error {
      constructor(status) { super(String(status)); this.status = status; }
    }
    export const listSessions = (...args) => globalThis.__sessionAttention.list(...args);
    export const getSession = (id) => globalThis.__sessionAttention.read(id);
    export const listGlobalExtensions = async () => [];
    export const configureSession = (...args) => globalThis.__sessionAttention.save(...args);
  `),
  );
  imports.set(
    'workspace/cache',
    moduleURL(`
    export function forgetWorkspace() {}
    export const workspaceSessionLimit = 24;
    export const readSummaries = () => globalThis.__sessionAttention.cache;
    export const writeSummaries = (_, value) => { globalThis.__sessionAttention.cache = value; };
    export const evictSession = (id) => { globalThis.__sessionAttention.evicted = id; };
  `),
  );
  imports.set(
    'settings/ui-settings.svelte',
    moduleURL(
      'export const uiSettings = { refresh() {} }; export function refreshPeerSettings() {}',
    ),
  );
  imports.set(
    'board/boards.svelte',
    moduleURL('export const boards = globalThis.__sessionAttention.boards;'),
  );
  imports.set(
    'ui/layout.svelte',
    moduleURL('export const layout = { phone: false, focus: null };'),
  );
  imports.set('tiles/tree', moduleURL('export const paneTrail = () => null;'));
  imports.set(
    'ui/prefs.svelte',
    moduleURL(
      "export const prefs = { sessionFilter: '-is:children -is:empty' };",
    ),
  );
  const { sessionRecords } = await load('transcript/session-records.svelte.ts');
  await load('api/session-filter.ts');
  await load('transcript/moods.ts');
  await load('transcript/live.svelte.ts');
  await load('sessions/attention.ts');
  const { notifications } = await load('sessions/notifications.svelte.ts');
  const transport = await load('api/transport.ts');
  if (paired) transport.installApiTransport({ socket: () => new WebSocket() });
  await load('api/stream.ts');
  await load('pairing/pairing-key.ts');
  imports.set(
    'pairing/replicas',
    moduleURL('export const replicaIndex = async () => ({ replicas: [] });'),
  );
  await load('pairing/mesh.svelte.ts');
  const { sessions } = await load('sessions/sessions.svelte.ts');
  const settle = async () => {
    await new Promise((resolve) => setImmediate(resolve));
    flush();
  };
  const browse = state(false);
  const api = globalThis.__sessionAttention;
  api.cache = {
    list: [session('cached')],
    agents: [
      { ...child, activity: { latest_answer: { message_id: 'before' } } },
    ],
  };
  sessions.start(() => get(browse));
  await settle();
  socket.readyState = WebSocket.OPEN;
  socket.onopen();
  const subscription = sent.find((message) => message.type === 'sessions');
  assert.equal(
    subscription.scope,
    undefined,
    'the list follow watches every session',
  );
  const emit = (events) => {
    socket.onmessage({
      data: JSON.stringify({
        key: subscription.key,
        batch: { events },
      }),
    });
  };
  const activity = (id, phase, answer) => ({
    type: 'activity',
    data: {
      session_id: id,
      status: { phase, blocking_reason: null },
      activity: {
        lines: [],
        observed_at: '2026-10-02T14:00:00Z',
        latest_answer: { message_id: answer },
      },
    },
  });
  const tick = async (delay) => {
    const [id, timer] = [...timers].find(([, timer]) => timer.delay === delay);
    timers.delete(id);
    timer.fn();
    await settle();
  };
  return {
    api,
    sessions,
    sessionRecords,
    notifications,
    boards,
    records,
    reads,
    sent,
    emit,
    activity,
    tick,
    listeners,
    browse,
    settle,
  };
}

test('inactive-board children and older roots stay observed without mounted chat streams', async (t) => {
  const {
    sessions,
    sessionRecords,
    notifications,
    boards,
    records,
    reads,
    sent,
    emit,
    activity,
    tick,
    listeners,
  } = await browser(t);
  const child = records.get('child');
  const root = records.get('root');
  assert.deepEqual(reads.sort(), ['child', 'older']);
  assert.equal(document.title, 'albedo', 'loading old answers is not unread');
  assert.deepEqual(
    sessions.list.map((s) => s.id),
    ['root'],
    'children stay out of the sidebar',
  );
  emit([
    activity('child', 'generating', 'old'),
    activity('child', 'idle', 'new'),
  ]);
  assert.ok(notifications.unread.has('child'));
  assert.ok(notifications.flashing.has('child'));
  assert.equal(sessions.byId.get('child').status.phase, 'idle');
  emit([activity('older', 'idle', 'new')]);
  assert.ok(
    notifications.unread.has('older'),
    'open roots outside the sidebar page are observed too',
  );
  assert.equal(sent.filter((message) => message.type === 'session').length, 0);

  notifications.read('child');
  boards.active = 'background';
  emit([activity('child', 'idle', 'newer')]);
  assert.ok(notifications.unread.has('child'));
  assert.ok(!notifications.flashing.has('child'), 'visible boards stay quiet');
  notifications.read('child');
  boards.active = 'here';
  emit([
    {
      type: 'mail',
      data: {
        mail_id: 'mail',
        sender_session_id: 'root',
        receiver_session_id: 'child',
        kind: 'message',
        external: false,
        answer: false,
        notifies: true,
      },
    },
  ]);
  assert.ok(
    notifications.unread.has('child'),
    'mail can mark a child as well as a root',
  );

  notifications.read('child');
  records.set('child', {
    ...child,
    activity: { latest_answer: { message_id: 'after-drop' } },
  });
  emit([{ type: 'reset', data: { reason: 'initial' } }]);
  await tick(150);
  assert.ok(
    notifications.unread.has('child'),
    'a reconnect read recovers a missed completion',
  );
  notifications.read('child');
  document.hidden = true;
  for (const fn of listeners.get('visibilitychange')) fn();
  emit([activity('child', 'idle', 'while-hidden')]);
  assert.ok(notifications.unread.has('child'));
  assert.ok(notifications.flashing.has('child'));

  await t.test(
    'pinning only changes records from the selected home',
    async () => {
      const machine = 'a'.repeat(64);
      const id = `${machine}~root`;
      const peer = { ...session(id), configuration_etag: 'peer' };
      sessionRecords.remote.set(machine, [peer]);
      const saves = [];
      globalThis.__sessionAttention.save = (key, patch, etag) =>
        new Promise((resolve, reject) =>
          saves.push({ key, patch, etag, resolve, reject }),
        );
      const pin = sessions.mark(id, { pinned: true });
      assert.ok(sessions.byId.get(id).preferences.pinned);
      assert.equal(sessions.byId.get('root'), root);
      const save = saves.shift();
      assert.equal(save.key, id);
      assert.equal(save.etag, 'peer');
      save.resolve({
        etag: 'confirmed',
        value: { ...peer, preferences: save.patch.preferences },
      });
      await pin;
      assert.equal(sessions.byId.get(id).configuration_etag, 'confirmed');
      const archive = sessions.mark(id, { archived: true });
      assert.ok(sessions.byId.get(id).preferences.archived);
      saves.shift().reject(new Error('offline'));
      await archive;
      assert.equal(sessions.byId.get(id).preferences.archived, false);
      assert.ok(sessions.byId.get(id).preferences.pinned);
      assert.equal(sessions.byId.get('root'), root);
      sessionRecords.remote.delete(machine);
    },
  );

  await t.test(
    'late open reads preserve a session the client has since learned about',
    async () => {
      const reads = [];
      globalThis.__sessionAttention.read = () =>
        new Promise((resolve, reject) => reads.push({ resolve, reject }));
      for (const outcome of ['success', 'missing']) {
        const id = `late-${outcome}`;
        const opening = sessions.ensure(id);
        assert.equal(sessions.byId.has(id), false);

        const current = { ...session(id, root.id), name: 'renamed agent' };
        sessions.adopt(current);
        const read = reads.shift();
        if (outcome === 'success') read.resolve(session(id, root.id));
        else {
          const { ApiError } = await import(imports.get('api'));
          read.reject(new ApiError(404));
        }

        assert.equal(await opening, true);
        assert.equal(sessions.byId.get(id), current);
      }
    },
  );
});

test('a paired board seeds cached records then reads once at reset and expands on demand', async (t) => {
  const {
    api,
    sessions,
    notifications,
    reads,
    emit,
    tick,
    browse,
    settle,
    activity,
  } = await browser(t, true);
  assert.equal(sessions.loaded, false);
  assert.equal(sessions.list[0].id, 'cached');
  assert.ok(sessions.byId.has('child'));
  assert.deepEqual(reads, []);
  const pages = [];
  const pin = session('pinned');
  pin.preferences.pinned = true;
  const rows = Array.from({ length: 40 }, (_, i) => session(`recent-${i}`));
  const cursor = (sequence) => ({ generation: 'live', sequence });
  rows[0].cursor = cursor(1);
  api.list = async (_, { filter, limit }) => {
    if (filter.pinned) return { items: [pin], next: null };
    const { promise, resolve } = Promise.withResolvers();
    pages.push({
      limit,
      resolve: () =>
        resolve({ items: rows.slice(0, limit), next: limit ? 'more' : null }),
    });
    return promise;
  };
  emit([
    { type: 'ready', data: {} },
    { type: 'reset', data: { reason: 'initial' } },
  ]);
  await tick(0);
  assert.equal(pages.length, 1);
  assert.ok(pages[0].limit < rows.length);
  pages[0].resolve();
  await settle();
  assert.equal(sessions.loaded, true);
  assert.deepEqual(sessions.pins, [pin]);
  assert.deepEqual(reads.sort(), ['child', 'older']);
  assert.equal(
    notifications.unread.size,
    0,
    'old cached answers are not a live baseline',
  );
  assert.equal(sessions.byId.has('cached'), false);

  set(browse, true);
  flush();
  await tick(0);
  const event = activity(rows[0].id, 'generating', 'old');
  event.data.cursor = cursor(2);
  const stale = activity(rows[0].id, 'idle', 'old');
  stale.data.cursor = cursor(1);
  emit([
    event,
    stale,
    { type: 'invalidate', data: { session_ids: ['child'] } },
  ]);
  await tick(150);
  assert.equal(pages.length, 2, 'an invalidation does not restart a slow read');
  pages[1].resolve();
  await settle();
  assert.ok(sessions.byId.has('recent-39'));
  assert.equal(sessions.byId.get(rows[0].id).status.phase, 'generating');
  assert.ok(api.cache.agents.length + api.cache.list.length <= 24);
  assert.ok(api.cache.list.some((s) => s.id === pin.id));

  set(browse, false);
  flush();
  await tick(0);
  assert.equal(pages[2].limit, pages[0].limit, 'catch-up uses current demand');
  const { ApiError } = await import(imports.get('api'));
  api.read = async (id) => {
    throw new ApiError(id === 'older' ? 404 : 503);
  };
  pages[2].resolve();
  await settle();
  assert.equal(sessions.byId.get(rows[0].id).status.phase, 'generating');
  assert.equal(api.evicted, 'older');
  assert.ok(!sessions.byId.has('older'));
  assert.ok(sessions.byId.has('child'));
  assert.equal(
    api.cache.agents.length,
    0,
    'a failed read cannot renew a cache entry',
  );
});

test('a peer list arriving first neither starts primary reads nor supplies its cache', async (t) => {
  const {
    api,
    sessions,
    sessionRecords,
    reads,
    records,
    boards,
    tick,
    settle,
  } = await browser(t, true);
  const machine = 'b'.repeat(64);
  const peer = session(`${machine}~child`);
  records.set(peer.id, peer);
  boards.referencedSessionIds = () => new Set(['child', 'older', peer.id]);
  sessionRecords.remote.set(machine, [peer]);
  await settle();
  assert.equal(sessions.loaded, true);
  assert.deepEqual(reads, []);
  await tick(4000);
  assert.deepEqual(reads.sort(), ['child', 'older']);
  assert.equal(sessions.byId.get(peer.id), peer);
  assert.equal(sessions.byId.get('child'), records.get('child'));
  assert.deepEqual(api.cache.agents.map((s) => s.id).sort(), [
    'child',
    'older',
  ]);
  assert.deepEqual(
    api.cache.list.map((s) => s.id),
    ['root'],
  );
});

test('a paired board polls if the first follow stalls and recovers a hidden completion at reset', async (t) => {
  const { sessions, tick, emit, records, listeners, notifications } =
    await browser(t, true);
  await tick(4000);
  assert.equal(sessions.loaded, true);
  records.set('child', {
    ...records.get('child'),
    activity: { latest_answer: { message_id: 'while disconnected' } },
  });
  emit([
    { type: 'ready', data: {} },
    { type: 'reset', data: {} },
  ]);
  document.hidden = true;
  for (const fn of listeners.get('visibilitychange')) fn();
  await tick(0);
  assert.ok(notifications.unread.has('child'));
});

test('late family and open results keep the live cursor and cannot finish a newer turn', async (t) => {
  const { sessions, emit, activity, notifications, records } = await browser(t);
  const cursor = (sequence) => ({ generation: 'actor', sequence });
  const running = activity('child', 'generating', 'old');
  running.data.cursor = cursor(6);
  emit([running]);
  const stale = { ...records.get('child'), cursor: cursor(5) };
  sessions.refreshAgents([{ ...stale, name: 'family' }]);
  assert.equal(notifications.unread.size, 0);
  assert.equal(sessions.byId.get('child').name, 'family');
  assert.equal(sessions.byId.get('child').status.phase, 'generating');
  sessions.adopt({ ...stale, name: 'opened' });
  assert.equal(sessions.byId.get('child').name, 'opened');
  assert.deepEqual(sessions.byId.get('child').cursor, cursor(6));
  assert.equal(sessions.byId.get('child').status.phase, 'generating');
  sessions.refreshAgents([{ ...stale, cursor: cursor(7) }]);
  assert.ok(notifications.unread.has('child'));
});

for (const source of ['retry', 'activity', 'family']) {
  test(`after a failed child read its first ${source} sets a baseline, not an unread`, async (t) => {
    const { sessions, api, emit, tick, activity, notifications, records } =
      await browser(t, true);
    const { ApiError } = await import(imports.get('api'));
    const read = api.read;
    api.read = async (id) => {
      if (id === 'child') throw new ApiError(503);
      return read(id);
    };
    emit([
      { type: 'ready', data: {} },
      { type: 'reset', data: {} },
    ]);
    await tick(0);
    assert.ok(sessions.loaded);
    assert.equal(
      sessions.byId.get('child').activity.latest_answer.message_id,
      'before',
    );
    api.read = read;
    if (source === 'retry') await sessions.refresh();
    else if (source === 'family')
      sessions.refreshAgents([records.get('child')]);
    else emit([activity('child', 'idle', 'old')]);
    assert.equal(
      sessions.byId.get('child').activity.latest_answer.message_id,
      'old',
    );
    assert.equal(notifications.unread.size, 0);
    emit([activity('child', 'idle', 'new')]);
    assert.ok(notifications.unread.has('child'));
  });
}

test('sidebar order moves on user and assistant messages, not on tool calls', async (t) => {
  const { sessions, api, emit } = await browser(t);
  const first = {
    ...session('first'),
    activity_at: '2026-12-30T10:05:00.000Z',
    cursor: { generation: 'g', sequence: 1 },
    activity: {
      observed_at: '2026-12-30T10:05:00.000Z',
      latest_input: { input_id: 'in-1', source: 'chat', bytes: 5 },
      latest_answer: { message_id: 'ans-1', bytes: 5 },
    },
  };
  const second = {
    ...session('second'),
    activity_at: '2026-12-30T10:00:00.000Z',
    cursor: { generation: 'g', sequence: 1 },
    activity: {
      observed_at: '2026-12-30T10:00:00.000Z',
      latest_input: { input_id: 'in-2', source: 'chat', bytes: 5 },
      latest_answer: { message_id: 'ans-2', bytes: 5 },
    },
  };
  api.list = async () => ({ items: [first, second], next: null });
  await sessions.refresh();
  assert.deepEqual(
    sessions.all.map((s) => s.id),
    ['first', 'second'],
  );

  // Tool call progress updates observed_at while busy without moving the row.
  emit([
    {
      type: 'activity',
      data: {
        session_id: 'second',
        cursor: { generation: 'g', sequence: 2 },
        status: { phase: 'running', blocking_reason: null },
        activity: {
          lines: [{ kind: 'tool', text: 'running' }],
          observed_at: '2026-12-30T10:06:00.000Z',
          latest_input: { input_id: 'in-2', source: 'chat', bytes: 5 },
          latest_answer: { message_id: 'ans-2', bytes: 5 },
        },
      },
    },
  ]);
  assert.equal(
    sessions.byId.get('second').activity_at,
    '2026-12-30T10:00:00.000Z',
  );
  assert.deepEqual(
    sessions.all.map((s) => s.id),
    ['first', 'second'],
  );

  // System or agent inputs do not reorder as user messages either.
  emit([
    {
      type: 'activity',
      data: {
        session_id: 'second',
        cursor: { generation: 'g', sequence: 3 },
        status: { phase: 'generating', blocking_reason: null },
        activity: {
          lines: [],
          observed_at: '2026-12-30T10:07:00.000Z',
          latest_input: { input_id: 'sys-1', source: 'system', bytes: 4 },
          latest_answer: { message_id: 'ans-2', bytes: 5 },
        },
      },
    },
  ]);
  assert.equal(
    sessions.byId.get('second').activity_at,
    '2026-12-30T10:00:00.000Z',
  );
  assert.deepEqual(
    sessions.all.map((s) => s.id),
    ['first', 'second'],
  );

  // A user chat message moves the session to the top.
  emit([
    {
      type: 'activity',
      data: {
        session_id: 'second',
        cursor: { generation: 'g', sequence: 4 },
        status: { phase: 'generating', blocking_reason: null },
        activity: {
          lines: [],
          observed_at: '2026-12-30T10:08:00.000Z',
          latest_input: { input_id: 'in-3', source: 'chat', bytes: 8 },
          latest_answer: { message_id: 'ans-2', bytes: 5 },
        },
      },
    },
  ]);
  assert.equal(
    sessions.byId.get('second').activity_at,
    '2026-12-30T10:08:00.000Z',
  );
  assert.deepEqual(
    sessions.all.map((s) => s.id),
    ['second', 'first'],
  );

  // A later tool call on the moved session keeps the message timestamp, even
  // when a stale refresh merges the newer live session back over it.
  emit([
    {
      type: 'activity',
      data: {
        session_id: 'second',
        cursor: { generation: 'g', sequence: 5 },
        status: { phase: 'running', blocking_reason: null },
        activity: {
          lines: [],
          observed_at: '2026-12-30T10:09:00.000Z',
          latest_input: { input_id: 'in-3', source: 'chat', bytes: 8 },
          latest_answer: { message_id: 'ans-2', bytes: 5 },
        },
      },
    },
  ]);
  await sessions.refresh();
  assert.equal(
    sessions.byId.get('second').activity_at,
    '2026-12-30T10:08:00.000Z',
  );

  // An assistant message on the other session moves it back to the top.
  emit([
    {
      type: 'activity',
      data: {
        session_id: 'first',
        cursor: { generation: 'g', sequence: 2 },
        status: { phase: 'idle', blocking_reason: null },
        activity: {
          lines: [{ kind: 'assistant', text: 'done' }],
          observed_at: '2026-12-30T10:10:00.000Z',
          latest_input: { input_id: 'in-1', source: 'chat', bytes: 5 },
          latest_answer: { message_id: 'ans-3', bytes: 4 },
        },
      },
    },
  ]);
  assert.equal(
    sessions.byId.get('first').activity_at,
    '2026-12-30T10:10:00.000Z',
  );
  assert.deepEqual(
    sessions.all.map((s) => s.id),
    ['first', 'second'],
  );
});
