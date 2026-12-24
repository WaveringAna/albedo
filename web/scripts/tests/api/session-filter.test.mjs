// A query's tokens become daemon filters; children and empty are filters, not text.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/api/session-filter.ts', import.meta.url),
    'utf8',
  ),
);
const {
  FILTER_SUGGESTIONS,
  activeChips,
  appliedDefaults,
  appliedFilter,
  filterKey,
  overriding,
  parseQuery,
  parseToken,
  readSessionFilter,
  sameFilter,
} = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

test('children parses as a filter token and never as search text', () => {
  assert.deepEqual(parseToken('is:children'), {
    key: 'children',
    value: true,
  });
  assert.deepEqual(parseToken('-is:children'), {
    key: 'children',
    value: false,
  });
  assert.deepEqual(parseToken('is:empty'), {
    key: 'empty',
    value: true,
  });
  assert.deepEqual(parseToken('-is:empty'), {
    key: 'empty',
    value: false,
  });
  assert.deepEqual(parseQuery('ts-sdk is:children -is:archived -is:empty'), {
    text: 'ts-sdk',
    filter: { children: true, archived: false, empty: false },
  });
  assert.deepEqual(parseQuery('is:child'), { text: 'is:child', filter: {} });
});

test('children joins the defaults like every other field', () => {
  const defaults = { worktree: false };
  const typed = { children: true };
  const effective = overriding(defaults, typed);
  assert.deepEqual(effective, { worktree: false, children: true });
  assert.equal(sameFilter(effective, defaults), false);
  assert.equal(
    sameFilter(overriding(defaults, { worktree: false }), defaults),
    true,
  );
  assert.match(filterKey(typed), /children=true/);
  assert.deepEqual(
    activeChips(defaults, typed).map((chip) => chip.token),
    ['-is:worktree', 'is:children'],
  );
  assert.deepEqual(
    FILTER_SUGGESTIONS.filter((item) => item.key === 'children').map(
      (item) => item.token,
    ),
    ['is:children', '-is:children'],
  );
});

test('old default session filters follow the new default', () => {
  assert.equal(readSessionFilter('-is:worktree'), '-is:children -is:empty');
  assert.equal(
    readSessionFilter('-is:worktree -is:empty'),
    '-is:children -is:empty',
  );
  assert.equal(readSessionFilter('  -is:worktree  '), '-is:children -is:empty');
  assert.equal(readSessionFilter('-is:archived'), '-is:archived');
  assert.equal(readSessionFilter(''), '');
  assert.equal(readSessionFilter(undefined), '-is:children -is:empty');
});

test('empty joins sameFilter like every other field', () => {
  const defaults = { children: false, empty: false };
  assert.equal(sameFilter({ ...defaults, empty: true }, defaults), false);
  assert.equal(sameFilter(defaults, { ...defaults }), true);
});

test('a search drops the saved defaults and keeps only typed tokens', () => {
  const saved = { worktree: false, archived: false };
  assert.deepEqual(appliedFilter(saved, {}, ''), saved);
  assert.deepEqual(appliedFilter(saved, {}, 'ts-sdk'), {});
  assert.deepEqual(appliedFilter(saved, { worktree: false }, 'ts-sdk'), {
    worktree: false,
  });
  assert.deepEqual(appliedFilter(saved, { worktree: true }, 'ts-sdk'), {
    worktree: true,
  });
  assert.deepEqual(appliedFilter(saved, { pinned: true }, 'auth'), {
    pinned: true,
  });
});

test('children drops the saved worktree default even without search text', () => {
  const saved = { worktree: false };
  assert.deepEqual(appliedDefaults(saved, { children: true }, ''), {});
  assert.deepEqual(appliedFilter(saved, { children: true }, ''), {
    children: true,
  });
  assert.deepEqual(appliedDefaults(saved, { children: false }, ''), saved);
  assert.deepEqual(appliedDefaults(saved, { children: true }, 'ts-sdk'), {});
});

test('chips show only what applies while searching', () => {
  const saved = { worktree: false };
  assert.deepEqual(
    activeChips(saved, {}).map((chip) => chip.token),
    ['-is:worktree'],
  );
  assert.deepEqual(
    activeChips(appliedDefaults(saved, {}, 'auth'), {}).map(
      (chip) => chip.token,
    ),
    [],
  );
  assert.deepEqual(
    activeChips(appliedDefaults(saved, { children: true }, ''), {
      children: true,
    }).map((chip) => chip.token),
    ['is:children'],
  );
});
