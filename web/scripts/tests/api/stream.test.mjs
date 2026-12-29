// Exercise the browser transport with explicitly delivered frames. Daemon E2E
// tests cannot hold a stop acknowledgement across a visibility change.
import assert from 'node:assert/strict';
import { getEventListeners } from 'node:events';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/api/stream.ts', import.meta.url),
    'utf8',
  ),
);
const apiUrl = import.meta.resolve('../../../src/lib/api/transport.ts');

async function browser(t, name) {
  const tab = Object.assign(new EventTarget(), { hidden: false });
  const sockets = [];
  class Socket {
    static OPEN = 1;
    readyState = 0;
    sent = [];

    constructor(url) {
      this.url = url;
      sockets.push(this);
    }

    open() {
      this.readyState = Socket.OPEN;
      this.onopen();
    }

    send(raw) {
      this.sent.push(JSON.parse(raw));
    }

    receive(value) {
      this.onmessage({ data: JSON.stringify(value) });
    }

    close() {
      this.readyState = 3;
      this.onclose();
    }
  }

  globalThis.document = tab;
  globalThis.location = new URL('http://localhost');
  t.mock.property(globalThis, 'WebSocket', Socket);
  const url = `${apiUrl}#${name}`;
  const code = source.replace("'./transport'", JSON.stringify(url));
  const stream = `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
  return { tab, sockets, api: await import(url), ...(await import(stream)) };
}

test('paired peers keep independent streams and fail closed across a pairing change', async (t) => {
  const { api } = await browser(t, 'paired-mesh');
  const machine = 'a'.repeat(64),
    endpoint = 'b'.repeat(64);
  const calls = [],
    children = [];
  const primary = {
    fetch: async (path) => {
      calls.push(['local', path]);
      return new Response();
    },
    socket: () => {
      throw new Error('unexpected primary socket');
    },
    peer(id, relay) {
      const link = {
        lifecycle: new EventTarget(),
        fetch: async (path) => {
          calls.push([relay, path]);
          return new Response();
        },
        socket: (path) => new WebSocket(relay + path),
        close: t.mock.fn(),
      };
      assert.equal(id, endpoint);
      children.push(link);
      return link;
    },
  };
  api.installApiTransport(primary);
  const home = api.apiHome(machine);
  await assert.rejects(home.apiFetch('/api/models'), /unavailable/);
  const reconnected = t.mock.fn();
  home.onApiReconnect(reconnected);
  api.pairHome(machine, endpoint, 'https://one/');
  api.pairHome(machine, endpoint, 'https://one/');
  assert.equal(children.length, 1);
  const key = api.sessionKey(machine, 'same-id');
  await api.apiFetch('/api/sessions/' + key);
  await api.apiFetch('/api/sessions/same-id');
  assert.equal(home.openApiSocket('/events').url, 'https://one//events');
  api.pairHome(machine, endpoint, 'https://two/');
  assert.equal(children[0].close.mock.callCount(), 1);
  for (const child of children)
    child.lifecycle.dispatchEvent(new Event('connected'));
  assert.equal(reconnected.mock.callCount(), 1);
  await api.apiFetch(
    '/api' + api.gatewayPath(machine, '/sessions/same-id/media'),
  );
  api.installApiTransport({ ...primary });
  assert.equal(children[1].close.mock.callCount(), 1);
  await assert.rejects(home.apiFetch('/api/models'), /unavailable/);
  assert.deepEqual(calls, [
    ['https://one/', '/sessions/same-id'],
    ['local', '/sessions/same-id'],
    ['https://two/', '/sessions/same-id/media'],
  ]);
});

test('a home keeps its socket, listeners and resume cursor when the page changes homes', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
  const { api, tab, sockets, follow, eventStream } = await browser(t, 'homes');
  const local = api.defaultHome;
  const localEvents = [];
  const remoteEvents = [];
  const reconnects = [];
  const stopLocal = follow(
    'chat',
    (batch) => localEvents.push(batch.cursor),
    () => {},
  );
  t.after(stopLocal);
  const [first] = sockets;
  first.open();
  const send = (socket, cursor) =>
    socket.receive({
      key: socket.sent[0].key,
      batch: { events: [], generation: 'actor', cursor },
    });
  send(first, 4);

  const lifecycle = new EventTarget();
  api.installApiTransport({
    lifecycle,
    fetch: async (path) => new Response(path),
    socket: (path) => new WebSocket('paired:' + path),
  });
  const stopRemote = follow(
    'chat',
    (batch) => remoteEvents.push(batch.cursor),
    () => {},
  );
  t.after(stopRemote);
  const remote = sockets[1];
  assert.equal(remote.url, 'paired:/events');
  remote.open();
  send(remote, 9);
  const stopList = eventStream(local).followSessions(
    () => {},
    () => {},
  );
  t.after(stopList);
  assert.equal(first.sent[1].type, 'sessions');
  stopList();

  t.mock.method(globalThis, 'fetch', async (url) => new Response(url));
  assert.equal(
    await (await local.apiFetch('/api/server')).text(),
    '/api/server',
  );
  assert.equal(await (await api.apiFetch('/api/server')).text(), '/server');
  t.after(local.onApiReconnect(() => reconnects.push('local')));
  t.after(api.onApiReconnect(() => reconnects.push('remote')));
  lifecycle.dispatchEvent(new Event('connected'));
  assert.deepEqual(reconnects, ['remote']);

  first.close();
  t.mock.timers.tick(500);
  const resumed = sockets[2];
  assert.equal(resumed.url, 'ws://localhost/api/events');
  resumed.open();
  assert.equal(resumed.sent[0].after_seq, 4);
  assert.equal(resumed.sent.length, 1);
  resumed.close();
  stopLocal();
  t.mock.timers.tick(5000);
  assert.equal(sockets.length, 3);
  assert.equal(remote.sent.length, 1);
  send(remote, 10);
  assert.deepEqual(localEvents, [4]);
  assert.deepEqual(remoteEvents, [9, 10]);
  stopRemote();
  assert.equal(getEventListeners(tab, 'visibilitychange').length, 0);
});

test('the same session id on two machines has separate follows and recovery', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
  const { api, sockets, follow } = await browser(t, 'mesh');
  const id = 'a'.repeat(64);
  const got = [];
  const stop = (key) =>
    follow(
      key,
      () => got.push(key),
      () => {},
    );
  const remote = api.sessionKey(id, 'shared');
  t.after(stop('shared'));
  t.after(
    follow(
      remote,
      () => got.push(remote),
      () => {},
      {
        generation: 'a'.repeat(22),
        cursor: 7,
        position: 4,
      },
    ),
  );
  const [local, peer] = sockets;
  local.open();
  peer.open();
  assert.equal(peer.url, `ws://localhost/api/mesh/homes/${id}/events`);
  assert.equal(peer.sent[0].session_id, 'shared');
  assert.ok(!('after_seq' in peer.sent[0]));
  peer.receive({
    key: peer.sent[0].key,
    batch: { generation: 'g', cursor: 3, events: [] },
  });
  assert.deepEqual(got, [remote]);
  peer.close();
  t.mock.timers.tick(500);
  const retry = sockets[2];
  retry.open();
  assert.equal(retry.url, peer.url);
  assert.equal(retry.sent[0].after_seq, 3);
  assert.equal(local.sent.length, 1);
  assert.throws(() => api.gatewayPath(id, '/../other'));
  assert.throws(() => stop('name~shared'));
});

