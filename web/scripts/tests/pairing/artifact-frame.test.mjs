// An artifact's page is untrusted. In a paired browser the app answers its
// requests, so `frameRequest` decides what the page can reach on the daemon:
// its own files, and its own saved state and errors. A request it lets
// through outside the artifact's folder would hand the page the daemon.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/artifact-frame.ts', import.meta.url),
    'utf8',
  ),
).replace(
  "'./api/transport'",
  JSON.stringify(import.meta.resolve('../../../src/lib/api/transport.ts')),
);
const { frameHost, frameRequest, frameRoot, serveFrame } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

const root = frameRoot({ id: 'art1', key: 'k3y' });

test('a page reads its files and saves only its own state and errors', () => {
  for (const [method, path, allowed] of [
    ['GET', root + '2/index.html', true],
    ['HEAD', root + '2/img/a%20dot.png', true],
    ['GET', root + '2/.albedo/version?after=2', true],
    ['POST', root + '2/.albedo/state', true],
    ['POST', root + '2/.albedo/errors', true],
    ['POST', root + '2/.albedo/message', false],
    ['POST', root + '2/index.html', false],
    ['PUT', root + '2/.albedo/state', false],
    ['DELETE', root + '2/index.html', false],
    ['GET', '/frame/art1.other/2/index.html', false],
    ['GET', '/sessions', false],
    ['GET', root + '../../sessions', false],
    ['GET', root + '.\t./sessions', false],
    ['GET', root + '2/%2e%2e/%2E%2E/sessions', false],
    ['GET', root + '2/..%2fsessions', false],
    ['GET', root + '2\\..\\sessions', false],
    ['GET', root + '2//index.html', false],
    ['GET', undefined, false],
  ]) {
    const target = frameRequest(root, method, path);
    assert.equal(target !== null, allowed, `${method} ${path}`);
    if (target) assert.equal(target, '/api/extensions/artifacts' + path);
  }
  assert.equal(
    frameRequest(root, 'GET', root + '2/docs/'),
    '/api/extensions/artifacts' + root + '2/docs/index.html',
  );
  assert.equal(
    frameRequest(root, 'GET', root + '2/report (1), final;[v2].png?a=(b)'),
    '/api/extensions/artifacts' +
      root +
      '2/report %281%29%2C final%3B%5Bv2%5D.png?a=(b)',
  );
});

test('no accepted request leaves the artifact folder', async () => {
  const piece = fc.oneof(
    fc.constantFrom(
      '..',
      '.',
      '',
      '%2e%2e',
      '%2E.',
      '.albedo',
      'state',
      'a',
      '%2f',
      '\\',
    ),
    fc.string({ maxLength: 6 }),
  );
  await check(
    fc.property(
      fc.constantFrom('GET', 'HEAD', 'POST', 'PUT', 'DELETE', 'PATCH'),
      fc.constantFrom(root, '/frame/', '/', ''),
      fc.array(piece, { maxLength: 6 }),
      (method, prefix, pieces) => {
        const target = frameRequest(root, method, prefix + pieces.join('/'));
        if (target === null) return;
        // Resolve the address as a server would and see where it lands.
        const resolved = new URL(target, 'http://daemon.invalid').pathname;
        const plain = resolved
          .replace(/%2e/gi, '.')
          .replace(/%2f/gi, '/')
          .replace(/%5c/gi, '\\');
        assert.equal(plain, resolved, target);
        assert.ok(
          resolved.startsWith('/api/extensions/artifacts' + root),
          target,
        );
        if (method === 'POST')
          assert.match(resolved, /\/\.albedo\/(state|errors)$/);
        else assert.ok(method === 'GET' || method === 'HEAD', target);
      },
    ),
    2000,
  );
});

// A paired browser cannot put `#`, `?`, or `%` in a path to its daemon
// (native/iroh/src/companion/routes.rs), so such a file is read by name. The fixture
// fixes what the browser sends; the helper's tests read it too
// (native/iroh/src/frame_selectors.rs). The daemon's `.albedo/file` route is
// tested in extensions/artifacts/test/albedo_ext_artifacts_test.gleam.
const selectors = JSON.parse(
  await readFile(
    new URL(
      '../../../../test/fixtures/artifact-file-selectors.json',
      import.meta.url,
    ),
    'utf8',
  ),
);

