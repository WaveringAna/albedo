// Two browser profiles can open the same bare session id on different machines.
// Exercise the real Svelte board save and merge paths against an optimistic replica.
import assert from 'node:assert/strict';
import test from 'node:test';
import { mockTimers, pages } from './pages-fixture.mjs';

const first = 'a'.repeat(64);
const second = 'b'.repeat(64);
const mesh = 'c'.repeat(64);
const terminalId = '12345678-1234-1234-1234-123456789abc';

async function browser(page, self) {
  const records = new Map();
  const enter = () => {
    globalThis.localStorage = {
      setItem(key, value) {
        records.set(key, value);
      },
      getItem(key) {
        return records.get(key) ?? null;
      },
      removeItem(key) {
        records.delete(key);
      },
    };
  };
  enter();
  const { boards } = await page.load('/src/lib/board/boards.svelte.ts');
  const { BoardSync } = await page.load('/src/lib/board/mesh.ts');
  const sync = new BoardSync(boards);
  const edit = (fn) => {
    enter();
    page.do(() => fn(boards.board));
    page.flush();
    boards.board.shared.save();
  };
  return { self, enter, edit, boards, sync };
}

function replica(t) {
  let origin;
  let identity = mesh;
  let writes = 0;
  let conflict;
  const saved = new Map();
  t.mock.method(globalThis, 'fetch', async (path, init) => {
    const id = path.split('/').pop();
    if (!identity) return new Response('', { status: 404 });
    if (path === '/api/server/mesh/boards')
      return Response.json({
        self: origin.self,
        mesh: identity,
        boards: [...saved.values()].map(({ value, ...head }) => head),
      });
    if (init.method === 'PUT') {
      const { value, base, self, mesh } = JSON.parse(init.body);
      assert.equal(self, origin.self);
      assert.equal(mesh, identity);
      if (conflict) {
        conflict(saved.get(id));
        conflict = undefined;
      }
      if ((saved.get(id)?.revision ?? null) !== base)
        return new Response('', { status: 409 });
      saved.set(id, { id, revision: String(++writes), deleted: !value, value });
    }
    return Response.json(saved.get(id));
  });
  return {
    saved,
    writes: () => writes,
    changeMesh(value) {
      identity = value;
    },
    conflict(fn) {
      conflict = fn;
    },
    async poll(client) {
      origin = client;
      client.enter();
      await client.sync.round();
    },
  };
}

