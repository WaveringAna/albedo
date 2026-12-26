// What counts as new depends on history positions and on text that was still
// streaming when the reader left, which a daemon test cannot see.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  firstUnseen,
  landings,
  lastSeen,
  recordSeen,
  saveSeen,
  seenIn,
} from '../../../src/lib/sessions/seen.ts';

const entry = (position, call) => ({
  id: `e${position}`,
  position,
  tool: call ? { tool_call_id: call } : null,
});
const reply = (key, text) => ({ kind: 'assistant', key, text });
const user = (key, from = null) => ({ kind: 'user', key, from, mail: null });
const tool = (key, call) => ({
  kind: 'tool',
  key,
  entry: { tool: { tool_call_id: call } },
});
const work = (...steps) => ({ kind: 'work', key: `w:${steps[0].key}`, steps });
const end = { kind: 'end', key: 'end:t1' };
const at = (entries, live = [], progress = []) =>
  seenIn({ entries, live, progress });
const live = (after, text, kind = 'text') => ({ after, kind, text });
const unseen = (groups, entries, seen) =>
  firstUnseen(groups, landings(entries), seen);

test('the first reply after the last one shown is new, and your own message is not', () => {
  const seen = at([entry(1), entry(2)]);
  const entries = [1, 2, 3, 4].map((position) => entry(position));
  const groups = [user('e1'), reply('e2', 'hi'), end, user('e3')];
  assert.equal(unseen(groups, entries, seen), null);
  assert.equal(unseen([...groups, reply('e4', 'yo')], entries, seen), 'e4');
  assert.equal(
    unseen([...groups.slice(0, 3), user('e3', 'mail')], entries, seen),
    'e3',
  );
});

test('a reply shown whole while it streamed is not new once it commits, but one that grew is', () => {
  const seen = at([entry(1)], [live(1, 'half a reply')]);
  const entries = [entry(1), entry(2), entry(3)];
  assert.equal(unseen([reply('live:a', 'half a reply')], entries, seen), null);
  assert.equal(unseen([reply('e2', 'half a reply\n')], entries, seen), null);
  assert.equal(
    unseen([reply('e2', 'half a reply'), reply('e3', 'more')], entries, seen),
    'e3',
  );
  assert.equal(unseen([reply('e2', 'half a reply, and')], entries, seen), 'e2');
});

test('history held back behind live output counts as shown by its live text', () => {
  const seen = at([entry(1), entry(2)], [live(1, 'first'), live(2, 'second')]);
  assert.equal(seen.position, 1);
  const groups = [reply('e2', 'first'), reply('e3', 'second')];
  assert.equal(unseen(groups, [1, 2, 3].map(entryAt), seen), null);
});
const entryAt = (position) => entry(position);

test('work is new from its first step; a call that finishes, or more work on it, is not', () => {
  const running = [entry(1), entry(2, 'a')];
  const seen = at(running);
  const entries = [...running, entry(3, 'a'), entry(4, 'b'), entry(5)];
  const same = work(tool('e3', 'a'), tool('e4', 'b'));
  assert.equal(unseen([same], entries, seen), null);
  assert.equal(unseen([same, reply('e5', 'done')], entries, seen), 'e5');
  const fresh = work(tool('e4', 'b'));
  assert.equal(unseen([fresh, reply('e5', 'done')], entries, seen), fresh.key);
  // Running before history had it.
  const early = at([entry(1)], [], [{ call: 'b' }]);
  assert.equal(unseen([fresh], entries, early), null);
});

test('a session keeps its furthest place across windows and visits', () => {
  const stored = new Map();
  globalThis.localStorage = new Proxy(
    {
      getItem: (key) => stored.get(key) ?? null,
      setItem: (key, value) => stored.set(key, value),
      removeItem: (key) => stored.delete(key),
    },
    {
      ownKeys: () => [...stored.keys()],
      getOwnPropertyDescriptor: () => ({
        enumerable: true,
        configurable: true,
      }),
    },
  );
  const place = (position) => ({ position, text: 0, thoughts: 0, calls: [] });
  assert.equal(lastSeen('s'), null);
  recordSeen('s', place(4));
  saveSeen('s');
  const [key] = stored.keys();
  assert.equal(JSON.parse(stored.get(key)).position, 4);
  // Another tab got further.
  stored.set(key, JSON.stringify(place(9)));
  assert.equal(lastSeen('s').position, 9);
  stored.set(key, 'not json');
  assert.equal(lastSeen('s').position, 4);
});
