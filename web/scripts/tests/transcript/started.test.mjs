// Where the rows for started sessions go is decided in the browser alone: the
// daemon only says who started whom and when.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/transcript/agentTree.ts', import.meta.url),
    'utf8',
  ),
);
const { withStarted } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

const user = (at) => ({ kind: 'user', key: `user:${at}`, at });
const reply = (at) => ({ kind: 'assistant', key: `reply:${at}`, at });
const work = { kind: 'work', key: 'work', steps: [] };
const end = { kind: 'end', key: 'end', seed: 21 };
const place = (groups, started, more = false) =>
  withStarted(groups, started, more).map((group) =>
    group.kind === 'started' ? group.ids.join('+') : group.key,
  );

test('sessions follow the work that started them, before the reply', () => {
  assert.deepEqual(
    place(
      [user(10), work, reply(20), end],
      [
        { id: 'b', at: 15 },
        { id: 'a', at: 12 },
      ],
    ),
    ['user:10', 'work', 'a+b', 'reply:20', 'end'],
  );
});

test('sessions a click made after a turn close it, before the next message', () => {
  const clicked = [{ id: 'a', at: 25 }];
  const turn = [user(10), reply(20), end];
  assert.deepEqual(place(turn, clicked), ['user:10', 'reply:20', 'end', 'a']);
  assert.deepEqual(place([...turn, user(30)], clicked), [
    'user:10',
    'reply:20',
    'end',
    'a',
    'user:30',
  ]);
});

test('sessions a turn started stay above its sign-off', () => {
  assert.deepEqual(place([user(10), work, end], [{ id: 'a', at: 12 }]), [
    'user:10',
    'work',
    'a',
    'end',
  ]);
});

test('a reply still streaming stays below the sessions its turn started', () => {
  const live = { kind: 'assistant', key: 'live:1' };
  assert.deepEqual(place([user(10), work, live], [{ id: 'a', at: 12 }]), [
    'user:10',
    'work',
    'a',
    'live:1',
  ]);
});

test('a session from a page not loaded yet waits for it', () => {
  const started = [{ id: 'old', at: 5 }];
  assert.deepEqual(place([user(10)], started, true), ['user:10']);
  assert.deepEqual(place([user(10)], started), ['old', 'user:10']);
});
