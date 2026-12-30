// Session paths route themselves. Folder pagination and transfer requests have
// no session path, so the browser must keep sending them to the same machine.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';

const imports = new Map([
  ['openapi-fetch', import.meta.resolve('openapi-fetch')],
  ['./transport', import.meta.resolve('../../../src/lib/api/transport.ts')],
  [
    './session-filter',
    import.meta.resolve('../../../src/lib/api/session-filter.ts'),
  ],
]);
const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
async function load(name) {
  const file = new URL(`../../../src/lib/${name}.ts`, import.meta.url);
  let source = stripTypeScriptTypes(await readFile(file, 'utf8'), {
    mode: 'transform',
  });
  if (name.endsWith('.svelte'))
    source = compileModule(source, {
      filename: `${name}.js`,
      generate: 'client',
    }).js.code;
  return moduleURL(
    source.replace(
      /from (['"])(.*?)\1/g,
      (_, _quote, path) =>
        `from ${JSON.stringify(imports.get(path) ?? import.meta.resolve(path))}`,
    ),
  );
}
for (const name of ['client', 'sessions', 'workspaces'])
  imports.set(`./${name}`, await load(`api/${name}`));
const api = await import(imports.get('./workspaces'));
imports.set('../api/transport', imports.get('./transport'));
imports.set(
  '../api',
  moduleURL(
    `export * from '${imports.get('./workspaces')}';
    export { uuidv7 } from '${imports.get('./client')}';`,
  ),
);
imports.set(
  '../ui/format',
  import.meta.resolve('../../../src/lib/ui/format.ts'),
);
imports.set('./folderQuery', await load('chat/folderQuery'));
imports.set('../../api', imports.get('../api'));
imports.set('../../api/transport', imports.get('./transport'));
imports.set('../folderQuery', imports.get('./folderQuery'));
imports.set('./cd.svelte', await load('chat/move/cd.svelte'));
const { CdQuestion } = await import(imports.get('./cd.svelte'));
const { SessionMove, slugOf } = await import(
  await load('chat/move/move.svelte')
);

const machine = 'a'.repeat(64);
const home = `/api/mesh/homes/${machine}`;
const key = `${machine}~session`;

test('a peer review reads every tree page, diff and file from the same checkout', async (t) => {
  const requests = [];
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    const { pathname, searchParams } = new URL(url, 'http://gateway');
    requests.push(pathname);
    if (pathname.endsWith('/workspaces')) {
      assert.equal(searchParams.get('location'), '/repo');
      const more = searchParams.has('next');
      return Response.json({
        items: [more ? 'two' : 'one'],
        next: more ? null : 'cursor',
      });
    }
    if (init.headers['if-none-match'] === '"peer"')
      return new Response(null, { status: 304 });
    return Response.json({}, { headers: { etag: '"peer"' } });
  });
  const tree = await api.browseFiles('/repo', machine);
  assert.deepEqual(tree.items, ['one', 'two']);
  const { etag } = await api.readChanges(key, 'uncommitted');
  assert.equal(await api.readChanges(key, 'uncommitted', etag), null);
  await api.readFile(key, '/repo/two');
  await api.readFile('session', '/repo/two');
  assert.deepEqual(requests, [
    `${home}/workspaces`,
    `${home}/workspaces`,
    `${home}/sessions/session/changes`,
    `${home}/sessions/session/changes`,
    `${home}/sessions/session/files`,
    '/api/sessions/session/files',
  ]);
});

test('a peer workspace edit keeps the peer validator and refuses a stale move', async (t) => {
  const requests = [];
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    requests.push([init.method, url]);
    if (init.method === 'GET')
      return Response.json({
        id: 'session',
        root_id: 'session',
        family_revision: 'family',
        configuration_etag: '"observed"',
      });
    assert.equal(init.headers['if-match'], '"observed"');
    assert.deepEqual(JSON.parse(init.body), {
      workspace: '/repo',
      family_revision: 'family',
    });
    return Response.json({ code: 'precondition_failed' }, { status: 412 });
  });
  await assert.rejects(api.moveWorkspace(key, '/repo'), { status: 412 });
  assert.deepEqual(requests, [
    ['GET', `${home}/sessions/session?tail=0`],
    ['PATCH', `${home}/sessions/session/configuration`],
  ]);
});