test('a restored follow waits for its paired machine instead of using the primary socket', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
  const { api, sockets, follow } = await browser(t, 'waiting');
  const machine = 'a'.repeat(64);
  api.installApiTransport({
    socket: (path) => new WebSocket('primary:' + path),
    peer: () => ({ socket: (path) => new WebSocket('peer:' + path) }),
  });
  const stop = follow(
    api.sessionKey(machine, 'chat'),
    () => {},
    () => {},
  );
  t.after(stop);
  t.mock.timers.tick(500);
  assert.equal(sockets.length, 0);
  api.pairHome(machine, 'b'.repeat(64), 'https://relay.example');
  t.mock.timers.tick(1000);
  assert.equal(sockets.length, 1);
  sockets[0].open();
  assert.equal(sockets[0].url, 'peer:/events');
  assert.equal(sockets[0].sent[0].session_id, 'chat');
});

test('a resumed follow ignores buffered frames from its stopped attachment', async (t) => {
  const { tab, sockets, follow, followSessions } = await browser(t, 'resume');

  const received = [];
  const states = [];
  const stopList = followSessions(
    () => {},
    () => {},
    true,
  );
  const stopChat = follow(
    'chat',
    (batch) => received.push(batch.cursor),
    (connected) => states.push(connected),
  );
  t.after(() => {
    stopChat();
    stopList();
  });
  const [socket] = sockets;
  socket.open();
  const original = socket.sent[1].key;
  const batch = (key, cursor) =>
    socket.receive({ key, batch: { events: [], generation: 'actor', cursor } });
  batch(original, 4);

  tab.hidden = true;
  tab.dispatchEvent(new Event('visibilitychange'));
  assert.deepEqual(socket.sent.at(-1), { key: original, type: 'stop' });
  tab.hidden = false;
  tab.dispatchEvent(new Event('visibilitychange'));
  const resumed = socket.sent.at(-1);
  assert.equal(resumed.after_generation, 'actor');
  assert.equal(resumed.after_seq, 4);

  batch(original, 5);
  socket.receive({ key: original, end: true });
  batch(resumed.key, 6);
  assert.deepEqual(received, [4, 6]);
  assert.deepEqual(states, [true, false, true]);
});

