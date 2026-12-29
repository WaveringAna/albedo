import assert from 'node:assert/strict';
import { test } from 'node:test';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { onMain, publish, wispSettings } from '../../deploy-wisp.mjs';
import { parseHeaders } from '../../static-headers.mjs';

const main = "script-src 'self' 'sha256-fixture'; frame-ancestors 'none'";
const frame = "sandbox allow-scripts; frame-ancestors 'self'";
const policy = `/*
  Content-Security-Policy: ${main}
  X-Frame-Options: DENY
  Referrer-Policy: no-referrer
/artifact-frame/
  ! Content-Security-Policy
  ! X-Frame-Options
  Content-Security-Policy: ${frame}
/artifact-frame/index.html
  ! Content-Security-Policy
  ! X-Frame-Options
  Content-Security-Policy: ${frame}
/assets/*
  Cache-Control: public, max-age=31536000, immutable
`;

test('wisp replaces the page policy on the frame without setting a frame-deny header there', () => {
  const { headers } = wispSettings(parseHeaders(policy));
  assert.deepEqual(
    headers.filter(({ name }) => name === 'X-Frame-Options'),
    ['/', '/index.html', '/index'].map((path) => ({
      path,
      name: 'X-Frame-Options',
      value: 'DENY',
    })),
  );
  assert.deepEqual(
    headers.filter(({ name }) => name === 'Content-Security-Policy'),
    [
      { name: 'Content-Security-Policy', value: main },
      {
        path: '/artifact-frame/',
        name: 'Content-Security-Policy',
        value: frame,
      },
      {
        path: '/artifact-frame/index.html',
        name: 'Content-Security-Policy',
        value: frame,
      },
    ],
  );
  assert.deepEqual(headers.at(-1), {
    path: '/assets/*',
    name: 'Cache-Control',
    value: 'public, max-age=31536000, immutable',
  });
});

test('wisp deployment refuses a build with no pairing or artifact frame protection', () => {
  assert.throws(
    () =>
      wispSettings(parseHeaders(policy.replace("frame-ancestors 'none'", ''))),
    /pairing page must forbid framing/,
  );
  assert.throws(
    () =>
      wispSettings(
        parseHeaders(policy.replaceAll(frame, "frame-ancestors 'self'")),
      ),
    /Missing artifact sandbox policy/,
  );
});

test('wisp deployment refuses header removals it cannot implement', () => {
  assert.throws(
    () => wispSettings(parseHeaders(policy + '  ! Referrer-Policy\n')),
    /Wisp cannot remove Referrer-Policy/,
  );
});

function history(t) {
  const before = process.cwd();
  const repo = mkdtempSync(join(tmpdir(), 'deploy-web-'));
  t.after(() => {
    process.chdir(before);
    rmSync(repo, { recursive: true, force: true });
  });
  process.chdir(repo);
  // The pre-commit hook can run with the parent checkout's index.
  for (const name of [
    'GIT_DIR',
    'GIT_INDEX_FILE',
    'GIT_WORK_TREE',
    'GIT_COMMON_DIR',
  ]) {
    if (!(name in process.env)) continue;
    const previous = process.env[name];
    delete process.env[name];
    t.after(() => {
      process.env[name] = previous;
    });
  }
  const git = (...args) =>
    execFileSync('git', args, { encoding: 'utf8' }).trim();
  git('init', '-q', '-b', 'main');
  git('config', 'uploadpack.allowFilter', 'true');
  const commit = (label) => {
    git(
      '-c',
      'user.name=Test',
      '-c',
      'user.email=test@example.org',
      '-c',
      'commit.gpgSign=false',
      'commit',
      '--allow-empty',
      '-qm',
      label,
    );
    return git('rev-parse', 'HEAD');
  };
  const first = commit('first');
  const middle = commit('second');
  const latest = commit('third');
  return { git, repo, commit, first, middle, latest };
}

