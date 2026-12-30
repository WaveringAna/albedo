// A terminal's connection retry reaches the same shell; only an explicit
// restart replaces it, and only once.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';
import { check, fc } from '../../property.mjs';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const imports = new Map();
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

globalThis.WebSocket = { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3 };
const { installApiTransport, pairHome, sessionKey } =
  await load('api/transport.ts');
await load('api/client.ts');
const { PtyClient, deleteTerminal } = await load('runtime/terminals.svelte.ts');
// Every socket the client opens, with the frames it sent.
let sockets = [];
const machine = 'a'.repeat(64);
const calls = [];
const transport = (home) => ({
  async fetch(path, init) {
    calls.push([home, init.method, path]);
    return Response.json({ sessions: home === 'peer' ? ['s'] : [] });
  },
  socket(path) {
    const socket = {
      home,
      path,
      sent: [],
      readyState: WebSocket.CONNECTING,
      send(data) {
        this.sent.push(data);
      },
      close() {
        this.readyState = WebSocket.CLOSED;
      },
    };
    sockets.push(socket);
    return socket;
  },
});
installApiTransport({ ...transport('primary'), peer: () => transport('peer') });
pairHome(machine, 'b'.repeat(64), 'https://relay.example');
const current = () => sockets.at(-1);
const restarts = (socket) =>
  socket.sent.filter(
    (data) => typeof data === 'string' && JSON.parse(data).type === 'restart',
  ).length;
const replaces = (socket) =>
  new URL(socket.path, 'http://daemon').searchParams.get('restart') === 'true';

function open(socket, extra = {}) {
  socket.readyState = WebSocket.OPEN;
  socket.onopen?.();
  socket.onmessage?.({
    data: JSON.stringify({
      type: 'ready',
      id: 't',
      cwd: '/',
      shell: 'sh',
      cols: 80,
      rows: 24,
      state: 'running',
      history: 0,
      ...extra,
    }),
  });
}
function drop(socket) {
  socket.readyState = WebSocket.CLOSED;
  socket.onerror?.();
  socket.onclose?.();
}

test('the peer owns terminal input, size, reconnect and close even with identical ids', async (t) => {
  sockets = [];
  calls.length = 0;
  const key = sessionKey(machine, 't');
  const sessionId = sessionKey(machine, 's');
  const local = new PtyClient('t', { sessionId: 's' });
  const peer = new PtyClient(key, { cwd: '/private', sessionId });
  t.after(() => {
    local.dispose();
    peer.dispose();
  });
  local.connect();
  peer.connect();
  const [first, second] = sockets;
  assert.equal(second.home, 'peer');
  assert.equal(second.path, '/terminals/t?session_id=s');
  open(first);
  open(second);
  assert.equal(local.ready.id, 't');
  assert.equal(peer.ready.id, key);
  peer.sendInput('x');
  peer.resize(90, 30);
  assert.deepEqual(second.sent[0], new TextEncoder().encode('x'));
  assert.deepEqual(JSON.parse(second.sent[1]), {
    type: 'resize',
    cols: 90,
    rows: 30,
  });
  drop(second);
  peer.reconnect();
  assert.equal(current().home, 'peer');
  assert.equal(current().path, '/terminals/t?session_id=s&cols=90&rows=30');
  assert.deepEqual(first.sent, []);
  await deleteTerminal(key);
  assert.deepEqual(calls, [['peer', 'DELETE', '/terminals/t']]);

  const mixed = new PtyClient('t', { sessionId });
  mixed.connect();
  assert.ok(mixed.error);
  assert.equal(sockets.length, 3);
});

