// What a person approves is what these rows show, so nothing free-form may
// be missing from them and every redaction must sit on the text it names.
import assert from 'node:assert/strict';
import test from 'node:test';
import { readable } from '../../../src/lib/sessions/export/export-rows.ts';

const finding = (path, start, end, category, target = 'value') => ({
  line: 1,
  path,
  start,
  end,
  category,
  target,
  source: 'model',
});
const said = (segments) => segments.map((part) => part.text).join('');

test('redactions count Unicode scalars, not UTF-16 units', () => {
  const row = readable(
    JSON.stringify({ type: 'user', text: '👋🏽 mail [EMAIL] now' }),
    true,
    [finding('/text', 8, 15, 'email')],
  );
  assert.equal(row.kind, 'user');
  assert.equal(row.missed, 0);
  assert.deepEqual(row.parts[0].text, [
    { text: '👋🏽 mail ', category: null },
    { text: '[EMAIL]', category: 'email' },
    { text: ' now', category: null },
  ]);
});

test('nested arguments show every value and mark redacted keys', () => {
  const row = readable(
    JSON.stringify({
      type: 'tool_call',
      position: 4,
      call_id: 'c1',
      name: 'bash',
      arguments: { 'a/b~[KEY]': ['one', 5551234, null], empty: {} },
    }),
    true,
    [finding('/arguments/a~1b~0[KEY]', 4, 9, 'secret_token', 'key')],
  );
  assert.equal(row.kind, 'tool call');
  assert.equal(row.missed, 0);
  assert.deepEqual(
    row.parts.map((part) => [said(part.label), said(part.text)]),
    [
      ['name', 'bash'],
      ['arguments / a/b~[KEY] / 1', 'one'],
      ['arguments / a/b~[KEY] / 2', '5551234'],
      ['arguments / a/b~[KEY] / 3', 'null'],
      ['arguments / empty', '{}'],
    ],
  );
  assert(
    row.parts[1].label.some(
      (part) => part.text === '[KEY]' && part.category === 'secret_token',
    ),
  );
});

test('a piece of a long row shows its raw text and counts what is unmarked', () => {
  const row = readable('ext":"[EMAIL]', false, [
    finding('/text', 0, 7, 'email'),
  ]);
  assert.equal(said(row.parts[0].text), 'ext":"[EMAIL]');
  assert.equal(row.missed, 1);
});