function pds(t) {
  const store = { record: null, writes: [] };
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    if (!init.method) {
      assert.ok(url.includes('com.atproto.repo.getRecord?'));
      return store.record
        ? Response.json(store.record)
        : Response.json({ error: 'RecordNotFound' }, { status: 400 });
    }
    assert.ok(url.endsWith('/com.atproto.repo.putRecord'));
    const { record, swapRecord, collection, rkey } = JSON.parse(init.body);
    assert.equal(collection, 'sh.albedo.deploy');
    assert.equal(rkey, 'albedo-app');
    assert.equal(init.headers.authorization, 'Bearer test');
    if (swapRecord !== (store.record?.cid ?? null))
      return Response.json({ error: 'InvalidSwap' }, { status: 400 });
    store.writes.push(record.state);
    store.record = { cid: `cid-${store.writes.length}`, value: record };
    return Response.json({ cid: store.record.cid });
  });
  return store;
}

test('a shallow build behind main can advance the site but an older build cannot roll it back', async (t) => {
  const { repo, git, commit, first, middle, latest } = history(t);
  const store = pds(t);
  await publish(first, 'test', async () => {});
  git('clone', '-q', '--depth=2', pathToFileURL(repo).href, 'worker');
  process.chdir('worker');
  git('checkout', '-q', '--detach', middle);
  assert.equal(onMain(), middle);
  commit('not on main');
  assert.throws(onMain, /not on main/);
  const sent = [];
  for (const sha of [middle, first, middle, latest, middle])
    await publish(sha, 'test', async () => sent.push(sha));
  assert.deepEqual(sent, [middle, latest]);
  assert.equal(store.record.value.commit, latest);
  assert.equal(store.record.value.state, 'verified');
});

test('two publishers racing from an empty record cannot both enter deployment', async (t) => {
  const { first, latest } = history(t);
  const store = pds(t);
  const blocked = Promise.withResolvers();
  const enter = Promise.withResolvers();
  const order = [];
  const a = publish(first, 'test', async () => {
    order.push(first);
    await blocked.promise;
  });
  const b = publish(
    latest,
    'test',
    async () => order.push(latest),
    async () => {
      enter.resolve();
      await blocked.promise;
    },
  );
  await enter.promise;
  assert.deepEqual(order, [first]);
  blocked.resolve();
  await Promise.all([a, b]);
  assert.deepEqual(order, [first, latest]);
  assert.deepEqual(store.writes, [
    'publishing',
    'verified',
    'publishing',
    'verified',
  ]);
});

test('a partial deployment permits repair but fences older and unrelated builds', async (t) => {
  const { first, middle, git, commit } = history(t);
  const store = pds(t);
  await assert.rejects(
    publish(middle, 'test', async () => {
      throw Error('settings');
    }),
    /settings/,
  );
  assert.equal(store.record.value.state, 'failed');
  await publish(first, 'test', () => assert.fail('rollback'));
  git('checkout', '-q', '--detach', first);
  await assert.rejects(
    publish(commit('diverged'), 'test', () => assert.fail('diverged')),
    /Unrelated/,
  );
  await publish(middle, 'test', async () => {});
  assert.equal(store.record.value.state, 'verified');
});

test('a publisher never steals an abandoned claim or overwrites malformed state', async (t) => {
  const store = pds(t);
  const sha = 'a'.repeat(40);
  const deploy = () => assert.fail('unexpected upload');
  store.record = {
    cid: 'cid',
    value: { $type: 'sh.albedo.deploy', commit: sha, state: 'publishing' },
  };
  t.mock.timers.enable({ apis: ['Date'], now: 0 });
  await assert.rejects(
    publish(sha, 'test', deploy, async () => t.mock.timers.tick(15 * 60_000)),
    /still held/,
  );
  store.record.value.commit = '--all';
  await assert.rejects(publish(sha, 'test', deploy), /Invalid web publication/);
  assert.deepEqual(store.writes, []);
});

test('an uploader timeout holds the claim until the worker is confirmed stopped', async (t) => {
  const store = pds(t);
  const timedOut = Object.assign(new Error('npx timed out'), {
    code: 'ETIMEDOUT',
  });
  await assert.rejects(
    publish('a'.repeat(40), 'test', async () => {
      throw timedOut;
    }),
    /timed out/,
  );
  assert.deepEqual(store.writes, ['publishing']);
});