test('browser presence, tab probes and live input use the session machine', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
  globalThis.document = { hidden: false };
  t.after(() => delete globalThis.document);
  await load('api/sessions.ts');
  await load('api/extensions.ts');
  imports.set('api', imports.get('api/extensions'));
  await load('runtime/browser-view.ts');
  const { BrowserClient, browserPresence, probeTabs } = await load(
    'runtime/browsers.svelte.ts',
  );
  const session = sessionKey(machine, 's');
  t.after(browserPresence('').watch());
  t.after(browserPresence(machine).watch());
  await new Promise((done) => setImmediate(done));
  assert.equal(browserPresence('').has('s'), false);
  assert.equal(browserPresence(machine).has('s'), true);
  const tabs = probeTabs(session, 'b');
  const probe = current();
  open(probe);
  await tabs;
  const client = new BrowserClient(session, 'b');
  t.after(() => client.dispose());
  client.connect();
  open(current());
  client.send({ type: 'reload' });
  for (const socket of [probe, current()]) {
    assert.equal(socket.home, 'peer');
    assert.equal(socket.path, '/extensions/browser/view/s/b');
  }
  assert.deepEqual(current().sent.map(JSON.parse), [{ type: 'reload' }]);
});

test('only parsed live bytes return credit to the current attachment', (t) => {
  const client = new PtyClient('t');
  t.after(() => client.dispose());
  let done;
  client.onOutput((_, replay, parsed) => {
    if (replay) assert.equal(parsed, undefined);
    done = parsed;
  });
  function output(size) {
    current().onmessage({ data: new ArrayBuffer(size) });
    return done;
  }
  client.connect();
  const socket = current();
  open(socket, { flow: 1, history: 65536 });
  output(65536);
  assert.equal(output(16383), undefined);
  const first = output(2);
  assert.deepEqual(socket.sent.map(JSON.parse), [
    { type: 'parsed', flow: 1, bytes: 0 },
  ]);
  first();
  assert.deepEqual(JSON.parse(socket.sent.at(-1)), {
    type: 'parsed',
    flow: 1,
    bytes: 16385,
  });

  const old = output(16384);
  client.restart();
  open(socket, { flow: 2 });
  old();
  assert.deepEqual(JSON.parse(socket.sent.at(-1)), {
    type: 'parsed',
    flow: 2,
    bytes: 0,
  });
  const queued = output(16384);
  drop(socket);
  client.reconnect();
  open(current()); // Older daemon, no flow control.
  queued();
  assert.equal(output(65536), undefined);
  assert.deepEqual(current().sent, []);
  assert.equal(socket.sent.length, 4);
});

test('a retry after a failed connection attaches to the same shell', () => {
  sockets = [];
  const client = new PtyClient('t');
  client.connect();
  open(current());
  drop(current());
  assert.ok(client.error);
  client.reconnect();
  assert.equal(sockets.length, 2);
  assert.equal(replaces(current()), false);
  open(current());
  assert.equal(
    sockets.map(restarts).reduce((a, b) => a + b),
    0,
  );
  assert.equal(client.error, null);
  client.dispose();
});

// Any mix of drops, retries, and restarts asks the daemon for exactly one new
// shell per restart, and never otherwise. A restart asks over the open socket,
// or else in the address of the socket it opens next. That socket may never
// open, and then the daemon never sees the request: this counts what the
// client asks for, not shells the daemon replaced.
test('each restart asks for one new shell, whatever the connection does', () => {
  // `timer` is the automatic reconnect a drop schedules two seconds later.
  const step = fc.constantFrom('open', 'drop', 'timer', 'reconnect', 'restart');
  check(
    fc.property(fc.array(step, { maxLength: 30 }), (steps) => {
      sockets = [];
      const client = new PtyClient('t');
      client.connect();
      let asked = 0;
      for (const name of steps) {
        const socket = current();
        if (name === 'open' && socket.readyState === WebSocket.CONNECTING)
          open(socket);
        else if (name === 'drop' && socket.readyState !== WebSocket.CLOSED)
          drop(socket);
        else if (name === 'timer') client.connect();
        else if (name === 'reconnect') client.reconnect();
        else if (name === 'restart') {
          asked++;
          client.restart();
        }
      }
      const replaced =
        sockets.filter(replaces).length +
        sockets.map(restarts).reduce((a, b) => a + b, 0);
      client.dispose();
      assert.equal(replaced, asked);
    }),
    300,
  );
});
