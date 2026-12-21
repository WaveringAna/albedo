// How the accounts page reads a service's rotation off its profiles and
// writes it back (the accounts spec's mapping). A daemon E2E sees only the
// saved result; these check the choices: which profile leads, what order a
// list with stale ids shows, which profiles a write leaves alone.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const typeless = async (path) =>
  stripTypeScriptTypes(
    (await readFile(new URL(path, import.meta.url), 'utf8')).replace(
      /^import type .*;\n/gm,
      '',
    ),
    { mode: 'transform' },
  );
const providersURL = moduleURL(
  await typeless('../../../src/lib/settings/providers.ts'),
);
const accounts = await import(
  moduleURL(
    (await typeless('../../../src/lib/settings/accounts.ts')).replace(
      /from ['"]\.\/providers['"]/,
      `from ${JSON.stringify(providersURL)}`,
    ),
  )
);

const account = (id, extra = {}) => ({
  id,
  provider: 'claude',
  label: id,
  detail: '',
  kind: 'model',
  source: 'saved',
  endpoint: null,
  limited_until: null,
  expires_at: null,
  email: null,
  plan: null,
  needs_sign_in: false,
  selected_by_profiles: [],
  rotated_by_profiles: [],
  ...extra,
});
const profile = (extra = {}) => ({
  extension: 'claude',
  endpoint: null,
  protocol: 'chat_completions',
  model: 'm',
  effort: null,
  image_edge: null,
  account_id: null,
  account_ids: null,
  rotation: 'failover',
  project: null,
  location: null,
  has_key: false,
  ...extra,
});
const auth = [
  account('a'),
  account('b'),
  account('c'),
  account('g', { provider: 'codex' }),
  account('k', { kind: 'key', provider: 'openai' }),
];

test('the default profile leads, else the first that rotates', () => {
  const settings = {
    default_profile: 'zed',
    profiles: {
      alpha: profile(),
      beta: profile({ account_ids: ['b'] }),
      zed: profile({ account_ids: ['c'], rotation: 'spread' }),
      gpt: profile({ extension: 'codex' }),
    },
  };
  assert.equal(accounts.leadProfile('claude', settings), 'zed');
  assert.equal(
    accounts.leadProfile('claude', { ...settings, default_profile: 'gpt' }),
    'beta',
  );
  assert.equal(accounts.leadProfile('antigravity', settings), null);
});

test('order is the lead list (existing ids only), then the rest in auth order', () => {
  const settings = {
    default_profile: null,
    profiles: {
      claude: profile({ account_ids: ['c', 'gone', 'a'], rotation: 'spread' }),
    },
  };
  const { order, mode } = accounts.serviceRotation('claude', settings, auth);
  assert.deepEqual(
    order.map((item) => item.id),
    ['c', 'a', 'b'],
  );
  assert.equal(mode, 'spread');
});

test('an automatic lead with two accounts shows as Only #1', () => {
  const settings = { default_profile: null, profiles: { claude: profile() } };
  assert.equal(
    accounts.serviceRotation('claude', settings, auth).mode,
    'first',
  );
  assert.equal(
    accounts.serviceRotation('codex', settings, auth).mode,
    'failover',
  );
});

test('a write sets every following profile and leaves pins and own keys alone', () => {
  const settings = {
    default_profile: null,
    profiles: {
      auto: profile(),
      list: profile({ account_ids: ['a'] }),
      pinned: profile({ account_id: 'b' }),
      keyed: profile({ has_key: true }),
      gpt: profile({ extension: 'codex' }),
    },
  };
  const change = {
    account_ids: ['b', 'a'],
    rotation: 'spread',
    account_id: null,
  };
  assert.deepEqual(
    accounts.rotationPatch('claude', settings, ['b', 'a'], 'spread'),
    { profiles: { auto: change, list: change } },
  );
  assert.deepEqual(
    accounts.rotationPatch('antigravity', settings, ['x'], 'first'),
    {},
  );
});

test('moving clamps at the ends', () => {
  assert.deepEqual(accounts.moved(['a', 'b', 'c'], 'c', -1), ['a', 'c', 'b']);
  assert.deepEqual(accounts.moved(['a', 'b'], 'a', -1), ['a', 'b']);
});

test('status, and when every account is limited', () => {
  const now = Date.parse('2026-11-17T10:00:00Z');
  const soon = account('s', { limited_until: '2026-11-17T11:00:00Z' });
  const later = account('l', { limited_until: '2026-11-17T12:00:00Z' });
  const past = account('p', { limited_until: '2026-11-17T09:00:00Z' });
  const expired = account('e', { needs_sign_in: true });
  assert.equal(accounts.status(past, now).kind, 'ready');
  assert.equal(accounts.status(expired, now).kind, 'sign-in');
  assert.equal(accounts.status(soon, now).kind, 'limited');
  assert.equal(
    accounts.allLimited([later, soon, expired], now)?.toISOString(),
    '2026-11-17T11:00:00.000Z',
  );
  assert.equal(accounts.allLimited([later, past], now), null);
  assert.equal(accounts.allLimited([expired], now), null);
});

test('a key expiry reads relative and exact, and an expired key needs sign-in', () => {
  const now = Date.parse('2026-12-21T19:38:01.566Z');
  const nexus = (expires_at) =>
    account('n', {
      provider: 'nexus',
      endpoint: 'https://api.fireworks.ai/inference/v1',
      expires_at,
    });
  const week = accounts.keyExpiry(nexus('2026-12-28T19:38:01.566Z'), now);
  assert.equal(week.expired, false);
  assert.equal(week.relative, 'key expires in 7 days');
  assert.equal(week.at.toISOString(), '2026-12-28T19:38:01.566Z');
  assert.ok(week.exact.length > 0);
  assert.equal(
    accounts.keyExpiry(nexus('2026-12-21T22:00:00Z'), now).relative,
    'key expires in 2 hours',
  );
  assert.equal(
    accounts.keyExpiry(nexus('2026-12-21T19:50:00Z'), now).relative,
    'key expires in 11 minutes',
  );
  assert.equal(
    accounts.keyExpiry(nexus('2026-12-21T19:38:30Z'), now).relative,
    'key expires in under a minute',
  );
  assert.equal(
    accounts.status(nexus('2026-12-28T19:38:01.566Z'), now).kind,
    'ready',
  );
  const gone = nexus('2026-12-21T19:38:01.566Z');
  assert.equal(accounts.keyExpiry(gone, now).expired, true);
  assert.deepEqual(accounts.status(gone, now), {
    kind: 'sign-in',
    text: 'key expired',
  });
  assert.equal(accounts.keyExpiry(nexus(null), now), null);
  assert.equal(accounts.keyExpiry(nexus('soon'), now), null);
  assert.equal(accounts.status(nexus('soon'), now).kind, 'ready');
  assert.equal(accounts.allLimited([gone], now), null);
});

test('signing out of the last nexus account says the CLI keeps its key', () => {
  const nexus = account('n', { provider: 'nexus' });
  assert.equal(
    accounts.signOutConsequence(nexus, [nexus]),
    'Fireworks Nexus models stop working and its setup is removed. Sessions keep their history. The nexus CLI keeps its own key.',
  );
  const claude = account('c');
  assert.equal(
    accounts.signOutConsequence(claude, [claude]),
    'Claude models stop working and its setup is removed. Sessions keep their history.',
  );
});
