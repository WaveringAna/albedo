// `parseDiff` and `quoteLines` feed review note quoting directly from trace diffs
// (which can be headerless or full git diffs, multi-hunk, and end with or without
// a trailing newline). Checking them in Node catches parser/numbering regressions
// without launching a daemon.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;

const stub = (exports) =>
  moduleURL(
    Object.entries(exports)
      .map(([name, value]) => `export const ${name} = ${value};`)
      .join('\n'),
  );

const reviewSource = stripTypeScriptTypes(
  (
    await readFile(
      new URL('../../../src/lib/transcript/review.ts', import.meta.url),
      'utf8',
    )
  ).replace(/^import type .*;\n/gm, ''),
  { mode: 'transform' },
)
  .replace(
    /from '@pierre\/diffs'/,
    `from ${JSON.stringify(import.meta.resolve('@pierre/diffs'))}`,
  )
  .replace(
    /from '\.\.\/api'/,
    `from ${JSON.stringify(stub({ readHistory: '() => { throw new Error("unused"); }' }))}`,
  )
  .replace(
    /from '\.\.\/workspace\/content'/,
    `from ${JSON.stringify(stub({ hydrateAll: '() => { throw new Error("unused"); }' }))}`,
  );
const reviewURL = moduleURL(reviewSource);
const { parseDiff } = await import(reviewURL);

const anchorsSource = stripTypeScriptTypes(
  (
    await readFile(
      new URL('../../../src/lib/sessions/anchors.ts', import.meta.url),
      'utf8',
    )
  ).replace(/^import type .*;\n/gm, ''),
  { mode: 'transform' },
)
  .replace(
    /from '\.\.\/runtime\/artifacts\.svelte'/,
    `from ${JSON.stringify(stub({ pageHosts: 'new Map()' }))}`,
  )
  .replace(
    /from '\.\.\/board\/board\.svelte'/,
    `from ${JSON.stringify(stub({ slotOf: '() => null' }))}`,
  )
  .replace(
    /from '\.\.\/ui\/quote'/,
    `from ${JSON.stringify(
      stub({
        locate: '() => null',
        quoteAt: '() => ({ prefix: "", quote: "", suffix: "" })',
        tidy: '(text) => text',
      }),
    )}`,
  )
  .replace(
    /from '\.\.\/transcript\/review'/,
    `from ${JSON.stringify(reviewURL)}`,
  )
  .replace(
    /from '\.\.\/runtime\/tie\.svelte'/,
    `from ${JSON.stringify(stub({ selection: '{ current: null }' }))}`,
  );
const { quoteLines } = await import(moduleURL(anchorsSource));

test('full git diffs and multi-hunk diffs preserve hunk contexts and line numbers', () => {
  const diff = [
    'diff --git a/src/example.ts b/src/example.ts',
    'index 1234567..89abcdef 100644',
    '--- a/src/example.ts',
    '+++ b/src/example.ts',
    '@@ -1,3 +1,4 @@ export function first() {',
    ' const a = 1;',
    '-const b = 2;',
    '+const b = 3;',
    '+const c = 4;',
    ' return a + b;',
    '@@ -20,2 +21,3 @@   export function second()  ',
    ' const x = 10;',
    '+const y = 20;',
    ' const z = 30;',
    '',
  ].join('\n');

  assert.deepEqual(parseDiff(diff), [
    { kind: 'hunk', text: 'export function first() {' },
    { kind: 'context', text: 'const a = 1;', old: 1, new: 1 },
    { kind: 'remove', text: 'const b = 2;', old: 2, new: null },
    { kind: 'add', text: 'const b = 3;', old: null, new: 2 },
    { kind: 'add', text: 'const c = 4;', old: null, new: 3 },
    { kind: 'context', text: 'return a + b;', old: 3, new: 4 },
    { kind: 'hunk', text: 'export function second()' },
    { kind: 'context', text: 'const x = 10;', old: 20, new: 21 },
    { kind: 'add', text: 'const y = 20;', old: null, new: 22 },
    { kind: 'context', text: 'const z = 30;', old: 21, new: 23 },
  ]);

  assert.equal(
    quoteLines(diff, 'additions', 2, 4),
    '+const b = 3;\n+const c = 4;\n return a + b;',
  );
  assert.equal(
    quoteLines(diff, 'deletions', 1, 2),
    ' const a = 1;\n-const b = 2;',
  );
  assert.equal(
    quoteLines(diff, 'additions', 21, 22),
    ' const x = 10;\n+const y = 20;',
  );
});

