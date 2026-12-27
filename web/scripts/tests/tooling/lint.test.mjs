import assert from 'node:assert/strict';
import test from 'node:test';
import {
  findCatalogueFanOut,
  findExplicitAny,
  lintSource,
} from '../../lint.mjs';

test('rejects explicit any in TypeScript sources, including generics and assertions', () => {
  const source = [
    'export function read(value: any): Record<string, any> {',
    '  return value as any;',
    '}',
  ].join('\n');

  assert.deepEqual(findExplicitAny('lib/example.ts', source), [1, 1, 2]);
  const errors = lintSource('lib/example.ts', source);
  assert.equal(errors.length, 3);
  assert.match(errors[0], /^src\/lib\/example\.ts:1: /);
  assert.match(errors[2], /^src\/lib\/example\.ts:2: /);
});

test('rejects explicit any in Svelte components across module, instance, and template scripts', () => {
  const source = [
    '<script module lang="ts">',
    '  export type Bag = Record<string, any>;',
    '</script>',
    '<script lang="ts">',
    '  let { value }: { value: any } = $props();',
    '  const raw = value as any;',
    '</script>',
    '<p>{(raw as any).label}</p>',
  ].join('\n');

  assert.deepEqual(findExplicitAny('lib/Example.svelte', source), [2, 5, 6, 8]);
  assert.equal(lintSource('lib/Example.svelte', source).length, 4);
});

test('allows unknown, double assertions, non-null assertions, comments, strings, and generated declarations', () => {
  const tsSource = [
    '// any in a comment is fine',
    "const label = 'any';",
    'export function cast(value: unknown, map: Record<string, unknown>) {',
    '  const x = map.item!;',
    '  return (value as unknown as string) ?? String(x);',
    '}',
  ].join('\n');
  assert.deepEqual(lintSource('lib/clean.ts', tsSource), []);

  const svelteSource = [
    '<script lang="ts">',
    '  // any in comment',
    "  const text = 'any';",
    '  let { item }: { item: Record<string, unknown> } = $props();',
    '  const label = (item as unknown as { label?: string }).label!;',
    '</script>',
    '<p>{text} {label}</p>',
  ].join('\n');
  assert.deepEqual(lintSource('lib/Clean.svelte', svelteSource), []);

  assert.deepEqual(
    lintSource('lib/api.gen.d.ts', 'export type Generated = any;\n'),
    [],
  );
});

test('rejects reading a model catalogue per profile outside eachCatalogue', () => {
  const component = (body) =>
    `<script lang="ts">\n  import { models as read, providerModels } from './api';\n  ${body}\n</script>`;
  for (const body of [
    'await Promise.all(found.map((p) => read(p.id)));',
    'const waits = found.map((p) => read(p.id).catch(() => []));',
    'await Promise.allSettled(found.map(read));',
    'for (const p of found) all.push(await read(p.id));',
    'found.forEach((p) => void providerModels(p.id));',
  ]) {
    assert.deepEqual(
      findCatalogueFanOut('lib/Example.svelte', component(body)),
      [3],
      body,
    );
  }
  const module =
    "import { models } from './api';\nexport const all = (ids: string[]) =>\n  Promise.all(ids.map((id) => models(id)));\n";
  assert.deepEqual(findCatalogueFanOut('lib/example.ts', module), [3]);
  assert.match(lintSource('lib/example.ts', module)[0], /eachCatalogue/);

  assert.deepEqual(
    findCatalogueFanOut(
      'lib/One.svelte',
      component(
        'Promise.all([read(profile), profiles()]).then(([models]) => models.map((m) => m.id));',
      ),
    ),
    [],
  );
});