test('a terminal failure batch leaves the last delivered resume cursor intact', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { sockets, follow } = await browser(t, 'failure');
  const received = [];
  const stop = follow(
    'chat',
    (batch) => received.push(batch.cursor),
    () => {},
  );
  t.after(stop);
  const [socket] = sockets;
  socket.open();
  const { key } = socket.sent[0];
  socket.receive({
    key,
    batch: { events: [], generation: 'actor', cursor: 4 },
  });
  socket.receive({
    key,
    batch: {
      events: [{ type: 'failure', data: { code: 'unavailable' } }],
      generation: 'actor',
      cursor: 9,
    },
  });
  socket.receive({ key, end: true });
  t.mock.timers.tick(500);
  assert.deepEqual(received, [4]);
  assert.equal(socket.sent.at(-1).after_seq, 4);
});

test('a reset supplies a snapshot before its replay, including new event types', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { sockets, follow, followSessions } = await browser(t, 'reset');
  const received = [];
  const listed = [];
  const stopChat = follow(
    'chat',
    (batch) => received.push(batch),
    () => {},
  );
  const stopList = followSessions(
    (events) => listed.push(events),
    () => {},
  );
  t.after(() => {
    stopChat();
    stopList();
  });
  const [socket] = sockets;
  socket.open();
  const [{ key: chat }, { key: list }] = socket.sent;
  const snapshot = {
    status: { phase: 'generating' },
    usage: { observed_at: null, cache_fade: [] },
    history: { high_water: 6 },
    active_output: [],
    current_progress: [],
    shell_commands: [],
  };
  const text = {
    type: 'text',
    sequence: 8,
    data: { run_id: 'run', message_id: 'reply', text: 'hello' },
  };
  socket.receive({
    key: chat,
    batch: {
      generation: 'actor',
      cursor: 9,
      snapshot,
      events: [
        { type: 'reset', data: { reason: 'initial' } },
        text,
        { type: 'future_event', sequence: 9, data: null },
      ],
    },
  });
  const invalidate = {
    type: 'invalidate',
    data: { urls: ['/settings'], session_ids: [], scope_dirty: true },
  };
  socket.receive({
    key: list,
    batch: { events: [invalidate, { type: 'future_event', data: [] }] },
  });
  assert.deepEqual(received, [
    { kind: 'reset', generation: 'actor', cursor: 9, snapshot, events: [text] },
  ]);
  assert.deepEqual(listed, [[invalidate]]);

  socket.receive({ key: chat, end: true });
  t.mock.timers.tick(500);
  assert.equal(socket.sent.at(-1).after_seq, 9);
});

test('a malformed known event rejects its whole batch before advancing the cursor', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { sockets, follow } = await browser(t, 'malformed');
  const received = [];
  const stop = follow(
    'chat',
    (batch) => received.push(batch.cursor),
    () => {},
  );
  t.after(stop);
  const [socket] = sockets;
  socket.open();
  const { key } = socket.sent[0];
  socket.receive({
    key,
    batch: { events: [], generation: 'actor', cursor: 4 },
  });
  socket.receive({
    key,
    batch: {
      generation: 'actor',
      cursor: 6,
      events: [
        {
          type: 'text',
          sequence: 5,
          data: { run_id: 'run', message_id: 'reply', text: 'hello' },
        },
        { type: 'committed', sequence: 6, data: { high_water: 'bad' } },
      ],
    },
  });
  assert.deepEqual(received, [4]);
  t.mock.timers.tick(500);
  sockets[1].open();
  assert.equal(sockets[1].sent[0].after_seq, 4);
});

