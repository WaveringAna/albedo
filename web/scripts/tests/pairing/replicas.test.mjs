// The live list and the saved history can have different homes even when
// both machines have a session with the same bare id.
import assert from 'node:assert/strict';
import test from 'node:test';
import { setImmediate } from 'node:timers/promises';
import { pages } from '../board/pages-fixture.mjs';

const local = 'a'.repeat(64);
const peer = 'b'.repeat(64);
const session = 'same';
const route = '/server/mesh/replicas';
const saved = (owner) => ({
  owner,
  session,
  read_only: true,
  name: 'draft',
  high_water: 2,
  synced_at: 100,
});

async function fixture() {
  const { Mesh } = await pages[0].load('/src/lib/pairing/mesh.svelte.ts');
  const api = await pages[0].load('/src/lib/pairing/replicas.ts');
  const transport = await pages[0].load('/src/lib/api/transport.ts');
  const mesh = new Mesh();
  mesh.localId = local;
  mesh.primary = 'online';
  mesh.peers.set(peer, { name: 'other', access: 'offline' });
  document.removeEventListener = () => {};
  return { mesh, api, transport };
}

test('only an unreachable owner can use a saved copy, never a refused or deleted session', async (t) => {
  const { mesh } = await fixture();
  const { getSession } = await pages[0].load('/src/lib/api/sessions.ts');
  const key = `${peer}~${session}`;
  let status = 404;
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    assert.equal(init.method, 'GET');
    if (url === '/api' + route)
      return Response.json({ replicas: [saved(peer), saved(local)] });
    assert.ok(url.startsWith(`/api/mesh/homes/${peer}/sessions/same?`));
    if (status === 200) return Response.json({ id: session, root_id: session });
    return Response.json({}, { status });
  });
  mesh.observeAccess();
  const stop = mesh.watchCopies();
  t.after(stop);
  await setImmediate();
  assert.deepEqual([...mesh.copies.keys()], [key]);
  for (status of [401, 403, 404]) {
    await assert.rejects(getSession(key));
    assert.equal(mesh.copies.size, 0);
    status = 200;
    await getSession(key);
    assert.equal(mesh.copies.get(key).owner, peer);
  }
  stop();
  assert.equal(mesh.copies.size, 0);
});

test('an older index cannot restore a copy after a refusal', async (t) => {
  const { mesh } = await fixture();
  const { ApiError } = await pages[0].load('/src/lib/api/client.ts');
  const waiting = Promise.withResolvers();
  const started = Promise.withResolvers();
  t.mock.method(globalThis, 'fetch', () => {
    started.resolve();
    return waiting.promise;
  });
  const stop = mesh.watchCopies();
  await started.promise;
  stop();
  mesh.primaryFailed(new ApiError(403, 'denied', ''));
  mesh.primaryFailed(new Error('network'));
  waiting.resolve(Response.json({ replicas: [saved(peer)] }));
  await setImmediate();
  assert.equal(mesh.primary, 'refused');
  assert.equal(mesh.copies.size, 0);
});

test('a connected peer serves primary history and chunked entries without becoming the write target', async (t) => {
  const { mesh, api, transport } = await fixture();
  mesh.primary = 'offline';
  mesh.peers.get(peer).access = 'online';
  const digest = 'c'.repeat(64);
  const row = {
    id: 'large',
    kind: 'assistant',
    content: [{ kind: 'text', text: 'é'.repeat(20000) }],
  };
  const bytes = Buffer.from(JSON.stringify([{}, row]));
  const summary = saved(local);
  const writes = [];
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    if (init.method !== 'GET') {
      writes.push([url, init.method, JSON.parse(init.body)]);
      throw new Error('lost reply');
    }
    const base = `/api/mesh/homes/${peer}${route}`;
    if (url === base) return Response.json({ replicas: [summary] });
    const { pathname, searchParams } = new URL(url, 'http://fixture');
    assert.equal(pathname, base + `/${local}/${session}`);
    const offset = Number(searchParams.get('offset'));
    if (!searchParams.has('blob')) {
      assert.equal(offset, 1);
      return Response.json({
        ...summary,
        items: [{ id: 'large', page_blob: digest, index: 1 }],
        next: null,
      });
    }
    assert.equal(searchParams.get('blob'), digest);
    const chunk = bytes.subarray(offset, offset + 32768);
    return Response.json({
      ...summary,
      data: chunk.toString('base64'),
      next: offset ? null : 32768,
    });
  });
  t.after(mesh.watchCopies());
  await setImmediate();
  const copy = mesh.copies.get(session);
  const signal = new AbortController().signal;
  const page = await api.readPage(copy, 1, false, signal);
  assert.deepEqual(await api.readItem(copy, page.items[0], signal), row);
  summary.owner = peer;
  await assert.rejects(
    api.readPage(copy, 1, false, signal),
    /Unexpected saved session/,
  );
  await assert.rejects(
    api.replicate(transport.defaultHome, `${peer}~same`, []),
  );
  await assert.rejects(
    api.replicate(transport.defaultHome, session, [peer]),
    /lost reply/,
  );
  const previous = transport.defaultHome;
  transport.installApiTransport({ signerId: 'next' });
  await assert.rejects(
    api.readPage(copy, 0, false, signal),
    /holding machine changed/,
  );
  await assert.rejects(api.replicate(previous, session, []), /home changed/);
  assert.deepEqual(writes, [
    ['/api/server/mesh/replication/same', 'PUT', { peers: [peer] }],
  ]);
});
