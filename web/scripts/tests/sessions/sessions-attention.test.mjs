// daemon e2e tests cannot see which inactive-board chats the browser keeps observing
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';
import { flush } from 'svelte/internal/client';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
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

test('inactive-board children and older roots stay observed without mounted chat streams', async (t) => {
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
  };
  install('__sessionAttention', {
    boards,
    roots: () => [records.get('root')],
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
    export const listSessions = async () => ({ items: globalThis.__sessionAttention.roots(), next: null });
    export const getSession = (id) => globalThis.__sessionAttention.read(id);
    export const listGlobalExtensions = async () => [];
    export const configureSession = (...args) => globalThis.__sessionAttention.save(...args);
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
    moduleURL("export const prefs = { sessionFilter: '' };"),
  );
  const { sessionRecords } = await load('transcript/session-records.svelte.ts');
  await load('api/session-filter.ts');
  await load('transcript/moods.ts');
  await load('transcript/live.svelte.ts');
  await load('sessions/attention.ts');
  const { notifications } = await load('sessions/notifications.svelte.ts');
  await load('api/transport.ts');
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
  sessions.start();
  await settle();
  socket.readyState = WebSocket.OPEN;
  socket.onopen();
  assert.deepEqual(reads.sort(), ['child', 'older']);
  assert.equal(document.title, 'albedo', 'loading old answers is not unread');
  assert.deepEqual(
    sessions.list.map((s) => s.id),
    ['root'],
    'children stay out of the sidebar',
  );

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
  const [timerId, timer] = [...timers].find(([, timer]) => timer.delay === 150);
  timers.delete(timerId);
  timer.fn();
  await settle();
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