test('local viewers keep their camera and drafts; concurrent edits merge without feedback', async (t) => {
  document.documentElement = {
    dataset: {},
    style: { setProperty() {}, removeProperty() {} },
  };
  const one = await browser(pages[0], first);
  const two = await browser(pages[1], second);
  mockTimers(t);
  const server = replica(t);
  one.edit((board) => {
    board.openSession('s');
    board.openPty({ terminalId, sessionId: 's', cwd: '/private' });
    board.openArtifact('doc', 's', 1, 'session:s');
    board.addNote(
      { x: 10, y: 50 },
      { kind: 'window', window: 'session:s' },
      'draft',
    );
    board.root = { ...board.root, viewport: { x: 100, y: 200, zoom: 0.3 } };
  });
  const id = one.boards.active;
  server.changeMesh(null);
  await server.poll(one);
  assert.equal(server.writes(), 0);
  server.changeMesh(mesh);
  await server.poll(one);
  const record = server.saved.get(id);
  assert.ok(record);
  assert.doesNotMatch(JSON.stringify(record), /draft|private/);
  assert.equal(record.value.layout.root.viewport.zoom, 1);
  await server.poll(two);
  assert.deepEqual(
    two.boards.tabs.map((tab) => tab.id),
    [id],
  );
  const windows = two.boards.board.windows;
  assert.equal(windows[`session:${first}~s`].data.sessionId, `${first}~s`);
  assert.equal(
    windows[`artifact:${first}~doc`].data.parent,
    `session:${first}~s`,
  );
  assert.equal(windows[`pty:${first}~${terminalId}`].data.shared, true);
  await server.poll(two);
  assert.equal(server.writes(), 1);
  one.edit((board) => board.popOut('session:s'));
  await server.poll(one);
  assert.equal(server.writes(), 1);
  one.edit((board) => board.bringBack('session:s'));
  two.edit((board) => board.openSession('s'));
  one.edit((board) => board.openSession('other'));
  await server.poll(two);
  await server.poll(one);
  await server.poll(one);
  await server.poll(two);
  assert.ok(one.boards.board.windows[`session:${second}~s`]);
  assert.equal(one.boards.board.root.viewport.zoom, 0.3);
  assert.ok(one.boards.board.list.some((node) => node.data.text === 'draft'));
  assert.equal(
    one.boards.board.windows[`pty:${terminalId}`].data.cwd,
    '/private',
  );
  assert.ok(two.boards.board.windows[`session:${first}~other`]);
  for (const client of [one, two, one, two]) await server.poll(client);
  assert.equal(server.writes(), 3);
  two.edit((board) => board.remove(`session:${first}~other`));
  server.conflict((record) => {
    record.value.name = 'remote';
    record.revision = 'later';
  });
  await server.poll(two);
  await server.poll(two);
  await server.poll(two);
  await server.poll(one);
  assert.equal(one.boards.nameOf(id), 'remote');
  assert.ok(!one.boards.board.windows['session:other']);
  two.enter();
  two.boards.create();
  two.boards.close(id);
  await server.poll(two);
  assert.equal(server.saved.get(id).deleted, false);
  two.boards.delete(id);
  server.changeMesh('d'.repeat(64));
  await server.poll(two);
  assert.equal(server.saved.get(id).deleted, false);
  server.changeMesh(mesh);
  await server.poll(two);
  assert.equal(server.saved.get(id).deleted, true);
  await server.poll(one);
  assert.ok(one.boards.board.list.some((node) => node.data.text === 'draft'));
});

test('nested window and note links use home keys without changing quoted text', async () => {
  const page = pages[0];
  const { publish, restore } = await page.load('/src/lib/board/wire.ts');
  const { leaf, canvas, tabs } = await page.load('/src/lib/tiles/tree.ts');
  const review = 'review:s';
  const chip = 'chip:session:s:jobs';
  const note = 'note:n';
  const children = [leaf(review), leaf(chip)];
  const root = tabs(children, children[1].id);
  const windows = {
    [review]: {
      id: review,
      type: 'review',
      data: { sessionId: 's', turnId: 't', from: 1 },
    },
    [chip]: {
      id: chip,
      type: 'chip',
      data: { sessionId: 's', parent: 'session:s', chip: 'jobs' },
    },
    [note]: {
      id: note,
      type: 'note',
      data: {
        sent: true,
        text: 'session:s',
        target: { kind: 'window', window: review },
      },
    },
  };
  const layout = {
    root,
    windows,
    floats: [{ tile: leaf(note), x: 0, y: 0, width: 260, z: 1 }],
    away: {},
    left: { canvas: canvas(), tiled: root },
    changed: { 'command:s:job': 2 },
  };
  const wire = publish(layout, first);
  assert.equal(wire.root.active, children[0].id);
  const local = restore(wire, first, root);
  assert.equal(local.root.active, children[1].id);
  assert.deepEqual(JSON.parse(JSON.stringify(local.windows)), windows);
  const peer = restore(wire, second);
  assert.equal(
    peer.left.tiled.children[1].window,
    `chip:session:${first}~s:jobs`,
  );
  assert.equal(peer.windows[note].data.target.window, `review:${first}~s`);
  assert.equal(peer.windows[note].data.text, 'session:s');
  assert.equal(peer.changed[`command:${first}~s:job`], 2);
  assert.throws(() => restore(layout, second));
  wire.windows[`review:${first}~s`].data.sessionId = `${second}~s`;
  assert.throws(() => restore(wire, second));
});
