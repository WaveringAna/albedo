// Which rows and excerpts a search shows is decided in the browser; daemon tests see only its pages.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';
import { effect_root, flush } from 'svelte/internal/client';

const read = async (name) =>
  stripTypeScriptTypes(
    await readFile(
      new URL(`../../../src/lib/${name}`, import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  );
const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;

const { excerpt, withTranscriptMatches } = await import(
  moduleURL(await read('sessions/search-match.ts'))
);
const joined = (segments) => segments.map((segment) => segment.text).join('');
const hits = (segments) =>
  segments.filter((segment) => segment.hit).map((segment) => segment.text);

test('an excerpt marks the literal query, across case and line breaks', () => {
  assert.deepEqual(
    hits(excerpt('fix Duplicated\n  Reads here', 'duplicated reads')),
    ['Duplicated Reads'],
  );
  assert.deepEqual(hits(excerpt('call f(a.b) or f(a-b)', 'f(a.b)')), [
    'f(a.b)',
  ]);
  assert.deepEqual(hits(excerpt('nothing here', 'absent')), []);
});

test('a match deep in an excerpt is brought to its start', () => {
  const segments = excerpt(`${'word '.repeat(60)}needle end`, 'needle');
  assert.ok(joined(segments).startsWith('…\u2060word '));
  assert.ok(joined(segments).indexOf('needle') <= 30);
  const emoji = joined(excerpt(`${'😀'.repeat(40)}xneedle`, 'needle'));
  assert.ok(emoji.isWellFormed());
});

test('sessions only their transcript matched follow the ranked ones', () => {
  const named = { id: 'named' };
  const said = { id: 'said', search_match: 'the duplicated reads' };
  const local = { id: 'local' };
  const items = [said, local, named];
  assert.deepEqual(withTranscriptMatches([named], items, 'reads', true), [
    named,
    said,
  ]);
  assert.deepEqual(
    withTranscriptMatches([], items, 'folded differently', true),
    [said],
    'the daemon decides what matches its own query',
  );
  assert.deepEqual(
    withTranscriptMatches([], items, 'writes', false),
    [],
    'an older query’s match does not answer a new one',
  );
});

test('a search reports a failure, retries, and knows which query its rows answer', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const asked = [];
  globalThis.__sessionSearch = {
    list: (_signal, options) =>
      new Promise((resolve, reject) =>
        asked.push({ options, resolve, reject }),
      ),
  };
  t.after(() => delete globalThis.__sessionSearch);
  const stubs = {
    '../api':
      'export const listSessions = (...a) => globalThis.__sessionSearch.list(...a);',
    '../api/session-filter': await read('api/session-filter.ts'),
    './sessions.svelte':
      'export const sessions = { defaults: {}, all: [], revision: 0, mesh: { peers: new Map() } };',
  };
  const code = compileModule(
    `${await read('sessions/session-search.svelte.ts')}
    export const typed = $state({ text: 'first' });`,
    { filename: 'session-search.svelte.js', generate: 'client' },
  ).js.code.replace(/from (['"])(.*?)\1/g, (_, _quote, path) => {
    const url = stubs[path]
      ? moduleURL(stubs[path])
      : import.meta.resolve(path);
    return `from ${JSON.stringify(url)}`;
  });
  const { SessionSearch, typed } = await import(
    moduleURL(
      code.replace(
        /^import (['"])(.*?)\1/gm,
        (_, _quote, path) =>
          `import ${JSON.stringify(import.meta.resolve(path))}`,
      ),
    )
  );
  let search;
  t.after(
    effect_root(() => {
      search = new SessionSearch(
        () => ({}),
        () => typed.text,
      );
    }),
  );
  const settle = async () => {
    await new Promise((resolve) => setImmediate(resolve));
    flush();
  };
  flush();
  t.mock.timers.tick(150);
  asked[0].resolve({ items: [{ id: 'a' }], next: 'more' });
  await settle();
  assert.deepEqual([search.text, search.current], ['first', true]);

  const paging = search.load();
  asked[1].reject(new Error('offline'));
  await paging;
  assert.equal(search.failed, true);
  assert.deepEqual(
    search.items.map((item) => item.id),
    ['a'],
    'a page that fails keeps the rows before it',
  );
  const again = search.retry();
  assert.equal(asked[2].options.next, 'more');
  asked[2].resolve({ items: [{ id: 'b' }], next: null });
  await again;
  assert.equal(search.failed, false);
  assert.deepEqual(
    search.items.map((item) => item.id),
    ['a', 'b'],
  );

  typed.text = 'second';
  flush();
  assert.deepEqual([search.text, search.current], ['first', false]);
  t.mock.timers.tick(150);
  typed.text = 'third';
  flush();
  asked[3].resolve({ items: [{ id: 'late' }], next: null });
  await settle();
  assert.deepEqual(
    search.items.map((item) => item.id),
    ['a', 'b'],
    'an answer to a query already replaced is dropped',
  );
});
