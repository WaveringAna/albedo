import assert from 'node:assert/strict';
import test from 'node:test';
import { connectLocal } from '../../../src/lib/pairing/loopback.ts';

function attempt(t) {
  let socket;
  const original = globalThis.WebSocket;
  globalThis.WebSocket = class {
    constructor() {
      socket = this;
    }
    close = t.mock.fn();
  };
  t.after(() => (globalThis.WebSocket = original));
  const handshake = Promise.withResolvers();
  const packets = Promise.withResolvers();
  const link = {
    next: () => packets.promise,
    close: t.mock.fn(() => packets.resolve()),
    connect: () => handshake.promise,
  };
  const result = connectLocal(link, 'host', 'id', () => {});
  socket.onopen();
  return { socket, link, handshake, result };
}

test('a late loopback connection closes after relay fallback', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { socket, link, handshake, result } = attempt(t);
  t.mock.timers.tick(750);
  await assert.rejects(result);
  const close = t.mock.fn();
  handshake.resolve({ close });
  await handshake.promise;
  assert.equal(close.mock.callCount(), 1);
  assert.equal(socket.close.mock.callCount(), 1);
  assert.equal(link.close.mock.callCount(), 1);
});

test('the transport sees a grant refusal, not a socket failure', async (t) => {
  const { handshake, result } = attempt(t);
  const denied = Object.assign(new Error('revoked'), {
    name: 'IrohGrantDenied',
  });
  handshake.reject(denied);
  await assert.rejects(result, denied);
});
