// The browser reads usage and limits through two thin helpers, and the query
// they build is the whole of its side of the contract with `GET /usage` and
// `GET /usage/quota`. A filter that drops its empty account asks for every
// account of a provider instead of the one that has none, and a limits read
// from the wrong route would show a failed poll as "no limits" — both silent,
// both invisible to a daemon E2E that never sees the client's query.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const typeless = async (path) =>
  stripTypeScriptTypes(
    (await readFile(new URL(path, import.meta.url), 'utf8')).replace(
      /^import type .*;\n/gm,
      '',
    ),
    { mode: 'transform' },
  );
const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const clientURL = moduleURL(
  (await typeless('../../../src/lib/api/client.ts'))
    .replace(
      "'openapi-fetch'",
      JSON.stringify(import.meta.resolve('openapi-fetch')),
    )
    .replace(
      "'./transport'",
      JSON.stringify(import.meta.resolve('../../../src/lib/api/transport.ts')),
    ),
);
const api = await import(
  moduleURL(
    (await typeless('../../../src/lib/api/settings.ts')).replace(
      "'./client'",
      JSON.stringify(clientURL),
    ),
  )
);

/** Answers every read with `body` and keeps the addresses asked for. */
function stub(t, body = {}) {
  const asked = [];
  t.after(() => delete globalThis.fetch);
  globalThis.fetch = async (url) => {
    asked.push(String(url));
    return { ok: true, status: 200, json: async () => body };
  };
  return asked;
}

/** The one read `asked` holds, as its path and its query. */
function read(asked) {
  assert.equal(
    asked.length,
    1,
    `expected one read, saw ${JSON.stringify(asked)}`,
  );
  const [address] = asked;
  const url = new URL(address, 'http://albedo.invalid');
  return { path: url.pathname, query: url.searchParams };
}

test('an artifact and its sending session keep the selected home', async (t) => {
  const machine = 'a'.repeat(64);
  const item = { id: 'same', key: 'cap', session_id: 'chat', version: 2 };
  const body = { items: [item], ...item };
  const asked = stub(t, body);
  const [local] = await api.listArtifacts({ session: 'chat' });
  const [peer] = await api.listArtifacts({ session: `${machine}~chat` });
  assert.equal(local.id, 'same');
  assert.equal(peer.id, `${machine}~same`);
  const detail = await api.getArtifact(peer.id);
  assert.equal(detail.id, peer.id);
  assert.equal(detail.session_id, `${machine}~chat`);
  assert.equal(
    await api.waitForArtifact(detail, new AbortController().signal),
    2,
  );
  await api.deleteArtifact(peer.id);
  await assert.rejects(
    api.listArtifacts({ session: `${machine}~chat`, machine: '' }),
    /Conflicting artifact homes/,
  );
  const list = '/extensions/artifacts/items';
  const remote = `/api/mesh/homes/${machine}${list}`;
  assert.deepEqual(asked, [
    `/api${list}?limit=200&session=chat`,
    `${remote}?limit=200&session=chat`,
    `${remote}/same`,
    `/api/mesh/homes/${machine}/extensions/artifacts/frame/same.cap/2/.albedo/version?after=2`,
    `${remote}/same`,
  ]);
});

test('a usage read asks for its days and offset, and nothing else', async (t) => {
  const asked = stub(t);
  await api.getUsage(7, -360);
  const { path, query } = read(asked);
  assert.equal(path, '/api/usage');
  assert.deepEqual(
    [...query],
    [
      ['days', '7'],
      ['utc_offset_minutes', '-360'],
    ],
  );
});

test('a provider narrows the read, and its empty account is a filter of its own', async (t) => {
  // The endpoint goes as it is named in `lines` and `scopes`, a `+` or `/` included.
  const provider = 'responses:https://api.example.com/v1+beta';
  let asked = stub(t);
  await api.getUsage(30, 120, undefined, { provider });
  let { path, query } = read(asked);
  assert.equal(path, '/api/usage');
  assert.equal(query.get('provider'), provider);
  assert.equal(query.has('account'), false);

  // Present but empty is the provider's own unlabelled account: leaving it out asks for every account.
  asked = stub(t);
  await api.getUsage(1, 0, undefined, { provider, account: '' });
  ({ query } = read(asked));
  assert.equal(query.has('account'), true);
  assert.equal(query.get('account'), '');

  asked = stub(t);
  await api.getUsage(1, 0, undefined, { provider, account: 'me@example.com' });
  ({ query } = read(asked));
  assert.equal(query.get('account'), 'me@example.com');
});

test('an account without its provider is not asked for', async (t) => {
  // Two providers can label accounts the same way, so an account alone is meaningless; the daemon refuses it.
  const asked = stub(t);
  await api.getUsage(1, 0, undefined, { account: 'me@example.com' });
  const { query } = read(asked);
  assert.equal(query.has('provider'), false);
  assert.equal(query.has('account'), false);
});

test('limits come from the quota read, and a daemon that polls none sends none', async (t) => {
  const limit = {
    provider: 'anthropic',
    account_id: 'me@example.com',
    limit_id: 'five_hour',
    label: '5 hour',
    used_percent: 40,
  };
  const asked = stub(t, { items: [limit] });
  assert.deepEqual(await api.getLimits(), [limit]);
  assert.equal(read(asked).path, '/api/usage/quota');

  stub(t, { items: [] });
  assert.deepEqual(await api.getLimits(), []);
});
