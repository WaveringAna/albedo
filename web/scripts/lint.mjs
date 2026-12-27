import { readdir, readFile } from 'node:fs/promises';
import { join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parse as parseSvelte } from 'svelte/compiler';
import ts from 'typescript';

// Mistakes this client has made, each with what to do instead.
const rules = [
  {
    pattern: /crypto\.randomUUID/,
    why: 'crypto.randomUUID only exists in secure contexts (https or localhost); use uuidv7 from api.ts',
  },
  {
    pattern: /svelte-flow__node\s*>\s*\.window-slot/,
    why: 'where a window sits is board.placeOf, on its slot as data-place; do not read it off its ancestors',
  },
  {
    pattern:
      /\{@html\b|\.(inner|outer)HTML\s*=|insertAdjacentHTML|document\.write/,
    why: 'transcripts carry text tools fetched; HTML reaches the page only through markdown.ts, which renders it with Words and keeps raw HTML out',
  },
];

// File-level invariants: a component that anchors a popover above or below a
// button must clamp it with fit/fitted from popover.ts so it is never cut off
// by a dialog, window body, or viewport edge.
const fileRules = [
  {
    test: (text) => /<[a-z][^>]*\s(?:autofocus\b|\{autofocus\})/.test(text),
    why: 'autofocus does not take inside a flow node or a mounted window; focus with an attachment',
  },
  {
    test: (text) =>
      /(?:top|bottom):\s*calc\(100%\s*\+/.test(text) &&
      !/\b(?:fit|fitted)\b/.test(text),
    why: 'anchored popovers (top/bottom: calc(100% + ...)) must use fit or fitted from popover.ts so they stay inside their clipping container and viewport',
  },
];

const EXPLICIT_ANY_WHY =
  'do not use explicit any; narrow unknown or declare the actual type';

function lineAt(text, offset) {
  let line = 1;
  for (let i = 0; i < offset && i < text.length; i++) {
    if (text.charCodeAt(i) === 10) line++;
  }
  return line;
}

/** 1-based line numbers of every explicit `any` type node in a `.ts` or `.svelte` file. */
export function findExplicitAny(filename, text) {
  if (filename.endsWith('.gen.d.ts')) return [];
  if (filename.endsWith('.ts')) {
    const sourceFile = ts.createSourceFile(
      filename,
      text,
      ts.ScriptTarget.Latest,
      true,
    );
    const lines = [];
    const visit = (node) => {
      if (node.kind === ts.SyntaxKind.AnyKeyword) {
        lines.push(
          sourceFile.getLineAndCharacterOfPosition(node.getStart(sourceFile))
            .line + 1,
        );
      }
      ts.forEachChild(node, visit);
    };
    visit(sourceFile);
    return lines;
  }
  if (filename.endsWith('.svelte')) {
    const ast = parseSvelte(text, { modern: true });
    const offsets = [];
    const walk = (node) => {
      if (!node || typeof node !== 'object') return;
      if (Array.isArray(node)) {
        for (const item of node) walk(item);
        return;
      }
      if (node.type === 'TSAnyKeyword' && typeof node.start === 'number') {
        offsets.push(node.start);
      }
      for (const value of Object.values(node)) walk(value);
    };
    walk(ast);
    offsets.sort((a, b) => a - b);
    return offsets.map((offset) => lineAt(text, offset));
  }
  return [];
}

const CATALOGUE_WHY =
  'one dead provider endpoint holds back a loop over models(); read every profile through eachCatalogue()';
const LOOPS = new Set([
  'ForStatement',
  'ForInStatement',
  'ForOfStatement',
  'WhileStatement',
  'DoWhileStatement',
  'EachBlock',
]);
const ITERATORS = new Set(['map', 'flatMap', 'forEach', 'reduce', 'from']);
const CATALOGUE_OWNER = 'lib/api/models.ts';

/**
 * Lines that read a model catalogue once per item, in a loop or an array
 * callback. Every reader sharing one wait is how a single unreachable provider
 * emptied the model pickers, so `eachCatalogue` owns the only such loop.
 */
export function findCatalogueFanOut(rel, text) {
  if (rel === CATALOGUE_OWNER || !/\b(models|providerModels)\b/.test(text))
    return [];
  if (!/\.(svelte|ts)$/.test(rel)) return [];
  const prefix = '<script lang="ts">';
  const wrapped = rel.endsWith('.ts') ? `${prefix}${text}</script>` : text;
  const readers = new Set(['models', 'providerModels']);
  const offsets = [];
  const walk = (node, repeated) => {
    if (!node || typeof node !== 'object') return;
    if (Array.isArray(node)) {
      for (const item of node) walk(item, repeated);
      return;
    }
    if (node.type === 'ImportSpecifier' && readers.has(node.imported.name))
      readers.add(node.local.name);
    if (node.type === 'CallExpression') {
      const { callee } = node;
      if (repeated && callee.type === 'Identifier' && readers.has(callee.name))
        offsets.push(node.start);
      const iterates =
        callee.type === 'MemberExpression' &&
        ITERATORS.has(callee.property.name);
      walk(callee, repeated);
      for (const argument of node.arguments) {
        // `profiles.map(models)` hands the reader over without calling it.
        if (
          iterates &&
          argument.type === 'Identifier' &&
          readers.has(argument.name)
        )
          offsets.push(argument.start);
        walk(argument, repeated || iterates);
      }
      return;
    }
    const loops = LOOPS.has(node.type);
    for (const value of Object.values(node)) walk(value, repeated || loops);
  };
  walk(parseSvelte(wrapped, { modern: true }), false);
  return offsets.sort((a, b) => a - b).map((offset) => lineAt(wrapped, offset));
}

/** Lint a single source file (relative to `web/<dir>`) and return diagnostic lines. */
export function lintSource(rel, text, dir = 'src') {
  const errors = [];
  if (rel.endsWith('.gen.d.ts')) return errors;
  const lines = text.split('\n');
  lines.forEach((line, at) => {
    for (const { pattern, why } of rules) {
      if (!pattern.test(line)) continue;
      errors.push(`${dir}/${rel}:${at + 1}: ${why}`);
    }
  });
  for (const { test, why } of fileRules) {
    if (!test(text)) continue;
    errors.push(`${dir}/${rel}: ${why}`);
  }
  for (const line of findExplicitAny(rel, text)) {
    errors.push(`${dir}/${rel}:${line}: ${EXPLICIT_ANY_WHY}`);
  }
  for (const line of findCatalogueFanOut(rel, text)) {
    errors.push(`${dir}/${rel}:${line}: ${CATALOGUE_WHY}`);
  }
  return errors;
}

const root = new URL('../src', import.meta.url).pathname;
// The design guide's examples are components like the client's; its own
// stylesheets draw the guide, so only its .svelte and .ts files are linted.
const guide = new URL('../design', import.meta.url).pathname;

async function* sources(dir, pattern) {
  for (const entry of await readdir(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) yield* sources(path, pattern);
    else if (pattern.test(entry.name) && !entry.name.endsWith('.gen.d.ts'))
      yield path;
  }
}

if (
  process.argv[1] &&
  resolve(process.argv[1]) === fileURLToPath(import.meta.url)
) {
  for (const [dir, base, pattern] of [
    [root, 'src', /\.(svelte|ts|css)$/],
    [guide, 'design', /\.(svelte|ts)$/],
  ]) {
    for await (const path of sources(dir, pattern)) {
      const rel = relative(dir, path);
      const text = await readFile(path, 'utf8');
      for (const message of lintSource(rel, text, base)) {
        console.error(message);
        process.exitCode = 1;
      }
    }
  }
}
