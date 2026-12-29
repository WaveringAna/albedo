// Exercise exchange failures independently of the peer-close signal.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { setImmediate } from 'node:timers/promises';
import { createApiHome } from '../../../src/lib/api/transport.ts';
import { check, fc } from '../../property.mjs';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const strip = async (file) =>
  stripTypeScriptTypes(
    await readFile(
      new URL(`../../../src/lib/${file}`, import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  );
const { pairedDirectory } = await import(
  moduleURL(
    (await strip('pairing/pairing-key.ts')).replace(
      "'../workspace/cache'",
      JSON.stringify(
        import.meta.resolve('../../../src/lib/workspace/cache.ts'),
      ),
    ),
  )
);

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/pairing/iroh-transport.ts', import.meta.url),
    'utf8',
  ),
  { mode: 'transform' },
)
  .replace("import('#albedo-iroh-web')", 'Promise.resolve(binding)')
  .replace(/import [^;]* from '.\/pairing-key';/, '')
  .replace(
    /import [^;]* from '\.\.\/api\/transport';/,
    'const defaultHome = {};',
  )
  .replace(/import [^;]* from '\.\.\/api';/, '')
  .replace(/import [^;]* from '.\/startup';/, '');
const make = new Function(
  'binding',
  `const { readSigner, hostOn, reloadForProtocol, protocolMatched, confirmPairingMove } = binding;
  ${source.replaceAll('export ', '')}
  return IrohTransport;`,
);

function transportClass(connect, overrides = {}) {
  return make({
    default: async () => {},
    connect,
    readSigner: async () => ({ host: 'host', sign: () => {} }),
    hostOn: (host) => host,
    reloadForProtocol: () => false,
    protocolMatched() {},
    ...overrides,
  });
}

test('a paired exchange can fail or be canceled without closing the peer', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  globalThis.window = new EventTarget();
  globalThis.location = new URL('https://site.test');

  const peer = Promise.withResolvers();
  const startedRead = Promise.withResolvers();
  const body = Promise.withResolvers();
  let requests = 0;
  const close = t.mock.fn(() => peer.resolve());
  const connect = t.mock.fn(async () => ({
    closed: () => peer.promise,
    close,
    request() {
      if (++requests === 1) {
        return {
          response: async () => {
            throw new Error('stream reset');
          },
          cancel() {},
        };
      }
      return {
        response: async () => JSON.stringify({ status: 200, headers: [] }),
        read() {
          startedRead.resolve();
          return body.promise;
        },
        cancel() {
          body.reject(new DOMException('Request canceled', 'AbortError'));
        },
      };
    },
    socket() {
      return {
        ready: async () => {
          throw new Error('socket refused');
        },
        close() {},
      };
    },
  }));

  const IrohTransport = transportClass(connect);
  const states = [];
  const transport = new IrohTransport('credential', (state) =>
    states.push(state),
  );
  t.after(() => transport.close());
  const home = createApiHome(transport);
  const connected = t.mock.fn();
  t.after(home.onApiReconnect(connected));
  transport.retry();
  await setImmediate();

  await assert.rejects(home.apiFetch('/api/sessions'), /stream reset/);
  const response = await transport.fetch('/sessions', {});
  const reader = response.body.getReader();
  const read = reader.read();
  await startedRead.promise;
  await reader.cancel();
  assert.equal((await read).done, true);

  const socket = transport.socket('/events');
  const closed = Promise.withResolvers();
  socket.onclose = closed.resolve;
  await closed.promise;
  t.mock.timers.tick(500);
  assert.deepEqual(states, ['connected']);
  assert.equal(close.mock.callCount(), 0);
  assert.equal(connect.mock.callCount(), 1);

  peer.resolve();
  await setImmediate();
  assert.deepEqual(states, ['connected', 'offline']);
  t.mock.timers.tick(500);
  await setImmediate();
  assert.equal(connect.mock.callCount(), 2);
  assert.equal(connected.mock.callCount(), 2);
});