test('a transfer stays on the source peer, including a failed finish', async (t) => {
  const requests = [];
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    const { pathname, searchParams } = new URL(url, 'http://gateway');
    requests.push([init.method, pathname]);
    if (pathname.endsWith('/preflight'))
      assert.equal(searchParams.get('session_id'), 'session');
    if (pathname.endsWith('/finish'))
      return Response.json({ code: 'mesh_unavailable' }, { status: 502 });
    return Response.json({});
  });
  const target = 'other:/repo';
  await api.preflightMove(key, target);
  await api.startMove(key, 'move', target);
  await api.readMove('move', new AbortController().signal, machine);
  await assert.rejects(api.finishMove('move', machine), { status: 502 });
  assert.deepEqual(requests, [
    ['GET', `${home}/transfers/preflight`],
    ['POST', `${home}/sessions/session/move`],
    ['GET', `${home}/transfers/move`],
    ['POST', `${home}/transfers/move/finish`],
  ]);
});

test('a Git checkpoint pins the peer and rechecks the worktree before a separate move', async (t) => {
  const target = 'b'.repeat(64);
  const status = {
    head: 'old',
    dirty: ['one'],
    untracked: ['two'],
    kept: [],
    unpushed: 1,
    status_id: 'snapshot',
    remote: 'origin',
    cwd: '/src',
  };
  const checkpoint = {
    target,
    branch: 'albedo/work',
    commit: 'new',
    remote: 'origin',
    cwd: '/new path',
  };
  const requests = [];
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    const { pathname, searchParams } = new URL(url, 'http://gateway');
    if (pathname.endsWith('/preflight')) {
      requests.push([pathname, searchParams.get('target')]);
      return Response.json({
        target_daemon: { host: target },
        available: true,
        runs_there: [],
      });
    }
    const body = JSON.parse(init.body);
    requests.push([pathname, body]);
    if (body.op === 'git-status') return Response.json(status);
    if (body.op === 'git-handoff') return Response.json(checkpoint);
    return Response.json({ state: 'checklist', target: body.target });
  });
  const q = new CdQuestion(key, 'luna:/repo');
  t.after(() => q.close());
  await new Promise(setImmediate);
  const { head, status_id, remote } = await api.gitStatus(
    key,
    'origin',
    new AbortController().signal,
  );
  const plan = {
    target: q.peerId,
    head,
    status_id,
    remote,
    branch: 'albedo/work',
    cwd: '/new path',
    repo: '/repo',
    paths: ['two'],
    consent: true,
  };
  q.reviewCheckpoint(await api.prepareGitHandoff(key, plan));
  await new Promise(setImmediate);
  const pinned = `iroh://${target}/new path`;
  assert.equal(q.phase, 'asking');
  assert.equal(q.canMove, true);
  assert.deepEqual(requests, [
    [`${home}/transfers/preflight`, 'luna:/repo'],
    [
      `${home}/server/mesh/handoff`,
      { op: 'git-status', session: 'session', remote: 'origin' },
    ],
    [
      `${home}/server/mesh/handoff`,
      { ...plan, target, op: 'git-handoff', session: 'session' },
    ],
    [`${home}/transfers/preflight`, pinned],
  ]);
  await q.begin();
  assert.equal(q.phase, 'checklist');
  assert.equal(requests.at(-1)[1].target, pinned);
});

test('handoff reports a completed push when the peer checkout fails, without retrying', async (t) => {
  const detail = 'pushed commit to albedo/test; restore not confirmed';
  const fetch = t.mock.method(globalThis, 'fetch', async () =>
    Response.json({ detail }, { status: 422 }),
  );
  await assert.rejects(api.prepareGitHandoff(key, { consent: true }), {
    message: detail,
  });
  assert.equal(fetch.mock.callCount(), 1);
});

