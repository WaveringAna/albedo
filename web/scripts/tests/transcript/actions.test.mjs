// A cell's intent is read from its code in the client. A wrong split hides code
// the cell ran, or names a cell by code as if it were prose; both look plausible.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const read = async (name) =>
  stripTypeScriptTypes(
    await readFile(
      new URL(`../../../src/lib/transcript/${name}.ts`, import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  );
const { cellIntent, leadIcon } = await import(
  moduleURL(
    (await read('actions')).replace('./burst', moduleURL(await read('burst'))),
  )
);

test('an intent takes only its own comment off the code', () => {
  assert.deepEqual(cellIntent('find it', '\n## find it \n\n  a = 1\n# b\n'), {
    text: 'find it',
    code: '  a = 1\n# b\n',
  });
  assert.deepEqual(cellIntent('find it', '# find it'), {
    text: 'find it',
    code: '',
  });
  const long = '# find it all\na = 1';
  assert.deepEqual(cellIntent('find it', long), {
    text: 'find it',
    code: long,
  });
});

test('a cell that opens with code has no intent, and an unread one keeps its title', () => {
  assert.equal(cellIntent('a = 1', 'a = 1\n# later'), null);
  assert.equal(cellIntent(null, '# '), null);
  assert.deepEqual(cellIntent('find it', null), {
    text: 'find it',
    code: null,
  });
});

test('the icon follows the edit, then the command, then the first action', () => {
  const kinds = (...names) => names.map((kind) => ({ kind }));
  assert.equal(leadIcon(kinds('read', 'run', 'edit')), 'trace-edit');
  assert.equal(leadIcon(kinds('read', 'run')), 'terminal');
  assert.equal(leadIcon(kinds('search', 'read')), 'search');
  assert.equal(leadIcon([]), 'code');
});
