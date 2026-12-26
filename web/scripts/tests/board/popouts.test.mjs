// A popped-out page shows what albedo itself popped out and nothing an address
// says: any site can link to one, and showing a terminal starts its shell.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;

const board = {
  id: 'board',
  windows: {},
  pane: (id) => ({
    tile: { id: 'leaf', kind: 'leaf', window: id },
    windows: { [id]: board.windows[id] },
  }),
  popOut() {},
};
globalThis.testBoards = { board };

const stubs = {
  '../api': `let next = 0; export const uuidv7 = () => 'key-' + ++next;`,
  './board.svelte': `
    export const boardOf = () => null;
    export const everyBoard = () => [];
    export const tileElement = () => null;`,
  './boards.svelte': `export const boards = globalThis.testBoards;`,
  '../ui/layout.svelte': `export const layout = { phone: false };`,
  '../ui/prefs.svelte': `
    export const prefs = {};
    export const readModelNames = (it) => it;
    export const readPalette = (it) => it;`,
  '../tiles/tree': `
    export const leaf = (window) => ({ id: 'leaf', kind: 'leaf', window });`,
  '../ui/foundation/type': `export const readText = (it) => it;`,
  '../pairing/mode': `export const paired = false;`,
};

const file = new URL(
  '../../../src/lib/board/popouts.svelte.ts',
  import.meta.url,
);
const code = compileModule(
  stripTypeScriptTypes(await readFile(file, 'utf8'), { mode: 'transform' }),
  { filename: 'popouts.svelte.js', generate: 'client' },
).js.code.replace(
  /from (['"])(.*?)\1/g,
  (_, _quote, path) =>
    `from ${JSON.stringify(stubs[path] ? moduleURL(stubs[path]) : import.meta.resolve(path))}`,
);

let pages = 0;
/** The module as a page at `search` runs it, with what its tab's storage holds. */
function page(search, held = new Map()) {
  globalThis.location = { pathname: '/', search };
  globalThis.sessionStorage = {
    getItem: (key) => held.get(key) ?? null,
    setItem: (key, value) => held.set(key, value),
    removeItem: (key) => held.delete(key),
  };
  return import(moduleURL(`${code}\n// page ${++pages}`));
}

const window = (type) => ({
  id: `${type}:1`,
  type,
  data: { terminalId: '1', cwd: '/usr' },
});

test('an address from elsewhere opens no window', async () => {
  for (const type of ['pty', 'editor', 'app', 'session', 'artifact']) {
    const record = window(type);
    const tile = { id: 'leaf', kind: 'leaf', window: record.id };
    const pane = { tile, windows: { [record.id]: record } };
    for (const query of [
      { pop: 'board', window: JSON.stringify(record) },
      { pop: 'board', pane: record.id, tile: JSON.stringify(pane) },
      { pop: JSON.stringify({ board: 'board', id: record.id, pane }) },
      { pop: 'key-1' },
    ]) {
      const { popup } = await page(`?${new URLSearchParams(query)}`);
      assert.equal(popup, null, `${type}: ${Object.keys(query)}`);
    }
  }
});

test('a page albedo opened shows the pane, also after a reload', async (t) => {
  const record = window('pty');
  board.windows = { [record.id]: record };
  let address;
  let copy;
  t.mock.timers.enable({ apis: ['setInterval', 'setTimeout'] });
  const held = new Map();
  // A browser gives a popup a copy of its opener's storage as it opens.
  globalThis.open = (url) => {
    address = url;
    copy = new Map(held);
    return { closed: true };
  };
  const { popOut } = await page('', held);
  popOut(record.id);
  assert.doesNotMatch(address, /usr|pty/);
  const search = address.slice(address.indexOf('?'));
  assert.equal(held.size, 0);
  for (let load = 0; load < 2; load++) {
    const { popup } = await page(search, copy);
    assert.equal(popup.board, 'board');
    assert.equal(popup.id, record.id);
    assert.deepEqual(popup.pane, board.pane(record.id));
  }
});