test('a page names each of its files as the fixture says', () => {
  for (const { reference, target } of selectors.reads) {
    // As the artifact document resolves a page's reference.
    const url = new URL(reference, `https://artifact.invalid${root}1/`);
    for (const method of selectors.methods)
      assert.equal(
        frameRequest(root, method, url.pathname + url.search),
        target,
        `${method} ${reference}`,
      );
  }
});

test('a file selector names exactly the file the page named', async () => {
  const segment = fc.string({
    unit: fc.constantFrom(...'ab#?% ./\\é(,)&=+'),
    minLength: 1,
    maxLength: 6,
  });
  await check(
    fc.property(
      fc.array(segment, { minLength: 1, maxLength: 3 }),
      fc.constantFrom('', '?name=other', '?a=1&name=x'),
      (segments, query) => {
        const path =
          root + '1/' + segments.map(encodeURIComponent).join('/') + query;
        const target = frameRequest(root, 'GET', path);
        const plain = segments.every((one) => !/[#?%]/.test(one));
        const escapes = segments.some((one) => one === '.' || one === '..');
        if (escapes || segments.some((one) => /[/\\]/.test(one))) {
          assert.equal(target, null, path);
          return;
        }
        const url = new URL(target, 'http://daemon.invalid');
        const prefix = `/api/extensions/artifacts${root}1/`;
        if (plain) {
          // An ordinary path, with the page's own query kept.
          assert.deepEqual(
            url.pathname
              .slice(prefix.length)
              .split('/')
              .map(decodeURIComponent),
            segments,
          );
          assert.equal(url.search, query);
          return;
        }
        assert.equal(url.pathname, `${prefix}.albedo/file`);
        assert.deepEqual(url.searchParams.getAll('name'), [segments.join('/')]);
        assert.deepEqual([...url.searchParams.keys()], ['name']);
      },
    ),
    2000,
  );
});

// serveFrame against a model. The page's requests arrive on a port, and a
// fetch stands in for the daemon, handing over each reply a chunk at a time
// when the test says. Small limits make every bound reachable.
const LIMITS = { active: 3, queued: 3, queuedBytes: 10, buffered: 8 };
const CHUNK = 3;

function harness() {
  const port = {
    posted: [],
    closed: false,
    onmessage: null,
    postMessage(message) {
      if (this.closed) throw new Error('posted on a closed port');
      this.posted.push(message);
    },
    close() {
      this.closed = true;
    },
  };
  /** Each fetch, in the order it started. */
  const calls = [];
  const fetch = async (target, init) => {
    const size = Number(/size=(\d+)/.exec(target)?.[1] ?? 0);
    const id = Number(/n=(\d+)/.exec(target)?.[1]);
    const call = { id, target, init, size, sent: 0, gates: [], done: false };
    init.signal.addEventListener('abort', () => (call.gates.length = 0));
    calls.push(call);
    const body = new ReadableStream(
      {
        pull(controller) {
          return new Promise((open, fail) => {
            if (call.sent >= call.size) {
              controller.close();
              return open();
            }
            init.signal.addEventListener('abort', () =>
              fail(init.signal.reason),
            );
            call.gates.push(() => {
              const length = Math.min(CHUNK, call.size - call.sent);
              call.sent += length;
              controller.enqueue(new Uint8Array(length).fill(7));
              open();
            });
          });
        },
      },
      { highWaterMark: 0 },
    );
    return new Response(body, { headers: { 'content-type': 'image/png' } });
  };
  const stop = serveFrame(port, root, { limits: LIMITS, fetch });
  return { port, calls, stop };
}

const settle = async () => {
  for (let turn = 0; turn < 8; turn++)
    await new Promise((resolve) => setImmediate(resolve));
};

test('serveFrame bounds what a preview runs, waits for, and holds', async () => {
  const operation = fc.oneof(
    fc.record({
      kind: fc.constant('ask'),
      size: fc.integer({ min: 0, max: 30 }),
      post: fc.integer({ min: 0, max: 6 }),
    }),
    fc.record({ kind: fc.constant('chunk'), pick: fc.nat(5) }),
    fc.record({ kind: fc.constant('cancel'), pick: fc.nat(10) }),
  );
  await check(
    fc.asyncProperty(
      fc.array(operation, { minLength: 10, maxLength: 60 }),
      fc.boolean(),
      async (operations, dispose) => {
        const { port, calls, stop } = harness();
        /** Requests the model expects to be served, in the order they came. */
        const accepted = [];
        let next = 0;
        const replied = () => new Set(port.posted.map((one) => one.id));
        const started = (one) => calls.some((call) => call.id === one.id);
        for (const operation of operations) {
          if (operation.kind === 'ask') {
            const id = ++next;
            const post = operation.post > 0;
            const path = post
              ? `${root}1/.albedo/state?n=${id}`
              : `${root}1/file.png?size=${operation.size}&n=${id}`;
            const waiting = accepted.filter(
              (one) => !one.cancelled && !started(one),
            );
            const waitingBytes = waiting.reduce(
              (sum, one) => sum + one.post,
              0,
            );
            const full =
              waiting.length >= LIMITS.queued ||
              waitingBytes + (post ? operation.post : 0) > LIMITS.queuedBytes;
            const before = port.posted.length;
            port.onmessage({
              data: {
                id,
                method: post ? 'POST' : 'GET',
                path,
                body: post ? new ArrayBuffer(operation.post) : undefined,
              },
            });
            if (full) {
              // Refused at once, with nothing started.
              assert.deepEqual(
                port.posted.slice(before).map((one) => [one.id, one.status]),
                [[id, 503]],
              );
            } else {
              accepted.push({
                id,
                size: post ? 0 : operation.size,
                post: post ? operation.post : 0,
                cancelled: false,
              });
            }
          } else if (operation.kind === 'cancel') {
            // The page gives up on a request it is still waiting for.
            const done = replied();
            const open = accepted.filter(
              (one) => !one.cancelled && !done.has(one.id),
            );
            const one = open[operation.pick % Math.max(open.length, 1)];
            if (!one) continue;
            one.cancelled = true;
            port.onmessage({ data: { cancel: one.id } });
          } else {
            const open = calls.filter((call) => call.gates.length);
            open[operation.pick % Math.max(open.length, 1)]?.gates.shift()();
          }
          await settle();
          const done = replied();
          for (const one of accepted.filter((one) => one.cancelled)) {
            assert.ok(!done.has(one.id), 'a cancelled request is answered');
            const call = calls.find((call) => call.id === one.id);
            if (call) assert.ok(call.init.signal.aborted, 'it runs on');
          }
          // A page's save reaches the daemon labelled as text, which is all
          // it reads there.
          for (const call of calls.filter((one) => one.init.method === 'POST'))
            assert.match(
              new Headers(call.init.headers).get('content-type') ?? '',
              /^text\/plain;charset=utf-8$/i,
            );
          const running = calls.filter(
            (call) =>
              !done.has(call.id) &&
              !accepted.find((one) => one.id === call.id).cancelled,
          );
          assert.ok(running.length <= LIMITS.active, 'runs at most `active`');
          const held = running.reduce((sum, call) => sum + call.sent, 0);
          const largest = Math.max(0, ...running.map((call) => call.size));
          assert.ok(
            held <= LIMITS.buffered + largest + LIMITS.active * CHUNK,
            `holds ${held} bytes`,
          );
        }
        if (dispose) {
          const before = port.posted.length;
          const done = replied();
          const unfinished = calls.filter((call) => !done.has(call.id));
          stop();
          await settle();
          assert.ok(port.closed);
          assert.equal(port.posted.length, before, 'nothing answers after');
          for (const call of unfinished)
            assert.ok(call.init.signal.aborted, 'a running read is aborted');
          return;
        }
        // Delivering every chunk serves every request still wanted once,
        // whole, so a cancelled one left its place.
        for (let turn = 0; turn < 200; turn++) {
          const open = calls.find((call) => call.gates.length);
          if (!open) break;
          open.gates.shift()();
          await settle();
        }
        assert.deepEqual(
          port.posted
            .filter((one) => one.status !== 503)
            .map((one) => [one.id, one.status, one.body.byteLength])
            .sort((a, b) => a[0] - b[0]),
          accepted
            .filter((one) => !one.cancelled)
            .map((one) => [one.id, 200, one.size]),
        );
        // With everything served, a new request runs at once.
        port.onmessage({
          data: { id: 999, method: 'GET', path: `${root}1/file.png?size=0` },
        });
        await settle();
        assert.equal(port.posted.at(-1).id, 999);
        assert.equal(port.posted.at(-1).status, 200);
      },
    ),
    200,
  );
});

test('replies past the byte budget wait while the oldest reads on', async () => {
  const { port, calls } = harness();
  for (const id of [1, 2, 3])
    port.onmessage({
      data: { id, method: 'GET', path: `${root}1/file.png?size=30` },
    });
  await settle();
  // Each reads until the replies hold the budget between them.
  for (let turn = 0; turn < 3; turn++) {
    for (const call of calls) call.gates.shift()?.();
    await settle();
  }
  const held = calls.reduce((sum, call) => sum + call.sent, 0);
  assert.ok(held >= LIMITS.buffered && held < 30, `${held}`);
  // Only the oldest still asks for more.
  assert.deepEqual(
    calls.map((call) => call.gates.length > 0),
    [true, false, false],
  );
  while (calls.some((call) => call.gates.length)) {
    for (const call of calls) call.gates.shift()?.();
    await settle();
  }
  assert.deepEqual(
    port.posted.map((one) => [one.id, one.body.byteLength]),
    [
      [1, 30],
      [2, 30],
      [3, 30],
    ],
  );
});

test('one artifact copied to two homes serves and saves only on its own home', async (t) => {
  const machine = 'a'.repeat(64);
  const calls = [];
  t.mock.method(globalThis, 'fetch', async (path, init) => {
    calls.push([init.method, path]);
    return new Response('ok');
  });
  const entry = root + '2/index.html';
  const next = root + '2/next.html';
  for (const home of ['', machine]) {
    const opened = [];
    const host = frameHost(home, root, entry, 'right', {
      onopen: (path) => opened.push(path),
    });
    t.after(() => host.stop());
    const port = { postMessage() {}, close() {} };
    host.receive({
      data: { type: 'albedo-artifact-ready', token: 'right' },
      ports: [port],
    });
    for (const path of [next, '/frame/other.key/1/', '/sessions'])
      host.receive({ data: { type: 'albedo-artifact-open', path } });
    assert.deepEqual(opened, [next]);
    port.onmessage({ data: { id: 1, method: 'GET', path: entry } });
    port.onmessage({
      data: { id: 2, method: 'POST', path: root + '2/.albedo/state' },
    });
  }
  const local = '/api/extensions/artifacts';
  const peer = `/api/mesh/homes/${machine}/extensions/artifacts`;
  assert.deepEqual(calls, [
    ['GET', local + entry],
    ['POST', local + root + '2/.albedo/state'],
    ['GET', peer + entry],
    ['POST', peer + root + '2/.albedo/state'],
  ]);
});

test('a frame removed before the shell answers cancels its entry read', (t) => {
  let signal;
  t.mock.method(globalThis, 'fetch', async (_, init) => {
    signal = init.signal;
    return new Response('ok');
  });
  const host = frameHost('', root, root + '1/index.html', 'token');
  assert.equal(signal.aborted, false);
  host.stop();
  assert.equal(signal.aborted, true);
});

test('frameHost serves the document it loaded once, until another arrives', async () => {
  const message = fc.record({
    type: fc.constantFrom('albedo-artifact-ready', 'albedo-artifact-open'),
    token: fc.constantFrom('right', 'wrong', undefined),
    port: fc.boolean(),
  });
  await check(
    fc.property(
      fc.array(message, { maxLength: 12 }),
      fc.boolean(),
      (messages, stop) => {
        /** Each service started, and whether it has been stopped. */
        const served = [];
        const opened = [];
        const host = frameHost('', root, root + '1/index.html', 'right', {
          serve: () => {
            const one = { stopped: false };
            served.push(one);
            return () => (one.stopped = true);
          },
          onopen: (path) => opened.push(path),
        });
        // The model: one use of the token, and every ready ends the service.
        let used = false;
        let opens = 0;
        for (const one of messages) {
          const port = one.port ? { postMessage() {} } : null;
          host.receive({
            data: {
              type: one.type,
              token: one.token,
              path: root + '1/two.html',
            },
            ports: port ? [port] : [],
          });
          if (one.type === 'albedo-artifact-open') opens++;
          else {
            for (const before of served.slice(0, -1))
              assert.ok(before.stopped, 'an earlier service runs on');
            const fresh = !used && one.token === 'right' && one.port;
            if (fresh) used = true;
            assert.equal(served.length, used ? 1 : 0);
            if (served.length)
              assert.equal(served[0].stopped, !fresh, 'a ready keeps the old');
          }
        }
        assert.equal(opened.length, opens);
        if (stop) {
          host.stop();
          assert.ok(served.every((one) => one.stopped));
        }
      },
    ),
  );
});