/** A daemon that answers a composer move; `now` holds what a test changes. */
function mover(t, now = {}) {
  const target = 'b'.repeat(64);
  const status = {
    head: 'old',
    dirty: ['one', '.env'],
    untracked: ['two'],
    kept: ['.env'],
    unpushed: 0,
    status_id: 'first',
    remote: 'origin',
    cwd: '/src/repo',
    ...now.status,
  };
  const sent = [];
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    const { pathname } = new URL(url, 'http://gateway');
    if (pathname.endsWith('/preflight'))
      return Response.json({
        target_daemon: { host: target },
        available: !now.busy,
        code: now.busy ? 'session_busy' : null,
        sessions: [],
        runs_there: [],
      });
    if (pathname.endsWith('/workspaces'))
      return Response.json({ directory: '/home/ana', items: [] });
    const body = init.body ? JSON.parse(init.body) : undefined;
    if (body?.op === 'git-status') return Response.json(status);
    sent.push(body);
    if (body?.op === 'git-handoff')
      return Response.json({ ...body, commit: 'new' });
    const { bindings = [], state = 'checklist' } = now;
    now.state = 'active';
    return Response.json({ state, target: body?.target ?? '', bindings });
  });
  const start = (copy = { repo: '/there/repo', branch: 'main' }) => {
    const move = new SessionMove(
      key,
      { id: target, name: 'luna', machine: target },
      Promise.resolve({
        remote: 'origin',
        computers: [{ id: target, copy, parent: '/there' }],
      }),
      'Fix the Picker!',
    );
    t.after(() => move.close());
    return Promise.all([move.read, move.question.checked]).then(() => move);
  };
  return { target, status, sent, start };
}

test('a composer move sends edits, holds back new and private files, and finishes alone', async (t) => {
  const { target, sent, start } = mover(t);
  const move = await start();
  assert.equal(move.bring, 'repo');
  assert.deepEqual([...move.selected], ['one']);
  assert.deepEqual(move.added, ['two']);
  assert.match(move.checkout, /^\/there\/repo-fix-the-picker-[0-9a-f]{4}$/);
  await move.go();
  await new Promise(setImmediate);
  const [push, begin] = sent;
  assert.equal(push.repo, '/there/repo');
  assert.deepEqual(push.paths, ['one']);
  assert.equal(push.consent, true);
  assert.equal(begin.target, `iroh://${target}${move.checkout}`);
  assert.equal(move.question.phase, 'moved');
});

test('a move with something still armed here waits on its checklist', async (t) => {
  const { start } = mover(t, { bindings: [{ kind: 'schedule', id: '1' }] });
  const move = await start();
  move.bring = 'context';
  await move.go();
  await new Promise(setImmediate);
  assert.equal(move.question.phase, 'checklist');
  assert.equal(move.folder, '/there/repo');
});

test('a computer without the repository clones it, and a clean checkout brings only the context', async (t) => {
  const { sent, start } = mover(t, {
    status: { dirty: [], untracked: [], kept: [] },
  });
  const move = await start(null);
  assert.equal(move.bring, 'context');
  assert.equal(move.folder, '/home/ana');
  move.bring = 'repo';
  assert.equal(move.checkout, '/there/repo');
  await move.go();
  assert.equal('repo' in sent[0], false);
});

test('a move that waited for a turn never pushes files that changed in it', async (t) => {
  const now = { busy: true };
  const { status, sent, start } = mover(t, now);
  const move = await start();
  assert.equal(move.ready, true);
  move.queued = true;
  now.busy = false;
  status.status_id = 'second';
  await move.resume();
  assert.equal(move.queued, false);
  assert.match(move.failure, /changed during that turn/);
  assert.deepEqual(sent, []);
  move.queued = true;
  await move.resume();
  assert.equal(sent[0].status_id, 'second');
});

test('a waiting move cancelled as the turn ends stays here', async (t) => {
  const now = { busy: true };
  const { sent, start } = mover(t, now);
  const move = await start();
  move.queued = true;
  now.busy = false;
  const resumed = move.resume();
  move.close();
  await resumed;
  assert.deepEqual(sent, []);
});

test('a session name becomes a branch segment', () => {
  assert.equal(slugOf('Añade: a/b  C'), 'an-ade-a-b-c');
  assert.equal(slugOf('(・∀・)'), 'session');
});
