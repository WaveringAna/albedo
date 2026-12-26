// The overview of what a session started is grouped and ordered in the browser
// alone: a daemon run cannot see which group a row is in, or that rows hold
// still under a pointer.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/sessions/overview.ts', import.meta.url),
    'utf8',
  ),
);
const { gather, overviewGroups } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

const at = (minute) => `2026-10-14T12:${String(minute).padStart(2, '0')}:00Z`;
const session = (id, moved, state = 'idle', more = {}) => ({
  id,
  name: `the ${id} one`,
  model: 'gpt-6-luna',
  activity_at: at(moved),
  parent_id: 'lead',
  status: { blocking_reason: null },
  state,
  ...more,
});
const state = (found) => found.state;
const shape = (groups) =>
  groups.map((group) => [
    group.state,
    ...group.rows.map((row) => row.session.id),
  ]);

const listed = [
  session('old', 1),
  session('done', 50, 'closed'),
  session('new', 9),
  session('busy', 5, 'working'),
  session('stuck', 2, 'working', {
    status: { blocking_reason: { code: 'sign_in', detail: null } },
  }),
];

test('working leads and closed ends, blocked first and then the latest', () => {
  assert.deepEqual(shape(overviewGroups(listed, { state })), [
    ['working', 'stuck', 'busy'],
    ['idle', 'new', 'old'],
    ['closed', 'done'],
  ]);
});

test('held rows keep their order, and a session that arrives joins them', () => {
  const held = ['old', 'new'];
  const groups = overviewGroups([...listed, session('late', 30)], {
    state,
    held,
  });
  const idle = shape(groups).find(([group]) => group === 'idle');
  assert.deepEqual(
    idle.filter((id) => held.includes(id)),
    held,
  );
  assert.ok(idle.includes('late'));
});

test('a search finds names, models and artifacts, with every word', () => {
  const artifacts = [
    { id: 'a', title: 'linker timeline', session_id: 'old' },
    { id: 'b', title: 'elsewhere', session_id: 'stranger' },
  ];
  const find = (query) =>
    shape(overviewGroups(listed, { state, artifacts, query }));
  assert.deepEqual(find('LINKER old'), [['idle', 'old']]);
  assert.deepEqual(find('luna busy'), [['working', 'busy']]);
  assert.deepEqual(find('elsewhere'), []);
});

test('a row names the agent above it, and holds what it made', () => {
  const nested = session('nested', 3, 'idle', { parent_id: 'busy' });
  const artifacts = [{ id: 'a', title: 'page', session_id: 'nested' }];
  const rows = overviewGroups([...listed, nested], {
    state,
    artifacts,
  }).flatMap((group) => group.rows);
  const row = rows.find((found) => found.session.id === 'nested');
  assert.equal(row.parent.id, 'busy');
  assert.deepEqual(row.artifacts, artifacts);
  assert.equal(
    rows.find((found) => found.session.id === 'old').parent,
    undefined,
  );
});

test('a child that is also in the started list is listed once', () => {
  const child = session('child', 1);
  const peer = session('peer', 2, 'idle', { parent_id: null });
  assert.deepEqual(gather([child], [{ ...child, name: 'older' }, peer]), [
    child,
    peer,
  ]);
});
