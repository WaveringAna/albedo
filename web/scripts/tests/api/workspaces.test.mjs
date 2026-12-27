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
const { CdQuestion } = await import(await load('chat/cd.svelte'));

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
