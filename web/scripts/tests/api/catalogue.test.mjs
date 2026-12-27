// One provider that never answers must not hold back the others' models. The
// daemon cannot show this: it answers each profile on its own.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const typeless = async (path) =>
  stripTypeScriptTypes(
    (await readFile(new URL(path, import.meta.url), 'utf8')).replace(
      /^import type .*;\n/gm,
      '',
    ),
    { mode: 'transform' },
  );
const clientURL = moduleURL(
  (await typeless('../../../src/lib/api/client.ts'))
    .replace(
      "'openapi-fetch'",
      JSON.stringify(import.meta.resolve('openapi-fetch')),
    )
    .replace(
      "'./transport'",
      JSON.stringify(import.meta.resolve('../../../src/lib/api/transport.ts')),
    ),
);
const { eachCatalogue } = await import(
  moduleURL(
    (await typeless('../../../src/lib/api/models.ts')).replace(
      "'./client'",
      JSON.stringify(clientURL),
    ),
  )
);

test('each profile settles on its own, whatever another provider does', async (t) => {
  const originalFetch = globalThis.fetch;
  t.after(() => {
    globalThis.fetch = originalFetch;
  });
  let answerSilent;
  globalThis.fetch = async (request) => {
    const url = new URL(request.url ?? request, 'http://localhost');
    const profile = url.searchParams.get('provider_profile');
    assert.equal(url.searchParams.get('initial'), 'true');
    if (profile === 'silent')
      await new Promise((resolve) => (answerSilent = resolve));
    if (profile === 'refused')
      return Response.json(
        { code: 'unavailable', title: 'refused' },
        { status: 503 },
      );
    return Response.json({ items: [{ id: `${profile}-model` }], next: null });
  };

  const settled = [];
  let expected = 2;
  let arrived;
  const arrival = () => new Promise((resolve) => (arrived = resolve));
  let landing = arrival();
  eachCatalogue(
    [{ id: 'silent' }, { id: 'refused' }, { id: 'good' }],
    { sessionId: 'session', initial: true },
    (profile, { items, error }) => {
      settled.push([profile, items.map((model) => model.id), !!error]);
      if (settled.length === expected) arrived();
    },
  );
  await landing;
  assert.deepEqual(settled.toSorted(), [
    ['good', ['good-model'], false],
    ['refused', [], true],
  ]);

  expected = 3;
  landing = arrival();
  answerSilent();
  await landing;
  assert.deepEqual(settled[2], ['silent', ['silent-model'], false]);
});