test('a reset accepts nullable event data', async (t) => {
  const { sockets, follow } = await browser(t, 'nullable');
  const progress = {
    type: 'tool_progress',
    sequence: 1,
    data: { progress: null },
  };
  const batch = {
    generation: 'actor',
    cursor: 1,
    snapshot: { status: { phase: 'idle' } },
    events: [{ type: 'reset', data: { reason: 'initial' } }, progress],
  };
  const received = [];
  const stop = follow(
    'chat',
    (value) => received.push(value),
    () => {},
  );
  t.after(stop);
  const socket = sockets[0];
  socket.open();
  socket.receive({ key: socket.sent[0].key, batch });
  assert.deepEqual(received, [
    {
      kind: 'reset',
      generation: 'actor',
      cursor: 1,
      snapshot: batch.snapshot,
      events: [progress],
    },
  ]);
});

test('a restored idle watch installs its baseline before asking for replay', async (t) => {
  const { follow, sockets, idleWatch } = await browser(t, 'cached');
  const snapshot = { status: { phase: 'idle' }, history: { high_water: 42 } };
  const batch = {
    kind: 'reset',
    generation: 'abcdefghijklmnopqrstuv',
    cursor: 7,
    events: [],
    snapshot,
  };
  assert.equal(
    idleWatch({ ...batch, events: [{ type: 'status' }] }),
    undefined,
  );
  for (const extra of [
    { active_output: [{}] },
    { side_question: {} },
    { shell_commands: [{}] },
    { status: { phase: 'generating' } },
  ])
    assert.equal(
      idleWatch({ ...batch, snapshot: { ...snapshot, ...extra } }),
      undefined,
    );
  const seen = [];
  const stop = follow(
    'chat',
    (b) => seen.push(b),
    () => {},
    idleWatch(batch),
  );
  t.after(stop);
  assert.equal(seen[0].snapshot.history.high_water, 42);
  const [socket] = sockets;
  socket.open();
  const sent = socket.sent.at(-1);
  assert.equal(sent.after_generation, batch.generation);
  assert.equal(sent.after_seq, 7);
  socket.receive({
    key: sent.key,
    batch: {
      generation: 'new',
      cursor: 0,
      events: [{ type: 'reset', data: {} }],
      snapshot: { history: { high_water: 2 } },
    },
  });
  assert.equal(seen.at(-1).snapshot.history.high_water, 2);
  const stopBad = follow(
    'other',
    () => assert.fail('installed bad snapshot'),
    () => {},
    { ...idleWatch(batch), cursor: -1 },
  );
  t.after(stopBad);
  assert.ok(!('after_seq' in socket.sent.at(-1)));
});

test('only a settled turn on a clean session can advance a cached follow', async (t) => {
  const { completedWatch } = await browser(t, 'renew');
  const previous = {
    generation: 'abcdefghijklmnopqrstuv',
    cursor: 8,
    position: 3,
  };
  const idle = { type: 'status', data: { phase: 'idle' } };
  const done = { type: 'turn_completed', data: { run_id: 'turn' } };
  const replay = {
    kind: 'replay',
    generation: previous.generation,
    cursor: 14,
    events: [idle, done],
  };
  const usage = { model: 'fixture', cache_fade: [] };
  assert.deepEqual(completedWatch(previous, replay, 5, usage), {
    ...previous,
    cursor: 14,
    position: 5,
    usage,
  });
  for (const events of [
    [idle],
    [done],
    [{ type: 'status', data: { phase: 'generating' } }, done],
    [idle, done, { type: 'text' }],
  ]) {
    assert.equal(
      completedWatch(previous, { ...replay, events }, 5, usage),
      previous,
    );
  }
  assert.equal(completedWatch(previous, replay, 3, usage), previous);
  assert.equal(completedWatch(undefined, replay, 5, usage), undefined);
  assert.equal(
    completedWatch(previous, { ...replay, generation: 'different' }, 5, usage),
    undefined,
  );
  for (const type of ['side_question', 'shell_command']) {
    assert.equal(
      completedWatch(
        previous,
        { ...replay, events: [{ type }, idle, done] },
        5,
        usage,
      ),
      undefined,
    );
  }
});