test('a saved directory cannot assign a partial route or redirect a machine key', async () => {
  const id = fc
    .uint8Array({ minLength: 32, maxLength: 32 })
    .map((bytes) => Buffer.from(bytes).toString('hex'));
  const ids = fc.uniqueArray(id, { minLength: 4, maxLength: 4 });
  const invalidRelay = fc.constantFrom(
    undefined,
    'http://example.org/',
    'https://user@example.org/',
    'https://example.org/path',
    'https://example.org/?x=1',
  );
  await check(
    fc.property(
      ids,
      invalidRelay,
      fc.boolean(),
      ([mesh, home, remote, endpoint], bad, online) => {
        const index = { mesh, self: { id: home, name: 'home' } };
        const peer = { id: remote, name: 'peer', online };
        const route = { ...peer, endpoint, relay: 'https://example.org/' };
        const read = (...peers) => pairedDirectory({ ...index, peers });
        assert.deepEqual(read(peer)?.peers, [peer]);
        assert.deepEqual(read(route)?.peers, [route]);
        assert.equal(read({ ...route, relay: bad }), undefined);
        assert.equal(read({ ...route, endpoint: undefined }), undefined);
        assert.equal(read({ ...route, id: home }), undefined);
        assert.equal(read(route, { ...route, endpoint: home }), undefined);
      },
    ),
  );
});

test('mesh peers retry independently without confirming moves or reloading the primary', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  globalThis.window = new EventTarget();
  globalThis.location = new URL('https://site.test');
  const failures = fc.array(
    fc.constantFrom('Error', 'IrohGrantDenied', 'IrohProtocolMismatch'),
    { maxLength: 5 },
  );
  await check(
    fc.asyncProperty(failures, async (errors) => {
      const sign = (proof) => `signed:${proof}`;
      let signAfterClose;
      const attempts = [];
      const primaryActions = [];
      const closed = Promise.withResolvers();
      const client = { closed: () => closed.promise, close: closed.resolve };
      const connect = async (host, id, callback) => {
        const error = errors[attempts.length];
        signAfterClose = callback;
        attempts.push({ host, id, proof: await callback('challenge') });
        if (error) throw Object.assign(new Error(error), { name: error });
        return client;
      };
      const IrohTransport = transportClass(connect, {
        readSigner: async () => ({
          host: 'primary',
          moving: { move: 'one' },
          sign,
        }),
        reloadForProtocol: () => primaryActions.push('reload'),
        protocolMatched: () => primaryActions.push('matched'),
        confirmPairingMove: async () => primaryActions.push('confirm'),
      });
      const primary = new IrohTransport('key', (state) =>
        primaryActions.push(state),
      );
      const endpoint = 'a'.repeat(64);
      const relay = 'https://peer.example/';
      const peer = primary.peer(endpoint, relay);
      let admitted = 0;
      createApiHome(peer).onApiReconnect(() => admitted++);
      await setImmediate();
      for (const _ of errors) {
        assert.equal(admitted, 0);
        t.mock.timers.tick(15_000);
        await setImmediate();
      }
      assert.equal(admitted, 1);
      const host = JSON.stringify({ v: 1, endpoint_id: endpoint, relay });
      const expected = { host, id: 'key', proof: 'signed:challenge' };
      assert.deepEqual(attempts, Array(errors.length + 1).fill(expected));
      assert.deepEqual(primaryActions, []);
      primary.close();
      await closed.promise;
      await assert.rejects(signAfterClose('challenge'));
      peer.retry();
      await setImmediate();
      assert.equal(attempts.length, errors.length + 1);
    }),
    40,
  );
});

// Firefox has no `Request.body`. A transport that checks it before reading
// sends every request without its body, and the daemon answers that the
// request is not valid JSON.
test('a request body is sent where Request has no body property', async (t) => {
  globalThis.window = new EventTarget();
  globalThis.location = new URL('https://site.test');
  const property = Object.getOwnPropertyDescriptor(Request.prototype, 'body');
  Object.defineProperty(Request.prototype, 'body', { get: () => undefined });
  t.after(() => Object.defineProperty(Request.prototype, 'body', property));

  const sent = [];
  const connect = async () => ({
    closed: () => new Promise(() => {}),
    close() {},
    request(method, path, headers, body) {
      sent.push({ method, path, body: new TextDecoder().decode(body) });
      return {
        response: async () => JSON.stringify({ status: 204, headers: [] }),
        read: async () => undefined,
        cancel() {},
      };
    },
  });
  const IrohTransport = transportClass(connect);
  const transport = new IrohTransport('credential', () => {});
  t.after(() => transport.close());
  transport.retry();
  await setImmediate();

  await transport.fetch('/sessions/one/inputs/two', {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ text: 'hello' }),
  });
  await transport.fetch('/sessions', {});
  assert.deepEqual(sent, [
    {
      method: 'PUT',
      path: '/sessions/one/inputs/two',
      body: '{"text":"hello"}',
    },
    { method: 'GET', path: '/sessions', body: '' },
  ]);
});

