// The computers settings against the real store, with only its HTTP calls
// stubbed. Half of linking happens on the other computer, so the page reads in
// the background, and those reads must not hide what the user has to act on.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const apiURL = moduleURL(`
  export class ApiError extends Error { constructor(status) { super("unavailable"); this.status = status; } }
  export const calls = [];
  export const answers = {};
  const call = (name) => async (...args) => {
    if (name !== 'read') calls.push([name, ...args]);
    const answer = answers[name];
    if (answer instanceof Error) throw answer;
    return answer;
  };
  export const readMembership = call('read');
  export const inviteComputer = call('invite');
  export const joinComputer = call('join');
  export const acceptComputer = call('accept');
  export const removeComputer = call('remove');
`);
const { ApiError, calls, answers } = await import(apiURL);
const source = await readFile(
  new URL('../../../src/lib/pairing/computers.svelte.ts', import.meta.url),
  'utf8',
);
const { ComputersStore } = await import(
  moduleURL(
    compileModule(stripTypeScriptTypes(source, { mode: 'transform' }), {
      filename: 'computers.svelte.js',
      generate: 'client',
    }).js.code.replace(
      /from (['"])(.*?)\1/g,
      (_, _quote, path) =>
        `from ${JSON.stringify(path === '../api' ? apiURL : import.meta.resolve(path))}`,
    ),
  )
);

const laptop = { id: 'c'.repeat(64), name: 'laptop', online: true };
const membership = (fields = {}) => ({
  enabled: true,
  self: { id: 'd'.repeat(64), name: 'desk' },
  peers: [],
  pending: [],
  ...fields,
});

/** A store that has read `first`, with the clock under the test's control. */
async function open(t, first = membership()) {
  t.mock.timers.enable({
    apis: ['setTimeout', 'Date'],
    now: 1_800_000_000_000,
  });
  calls.length = 0;
  answers.read = first;
  let changes = 0;
  const store = new ComputersStore(() => changes++);
  t.after(() => store.dispose());
  await store.refresh();
  return { store, changes: () => changes };
}

test('a refused join stays on screen through later reads', async (t) => {
  const { store } = await open(t);
  answers.join = new Error('that ticket was used, replaced or expired');
  assert.equal(await store.join(' albedo1x ', ''), false);
  await store.refresh();
  assert.equal(store.error, 'that ticket was used, replaced or expired');
  assert.deepEqual(calls, [['join', 'albedo1x', undefined]]);
});

test('an older daemon keeps setup read only until it supports membership', async (t) => {
  const { store } = await open(t, new ApiError(403));
  assert.equal(store.readOnly, true);
  assert.equal(store.membership, undefined);
  answers.read = membership({ enabled: false, self: undefined });
  await store.refresh();
  assert.equal(store.readOnly, false);
  assert.equal(store.first, true);
  assert.equal(store.error, '');
  assert.deepEqual(calls, []);
});

test('a failed first read clears once the page loads', async (t) => {
  const { store } = await open(t, new Error('daemon restarting'));
  assert.equal(store.error, 'daemon restarting');
  answers.read = membership();
  await store.refresh();
  assert.equal(store.error, '');
});

test('a join ends when the other computer accepts it', async (t) => {
  const { store, changes } = await open(t);
  answers.join = { id: laptop.id, name: 'laptop', code: 'f380cf93' };
  await store.join('albedo1x', '');
  assert.equal(store.joining.code, 'f380cf93');
  answers.read = membership({ peers: [laptop] });
  await store.refresh();
  assert.equal(store.joining, undefined);
  assert.equal(store.linked, 'laptop');
  assert.equal(changes(), 1);
});

test('a join nobody accepts says so', async (t) => {
  const { store } = await open(t);
  answers.join = { id: laptop.id, name: 'laptop', code: 'f380cf93' };
  await store.join('albedo1x', '');
  t.mock.timers.setTime(1_800_000_300_000);
  await store.refresh();
  assert.equal(store.joining, undefined);
  assert.match(store.error, /laptop didn’t accept in time/);
});

test('a request takes the place of the ticket it used', async (t) => {
  const { store } = await open(t);
  answers.invite = { ticket: 'albedo1x', expires_at: 1_800_000_300 };
  await store.invite('');
  assert.equal(store.invitation.ticket, 'albedo1x');
  answers.read = membership({
    pending: [{ id: laptop.id, name: 'laptop', code: 'f380cf93' }],
  });
  await store.refresh();
  assert.equal(store.invitation, undefined);
});

test('only the first link names this computer', async (t) => {
  const { store } = await open(
    t,
    membership({ enabled: false, self: undefined }),
  );
  answers.invite = { ticket: 'albedo1x', expires_at: 1_800_000_300 };
  answers.read = membership();
  await store.invite(' desk ');
  await store.invite('desk');
  assert.deepEqual(calls, [
    ['invite', 'desk'],
    ['invite', undefined],
  ]);
});