test('headerless diffs parse all hunks including deleted markdown rules', () => {
  const diff = [
    '@@ -1,3 +1,3 @@ section',
    ' intro',
    '----',
    '+--+',
    ' outro',
    '@@ -10 +9 @@',
    '-old',
    '+new',
    '',
  ].join('\n');

  assert.deepEqual(parseDiff(diff), [
    { kind: 'hunk', text: 'section' },
    { kind: 'context', text: 'intro', old: 1, new: 1 },
    { kind: 'remove', text: '---', old: 2, new: null },
    { kind: 'add', text: '--+', old: null, new: 2 },
    { kind: 'context', text: 'outro', old: 3, new: 3 },
    { kind: 'hunk', text: '' },
    { kind: 'remove', text: 'old', old: 10, new: null },
    { kind: 'add', text: 'new', old: null, new: 9 },
  ]);
  assert.equal(quoteLines(diff, 'deletions', 2, 2), '----');
  assert.equal(quoteLines(diff, 'additions', 9, 9), '+new');
});

test('trailing newlines, real blank context lines, and no-newline markers match diff semantics', () => {
  const noNewline = [
    '--- a/note.txt',
    '+++ b/note.txt',
    '@@ -1,2 +1,2 @@',
    ' first',
    '-old end',
    '\\ No newline at end of file',
    '+new end',
    '\\ No newline at end of file',
    '',
  ].join('\n');

  assert.deepEqual(parseDiff(noNewline), [
    { kind: 'hunk', text: '' },
    { kind: 'context', text: 'first', old: 1, new: 1 },
    { kind: 'remove', text: 'old end', old: 2, new: null },
    { kind: 'add', text: 'new end', old: null, new: 2 },
  ]);
  assert.equal(quoteLines(noNewline, 'deletions', 2, 2), '-old end');
  assert.equal(quoteLines(noNewline, 'additions', 2, 2), '+new end');

  const trailingBlankContext = [
    '@@ -1,2 +1,2 @@',
    '-before',
    '+after',
    ' ',
    '\\ No newline at end of file',
  ].join('\n');

  assert.deepEqual(parseDiff(trailingBlankContext), [
    { kind: 'hunk', text: '' },
    { kind: 'remove', text: 'before', old: 1, new: null },
    { kind: 'add', text: 'after', old: null, new: 1 },
    { kind: 'context', text: '', old: 2, new: 2 },
  ]);
  assert.equal(
    quoteLines(trailingBlankContext, 'additions', 1, 2),
    '+after\n ',
  );
});

test('patch line ordering is preserved instead of realigning similar deletions and additions', () => {
  const diff = ['@@ -1 +1,2 @@', '-alpha', '+beta', '+alpha', ''].join('\n');
  assert.deepEqual(parseDiff(diff), [
    { kind: 'hunk', text: '' },
    { kind: 'remove', text: 'alpha', old: 1, new: null },
    { kind: 'add', text: 'beta', old: null, new: 1 },
    { kind: 'add', text: 'alpha', old: null, new: 2 },
  ]);
});

test('empty and header-only diffs produce no rows or quotes', () => {
  assert.deepEqual(parseDiff(''), []);
  assert.deepEqual(
    parseDiff(
      'diff --git a/a b/b\nsimilarity index 100%\nrename from a\nrename to b\n',
    ),
    [],
  );
  assert.equal(quoteLines('', 'additions', 1, 5), '');
});