// Settling a staged relay move, through the real API client. The
// confirmation goes over the connection through the new relay, never the
// page's own. A refusal decides the outcome by its code; with no answer, or
// one that does not say, the listing over that connection names the relay in
// effect.
test('a staged move settles over its own connection', async () => {
  globalThis.window = new EventTarget();
  globalThis.location = new URL('https://site.test');
  const transportURL = moduleURL(`
    export const apiFetch = () => { throw new Error('sent over the page'); };
    export * from ${JSON.stringify(import.meta.resolve('../../../src/lib/api/transport.ts'))};
    export const defaultHome = {};
  `);
  const settled = [];
  globalThis.settled = settled;
  const keyURL = moduleURL(`
    export const readSigner = async () => ({});
    export const hostOn = (host) => host;
    export const settleSignerRelay = async (id, move, moved) =>
      globalThis.settled.push(moved);
  `);
  const startupURL = moduleURL(`
    export const reloadForProtocol = () => false;
    export const protocolMatched = () => {};
  `);
  const clientURL = moduleURL(
    (await strip('api/client.ts'))
      .replace(
        "'openapi-fetch'",
        JSON.stringify(import.meta.resolve('openapi-fetch')),
      )
      .replace("'./transport'", `'${transportURL}'`),
  );
  const pairingApiURL = moduleURL(
    (await strip('api/pairing.ts')).replace("'./client'", `'${clientURL}'`),
  );
  const apiURL = moduleURL(
    `export * from ${JSON.stringify(clientURL)};\nexport * from ${JSON.stringify(pairingApiURL)};`,
  );
  const { settleMove } = await import(
    moduleURL(
      (await strip('pairing/iroh-transport.ts'))
        .replace("'../api'", `'${apiURL}'`)
        .replace("'./pairing-key'", `'${keyURL}'`)
        .replace("'../api/transport'", `'${transportURL}'`)
        .replace("'./startup'", `'${startupURL}'`),
    )
  );
  const move = { relay: 'https://new.example/', move: 'm/1' };
  const codes = [
    'iroh_move_not_found',
    'iroh_browser_forbidden',
    'iroh_move_unproven',
    'iroh_unavailable',
  ];
  // An answer: undefined when none comes, else its status and code. The
  // confirmation may also answer a success other than 200.
  const answer = (...statuses) =>
    fc.option(
      fc.record({
        status: fc.constantFrom(200, 403, 404, 409, 500, 503, ...statuses),
        code: fc.option(fc.constantFrom(...codes), { nil: undefined }),
      }),
      { nil: undefined },
    );
  const reply = (status, body, stalls) => {
    let sent = false;
    const stalled = Promise.withResolvers();
    stalled.promise.catch(() => {});
    return {
      response: async () =>
        JSON.stringify({
          status,
          headers: [['content-type', 'application/json']],
        }),
      read: async () => {
        if (stalls) return stalled.promise;
        if (sent) return undefined;
        sent = true;
        return new TextEncoder().encode(JSON.stringify(body));
      },
      cancel() {
        stalled.reject(new DOMException('Request canceled', 'AbortError'));
      },
    };
  };
  const decisive = [
    'iroh_move_not_found',
    'iroh_browser_forbidden',
    'iroh_move_unproven',
  ];
  await check(
    fc.asyncProperty(
      answer(202, 204),
      fc.boolean(),
      answer(),
      fc.boolean(),
      async (confirmed, stalls, listed, inEffect) => {
        settled.length = 0;
        const requests = [];
        const client = {
          request(method, path) {
            requests.push(`${method} ${path}`);
            const confirming = requests.length === 1;
            const given = confirming ? confirmed : listed;
            if (!given)
              return {
                response: async () => {
                  throw new Error('stream reset');
                },
                cancel() {},
              };
            // A successful confirmation's body is unused, so it may never
            // finish.
            return reply(
              given.status,
              given.status < 300
                ? { relay: inEffect ? move.relay : 'https://old.example/' }
                : { code: given.code },
              confirming && stalls && given.status < 300,
            );
          },
        };
        const outcome = await settleMove('signer', client, move);

        // Only the confirmation's status and code decide; the listing is
        // read exactly when they do not.
        const status = confirmed?.status;
        const code = status >= 400 ? confirmed.code : undefined;
        let expected;
        if (status === 200) expected = 'moved';
        else if (
          code === 'iroh_move_not_found' ||
          code === 'iroh_browser_forbidden'
        )
          expected = 'unchanged';
        else if (code === 'iroh_move_unproven') expected = 'pending';
        else
          expected = listed?.status === 200 && inEffect ? 'moved' : 'unknown';
        assert.equal(outcome, expected);
        assert.deepEqual(
          requests,
          status === 200 || decisive.includes(code)
            ? ['POST /server/iroh/moves/m%2F1']
            : ['POST /server/iroh/moves/m%2F1', 'GET /server/iroh/browsers'],
        );
        assert.deepEqual(
          settled,
          expected === 'moved'
            ? [true]
            : expected === 'unchanged'
              ? [false]
              : [],
        );
      },
    ),
    200,
  );
});

