// The global extension page has no session to borrow an inventory from: its
// rows come from `GET /settings/extensions`. A reply missing that
// inventory is malformed, and a failed read surfaces, rather than showing an
// empty list that a daemon E2E, which never sees the client's reading of the
// reply, would not notice.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { setImmediate as settle } from 'node:timers/promises';
import { compileModule } from 'svelte/compiler';
import { notifyApiConnected } from '../../../src/lib/api/transport.ts';

const typeless = async (path) =>
  stripTypeScriptTypes(
    (await readFile(new URL(path, import.meta.url), 'utf8')).replace(
      /^import type .*;\n/gm,
      '',
    ),
    { mode: 'transform' },
  );
const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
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
const sessionsURL = moduleURL(
  (await typeless('../../../src/lib/api/sessions.ts'))
    .replace("'./client'", JSON.stringify(clientURL))
    .replace(
      "'./session-filter'",
      JSON.stringify(
        import.meta.resolve('../../../src/lib/api/session-filter.ts'),
      ),
    ),
);
const extensionsURL = moduleURL(
  (await typeless('../../../src/lib/api/extensions.ts'))
    .replace("'./client'", JSON.stringify(clientURL))
    .replace("'./sessions'", JSON.stringify(sessionsURL))
    .replace(
      "'./transport'",
      JSON.stringify(import.meta.resolve('../../../src/lib/api/transport.ts')),
    ),
);
const apiURL = moduleURL(
  `export * from ${JSON.stringify(clientURL)};\nexport * from ${JSON.stringify(sessionsURL)};\nexport * from ${JSON.stringify(extensionsURL)};`,
);
const api = await import(apiURL);

const inventoryItem = {
  id: 'work',
  description: 'track work',
  requires: [],
  enabled: true,
  quarantined: false,
  diagnostic: null,
};

function response(body, { ok = true, status = 200 } = {}) {
  return {
    ok,
    status,
    statusText: ok ? 'OK' : 'Bad Request',
    headers: { get: (name) => (name === 'etag' ? '"settings-1"' : null) },
    json: async () => body,
  };
}

/** Routes the global choices reads; `settings` answers the inventory read. */
function stub(t, settings) {
  const asked = [];
  t.after(() => delete globalThis.fetch);
  globalThis.fetch = async (url) => {
    const address = String(url);
    asked.push(address);
    if (address.startsWith('/api/settings/extensions'))
      return typeof settings === 'function' ? settings() : response(settings);
    if (address.startsWith('/api/sessions?'))
      return response({ items: [], next: null });
    return response({});
  };
  return asked;
}

test('global choices come from the settings inventory when no session exists', async (t) => {
  const asked = stub(t, { defaults: {}, inventory: [inventoryItem] });
  const choices = await api.extensionChoices();
  assert.deepEqual(
    choices.candidates.map((candidate) => candidate.id),
    ['work'],
  );
  assert.equal(choices.candidates[0].global_preference, true);
  assert.equal(choices.candidates[0].effective_enabled, true);
  assert.equal(choices.globalETag, '"settings-1"');
  assert.ok(
    asked.some((address) => address === '/api/settings/extensions'),
    `expected the inventory read, saw ${JSON.stringify(asked)}`,
  );
});

test('a reply without a list of extensions is malformed, not an empty list', async (t) => {
  for (const reply of [{ defaults: {} }, { defaults: {}, inventory: 'work' }]) {
    stub(t, reply);
    await assert.rejects(
      () => api.extensionChoices(),
      /malformed.*extension inventory/i,
    );
  }
});

test('a failed inventory read surfaces its status', async (t) => {
  stub(t, () =>
    response(
      { code: 'bad_request', detail: 'bad request' },
      { ok: false, status: 400 },
    ),
  );
  await assert.rejects(
    () => api.extensionChoices(),
    (error) => error instanceof api.ApiError && error.status === 400,
  );
});

test('service selection follows global saves and ignores late reads from a previous connection', async (t) => {
  const compiled = compileModule(
    await typeless('../../../src/lib/runtime/services.svelte.ts'),
    {
      filename: 'services.svelte.js',
      generate: 'client',
    },
  ).js.code;
  const module = compiled.replace(
    /from (['"])(.*?)\1/g,
    (_, _quote, path) =>
      'from ' +
      JSON.stringify(
        path === '../api'
          ? apiURL
          : import.meta.resolve(
              path === '../api/transport'
                ? '../../../src/lib/api/transport.ts'
                : path,
            ),
      ),
  );
  const { serviceEnabled, watchServices } = await import(
    `data:text/javascript;base64,${Buffer.from(module).toString('base64')}`
  );
  globalThis.document = new EventTarget();
  const late = Promise.withResolvers();
  const replies = [
    response({ inventory: [inventoryItem] }),
    response({ resource: { etag: '"settings-2"' } }),
    late.promise,
    response({ inventory: [{ ...inventoryItem, quarantined: true }] }),
  ];
  const requests = stub(t, () => replies.shift());
  const stop = watchServices();
  t.after(() => {
    stop();
    delete globalThis.document;
  });
  await settle();
  assert.equal(serviceEnabled('work'), true);
  assert.equal(serviceEnabled('browser'), undefined);
  await api.selectExtensions(
    undefined,
    'global',
    { work: false },
    '"settings-1"',
  );
  assert.equal(requests.length, 3);
  notifyApiConnected();
  assert.equal(serviceEnabled('work'), undefined);
  await settle();
  assert.equal(serviceEnabled('work'), false);
  late.resolve(response({ inventory: [inventoryItem] }));
  await settle();
  assert.equal(serviceEnabled('work'), false);
});