test('generated multi-hunk diffs match a direct unified diff reference', () => {
  const textLine = fc.constantFrom('', 'alpha', 'beta', '---', '+++', '@@');
  const stepGen = fc.record({
    contextBefore: fc.array(textLine, { maxLength: 2 }),
    removals: fc.array(textLine, { maxLength: 3 }),
    additions: fc.array(textLine, { maxLength: 3 }),
  });
  const hunkGen = fc.record({
    contextText: fc.constantFrom('', 'fn one()', '  fn two()  '),
    steps: fc.array(stepGen, { minLength: 1, maxLength: 3 }),
    trailingContext: fc.array(textLine, { maxLength: 2 }),
    noNewlineOld: fc.boolean(),
    noNewlineNew: fc.boolean(),
  });
  const diffGen = fc.record({
    header: fc.constantFrom('none', 'unified', 'git'),
    trailingNewline: fc.boolean(),
    hunks: fc.array(hunkGen, { minLength: 1, maxLength: 3 }),
  });

  check(
    fc.property(diffGen, ({ header, trailingNewline, hunks }) => {
      const rawLines = [];
      if (header === 'git') {
        rawLines.push(
          'diff --git a/src/file.ts b/src/file.ts',
          'index 1111111..2222222 100644',
        );
      }
      if (header !== 'none') {
        rawLines.push('--- a/src/file.ts', '+++ b/src/file.ts');
      }

      const expected = [];
      let oldCursor = 1;
      let newCursor = 1;
      for (const [hunkIndex, hunk] of hunks.entries()) {
        const startOld = oldCursor;
        const startNew = newCursor;
        const body = [];
        const rows = [];
        let oldCount = 0;
        let newCount = 0;
        let lastKind = null;
        let lastDelIdx = -1;
        let lastAddIdx = -1;

        const pushContext = (lines) => {
          for (const text of lines) {
            body.push(` ${text}`);
            rows.push({
              kind: 'context',
              text,
              old: startOld + oldCount,
              new: startNew + newCount,
            });
            oldCount++;
            newCount++;
            lastKind = 'context';
          }
        };

        for (const [stepIndex, step] of hunk.steps.entries()) {
          // Separate adjacent change blocks with at least one context line,
          // matching real unified diff hunks where deletions precede additions.
          const contextLines =
            stepIndex > 0 && step.contextBefore.length === 0
              ? ['sep']
              : step.contextBefore;
          pushContext(contextLines);
          for (const text of step.removals) {
            body.push(`-${text}`);
            lastDelIdx = body.length - 1;
            rows.push({
              kind: 'remove',
              text,
              old: startOld + oldCount,
              new: null,
            });
            oldCount++;
            lastKind = 'remove';
          }
          for (const text of step.additions) {
            body.push(`+${text}`);
            lastAddIdx = body.length - 1;
            rows.push({
              kind: 'add',
              text,
              old: null,
              new: startNew + newCount,
            });
            newCount++;
            lastKind = 'add';
          }
        }
        pushContext(hunk.trailingContext);
        if (oldCount === 0 && newCount === 0) {
          pushContext(['keep']);
        }
        if (hunkIndex === hunks.length - 1) {
          if (
            lastKind === 'context' &&
            (hunk.noNewlineOld || hunk.noNewlineNew)
          ) {
            body.push('\\ No newline at end of file');
          } else {
            if (hunk.noNewlineOld && lastDelIdx >= 0) {
              body.splice(lastDelIdx + 1, 0, '\\ No newline at end of file');
            }
            if (hunk.noNewlineNew && lastAddIdx >= 0) {
              const offset =
                hunk.noNewlineOld && lastDelIdx >= 0 && lastDelIdx < lastAddIdx
                  ? 1
                  : 0;
              body.splice(
                lastAddIdx + 1 + offset,
                0,
                '\\ No newline at end of file',
              );
            }
          }
        }
        const ctx = hunk.contextText ? ` ${hunk.contextText}` : '';
        rawLines.push(
          `@@ -${oldCount === 0 ? 0 : startOld},${oldCount} +${newCount === 0 ? 0 : startNew},${newCount} @@${ctx}`,
          ...body,
        );
        expected.push({ kind: 'hunk', text: hunk.contextText.trim() }, ...rows);
        oldCursor = startOld + oldCount + 5;
        newCursor = startNew + newCount + 5;
      }

      const diffText = rawLines.join('\n') + (trailingNewline ? '\n' : '');
      const actual = parseDiff(diffText);
      assert.deepEqual(actual, expected);

      const expectedAddQuote = expected
        .filter(
          (r) =>
            r.kind !== 'hunk' &&
            r.new !== null &&
            r.new >= 1 &&
            r.new <= newCursor,
        )
        .map((r) => (r.kind === 'add' ? '+' : ' ') + r.text)
        .join('\n');
      assert.equal(
        quoteLines(diffText, 'additions', 1, newCursor),
        expectedAddQuote,
      );

      const expectedDelQuote = expected
        .filter(
          (r) =>
            r.kind !== 'hunk' &&
            r.old !== null &&
            r.old >= 1 &&
            r.old <= oldCursor,
        )
        .map((r) => (r.kind === 'remove' ? '-' : ' ') + r.text)
        .join('\n');
      assert.equal(
        quoteLines(diffText, 'deletions', 1, oldCursor),
        expectedDelQuote,
      );
    }),
    200,
  );
});
