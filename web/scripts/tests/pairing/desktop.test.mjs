import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { PassThrough } from 'node:stream';
import test from 'node:test';
import { setImmediate } from 'node:timers/promises';
import { installIroh } from '../../../../desktop/iroh.js';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/pairing/desktop.ts', import.meta.url),
    'utf8',
  ),
  { mode: 'transform' },
);
const { desktopConnect } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

// Drive both sides of the isolated port with the helper's actual pipe format.
function desktop(t) {
  const ipc = new EventEmitter();
  const sender = new EventEmitter();
  const child = Object.assign(new EventEmitter(), {
    stdin: new PassThrough(),
    stdout: new PassThrough(),
    pid: 1,
    exitCode: null,
    signalCode: null,
    kill: t.mock.fn(),
  });
  const commands = [];
  child.stdin.on('data', (bytes) => commands.push(JSON.parse(bytes)));
  const launch = t.mock.fn(() => child);
  const signer = 'a'.repeat(64);
  const host = '{"relay":"https://relay.test"}';
  installIroh(ipc, (event) => event.sender === sender, launch);
  globalThis.location = new URL('albedo://desktop/');
  globalThis.window = {
    albedoIroh(host, signer, receive) {
      const port = Object.assign(new EventEmitter(), {
        postMessage: (data) => queueMicrotask(() => receive(data)),
        start() {},
        close() {},
      });
      ipc.emit('iroh', { sender, ports: [port] }, { host, signer });
      return {
        send: (data) => port.emit('message', { data }),
        close: () => port.emit('close'),
      };
    },
  };
  t.after(() => {
    sender.emit('destroyed');
    child.emit('close');
    delete globalThis.window;
    delete globalThis.location;
  });
  const emit = (...events) =>
    child.stdout.write(events.map((e) => JSON.stringify(e) + '\n').join(''));
  const connect = () =>
    desktopConnect(host, signer, async (message) => {
      assert.deepEqual(message, Uint8Array.of(1, 2, 3));
      return new Uint8Array(64);
    });
  return { launch, connect, emit, sender, child, commands, host, signer, ipc };
}

test('a desktop connection multiplexes independently canceled requests and duplex sockets', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { child, commands, connect, emit, sender, host, signer } = desktop(t);
  const pending = connect();
  assert.deepEqual(commands.shift(), { type: 'connect', host, signer });
  child.stdout.write('{"type":"sign","da');
  child.stdout.write('ta":"AQID"}\n');
  await setImmediate();
  assert.deepEqual(commands.shift(), {
    type: 'proof',
    data: Buffer.alloc(64).toString('base64'),
  });
  emit({ type: 'connected' });
  const client = await pending;
  const req = client.request(
    'POST',
    '/test',
    '[]',
    new Uint8Array(65538).fill(255),
  );
  const response = req.response();
  const socket = client.socket('/events');
  const opened = socket.ready();
  const { id } = commands.shift();
  const socketId = commands.shift().id;
  assert.notEqual(id, socketId);
  emit(
    { type: 'upload', id },
    { type: 'response', id: socketId, status: 101, headers: [] },
  );
  await opened;
  const body = commands.shift();
  assert.equal(body.id, id);
  assert.deepEqual(Buffer.from(body.data, 'base64'), Buffer.alloc(65536, 255));
  assert.equal(commands.length, 0, 'no upload or read ahead');
  emit({ type: 'response', id, status: 413, headers: [] });
  assert.equal(JSON.parse(await response).status, 413);
  const canceled = req.read();
  req.cancel();
  await assert.rejects(canceled, { name: 'AbortError' });
  assert.deepEqual(commands.splice(0), [
    { type: 'read', id },
    { type: 'cancel', id },
  ]);
  const text = socket.read();
  const sent = socket.send(Uint8Array.of(0, 255));
  assert.deepEqual(commands.pop(), {
    type: 'send',
    id: socketId,
    data: 'AP8=',
    text: false,
  });
  emit(
    { type: 'chunk', id, data: 'AA==' },
    { type: 'chunk', id: socketId, text: true, data: 'aGk=' },
    { type: 'sent', id: socketId },
  );
  assert.equal(await text, 'hi');
  await sent;
  const read = socket.read();
  const write = socket.send('hi');
  sender.emit('did-navigate');
  await Promise.all([
    client.closed(),
    assert.rejects(read),
    assert.rejects(write),
  ]);
  assert.ok(child.stdin.destroyed);
  child.emit('close');
  t.mock.timers.tick(2000);
  assert.equal(child.kill.mock.callCount(), 0);
});

test('only a bundled workspace can launch the helper; a refused grant stops the connection', async (t) => {
  const { connect, emit, ipc, launch, host, signer } = desktop(t);
  for (const url of ['http://localhost/', 'albedo://desktop/artifact-frame/']) {
    globalThis.location = new URL(url);
    assert.equal(connect(), undefined);
  }
  ipc.emit(
    'iroh',
    { sender: {}, ports: [{ postMessage() {}, close() {} }] },
    { host, signer },
  );
  assert.equal(launch.mock.callCount(), 0);
  globalThis.location = new URL('albedo://desktop/');
  const refused = connect();
  emit({ type: 'error', name: 'IrohGrantDenied', message: 'denied' });
  await assert.rejects(refused, { name: 'IrohGrantDenied' });
});

test('an oversized helper line fails the pending handshake and closes its process', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { connect, child } = desktop(t);
  const pending = connect();
  child.stdout.write('a'.repeat(2 * 1024 * 1024));
  child.stdout.write('b');
  await assert.rejects(pending, { name: 'IrohTransportError' });
  t.mock.timers.tick(2000);
  assert.equal(child.kill.mock.callCount(), 1);
});

test('requests above the native stream budget wait and can be canceled without opening', async (t) => {
  const { connect, emit, commands, child } = desktop(t);
  const pending = connect();
  commands.shift();
  emit({ type: 'connected' });
  const client = await pending;
  const requests = Array.from({ length: 140 }, (_, i) =>
    client.request('GET', '/file/' + i, '[]', new Uint8Array()),
  );
  const responses = requests.map((request) => request.response());
  const outcomes = Promise.allSettled(responses);
  const admitted = commands.length;
  assert.ok(admitted > 1 && admitted <= 128);
  requests[admitted].cancel();
  emit({
    type: 'error',
    id: commands[0].id,
    name: 'IrohTransportError',
    message: 'reset',
  });
  await assert.rejects(responses[0], /reset/);
  assert.equal(commands.length, admitted + 1);
  assert.equal(commands.at(-1).path, '/file/' + (admitted + 1));
  const id = commands[1].id;
  emit({ type: 'response', id, status: 200, headers: [] });
  await responses[1];
  const body = requests[1].read();
  emit({ type: 'end', id });
  assert.equal(await body, undefined);
  child.exitCode = 1;
  child.emit('close');
  await client.closed();
  const replies = await outcomes;
  assert.equal(replies[admitted].reason.name, 'AbortError');
  assert.equal(replies.filter((r) => r.status === 'fulfilled').length, 1);
});