// A computer of another build refuses the page's protocol. The page reloads
// to load the matching build, and while it goes it must not also retry. When
// the reload is declined, it retries like after any failed connect.
test('a refused protocol reloads the page or retries', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  globalThis.window = new EventTarget();
  globalThis.location = new URL('https://site.test');
  const mismatch = Object.assign(new Error('other version'), {
    name: 'IrohProtocolMismatch',
  });
  const connect = t.mock.fn(async () => {
    throw mismatch;
  });
  for (const reloads of [true, false]) {
    connect.mock.resetCalls();
    const reload = t.mock.fn(() => reloads);
    const IrohTransport = transportClass(connect, {
      reloadForProtocol: reload,
    });
    const states = [];
    const transport = new IrohTransport('credential', (state) =>
      states.push(state),
    );
    transport.retry();
    await setImmediate();
    t.mock.timers.tick(500);
    await setImmediate();
    transport.close();
    // A declined reload is asked again on each failed attempt.
    const attempts = reloads ? 1 : 2;
    assert.equal(connect.mock.callCount(), attempts, `reloads: ${reloads}`);
    assert.equal(reload.mock.callCount(), attempts);
    // After a declined reload the page explains the versions, and holds that
    // through each retry instead of flashing a reconnect.
    assert.deepEqual(states, reloads ? [] : ['other-version']);
  }
});

test('the other-version state lasts until a connection or another failure', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  globalThis.window = new EventTarget();
  globalThis.location = new URL('https://site.test');
  const failure = (name) => Object.assign(new Error(name), { name });
  const peer = { closed: () => new Promise(() => {}), close() {} };
  // Each case is what successive attempts meet, and the states the page sees.
  const cases = [
    [
      ['IrohProtocolMismatch', 'ok'],
      ['other-version', 'connected'],
    ],
    [
      ['IrohProtocolMismatch', 'Error', 'ok'],
      ['other-version', 'offline', 'connecting', 'connected'],
    ],
    [
      ['Error', 'IrohProtocolMismatch', 'ok'],
      ['offline', 'connecting', 'other-version', 'connected'],
    ],
    [
      ['IrohProtocolMismatch', 'IrohGrantDenied'],
      ['other-version', 'revoked'],
    ],
  ];
  for (const [attempts, expected] of cases) {
    const queue = [...attempts];
    const connect = async () => {
      const next = queue.shift();
      if (next === 'ok') return peer;
      throw failure(next);
    };
    const IrohTransport = transportClass(connect);
    const states = [];
    const transport = new IrohTransport('credential', (state) =>
      states.push(state),
    );
    transport.retry();
    for (let step = 0; step < attempts.length; step++) {
      await setImmediate();
      t.mock.timers.tick(15_000);
    }
    await setImmediate();
    transport.close();
    assert.deepEqual(states, expected, attempts.join(' then '));
  }
});
