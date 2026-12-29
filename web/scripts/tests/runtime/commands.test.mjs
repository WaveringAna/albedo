// Client parsing decides whether prose becomes a billing-sensitive mutation; daemon E2E bypasses that classification.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;

async function strip(name, replacements = []) {
  let code = stripTypeScriptTypes(
    await readFile(
      new URL(`../../../src/lib/${name}`, import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  );
  for (const [specifier, target] of replacements) {
    code = code.replaceAll(`'${specifier}'`, JSON.stringify(target));
  }
  return moduleURL(code);
}

const transportURL = await strip('api/transport.ts');
const formatURL = await strip('ui/format.ts');
const filterURL = await strip('api/session-filter.ts');
const clientURL = await strip('api/client.ts', [
  ['openapi-fetch', import.meta.resolve('openapi-fetch')],
  ['./transport', transportURL],
]);
const sessionsURL = await strip('api/sessions.ts', [
  ['./client', clientURL],
  ['./session-filter', filterURL],
]);
const messagesURL = await strip('api/messages.ts', [
  ['./client', clientURL],
  ['./sessions', sessionsURL],
]);
const settingsURL = await strip('api/settings.ts', [['./client', clientURL]]);
const apiShimURL = moduleURL(`
  import { apiClient, ApiError, sendRaw, unwrap } from ${JSON.stringify(clientURL)};
  import { compactSession as realCompact } from ${JSON.stringify(sessionsURL)};
  import { sendCommand } from ${JSON.stringify(messagesURL)};
  export { apiClient, ApiError, sendCommand, sendRaw, unwrap };
  export { saveDefaultModel } from ${JSON.stringify(settingsURL)};
  export const compactSession = (...args) => (globalThis.compactSession ?? realCompact)(...args);
`);
const commands = await import(
  await strip('runtime/commands.ts', [
    ['../api', apiShimURL],
    ['../api/transport', transportURL],
    ['../ui/format', formatURL],
  ])
);

const fast = { slash_name: '/fast', delivery: 'mutation', arguments: [] };
const modelRead = { slash_name: '/model', delivery: 'read', arguments: [] };
const modelEdit = {
  slash_name: '/model',
  delivery: 'mutation',
  arguments: [{ name: 'model', type: 'string', required: true }],
};

test('autocomplete and a quick slash submission share one lazy catalogue read', async (t) => {
  const first = Promise.withResolvers();
  const fetch = t.mock.method(globalThis, 'fetch', () => first.promise);
  const reply = () =>
    Response.json({
      loaded: {
        revision: 'r',
        commands: [{ ...modelEdit, caller_permissions: ['human'] }],
      },
    });
  let offered = [];
  const errors = [];
  const controller = new AbortController();
  const machine = 'a'.repeat(64);
  const load = commands.commandLoader(
    `${machine}~chat`,
    controller.signal,
    (items) => (offered = items),
    (error) => errors.push(error),
  );
  assert.equal(fetch.mock.callCount(), 0);
  const opening = load(true);
  const submission = load();
  assert.equal(submission, opening);
  first.resolve(reply());
  assert.equal(await submission, true);
  assert.equal(commands.parse(offered, '/model new').rest, 'new');
  assert.equal(await load(), true);
  assert.equal(fetch.mock.callCount(), 1);

  fetch.mock.mockImplementationOnce(() => Promise.reject(new Error('offline')));
  assert.equal(await load(true), false);
  assert.equal(errors.length, 1);
  fetch.mock.mockImplementation(() => Promise.resolve(reply()));
  assert.equal(await load(), true);
  assert.equal(fetch.mock.callCount(), 3);
  for (const call of fetch.mock.calls)
    assert.equal(
      call.arguments[0].split('?')[0],
      `/api/mesh/homes/${machine}/sessions/chat/catalog`,
    );

  const refresh = load(true);
  controller.abort();
  assert.equal(await refresh, false);
  assert.equal(errors.length, 1);
});

test('bare /fast selects the no-argument mutation, but suffixes stay prompts', () => {
  assert.deepEqual(commands.parse([fast], '/fast'), {
    command: fast,
    rest: '',
  });
  for (const line of ['/fast on', '/fast off', '/fast please toggle'])
    assert.equal(commands.parse([fast], line), null);
});

test('a pasted command needs definitions, but a path does not', () => {
  assert.equal(commands.mayBeCommand('  /model new'), true);
  assert.equal(commands.mayBeCommand('/tmp/file'), false);
});

test('/model read and edit parsing remain intact', () => {
  assert.deepEqual(commands.parse([modelRead, modelEdit], '/model'), {
    command: modelRead,
    rest: '',
  });
  const parsed = commands.parse([modelRead, modelEdit], '/model gpt-5');
  assert.deepEqual(parsed, { command: modelEdit, rest: 'gpt-5' });
  assert.deepEqual(commands.form(modelEdit, parsed.rest), { model: 'gpt-5' });
});

test('a choice is typed by its label and sends its value, so default sends null', () => {
  const liveOutput = {
    slash_name: '/live-output',
    delivery: 'mutation',
    arguments: [
      {
        name: 'live_output',
        type: 'choice',
        required: true,
        choices: [
          { value: 'stream', label: 'stream' },
          { value: 'capped', label: 'capped' },
          { value: 'off', label: 'off' },
          { value: null, label: 'default' },
        ],
      },
    ],
  };
  assert.deepEqual(commands.form(liveOutput, 'off'), { live_output: 'off' });
  assert.deepEqual(commands.form(liveOutput, 'default'), { live_output: null });
  assert.deepEqual(commands.form(liveOutput, 'null'), { live_output: null });
  assert.throws(
    () => commands.form(liveOutput, 'fast'),
    /choose one of stream, capped, off, default/,
  );
});

test('declared compaction uses receipt recovery and reports a saved selection on failure', async (t) => {
  const previous = globalThis.compactSession;
  t.after(() => {
    globalThis.compactSession = previous;
  });
  let calls = 0;
  globalThis.compactSession = async (session, strategy) => {
    calls++;
    assert.equal(session, 'session');
    assert.equal(strategy, 'rolling');
    return {
      state: 'failed',
      selection_applied: true,
      failure: { detail: 'summary failed' },
    };
  };
  const command = {
    slash_name: '/compact',
    delivery: 'mutation',
    arguments: [{ name: 'strategy', type: 'text', required: false }],
    operation: {
      operation_id: 'putCompaction',
      method: 'PUT',
      path_template: '/sessions/{session_id}/compactions/{action_id}',
    },
  };
  await assert.rejects(
    commands.invoke('session', command, 'rolling', 'input'),
    /summary failed.*selection was saved/,
  );
  assert.equal(calls, 1);
});

test('typed /model saves the chosen model as the default after the switch', async (t) => {
  const { fetch } = globalThis;
  t.after(() => {
    globalThis.fetch = fetch;
  });
  const steps = [];
  globalThis.fetch = async (request, options) => {
    steps.push([options.method, request, options.headers['if-match']]);
    if (request.endsWith('/settings/providers')) {
      if (options.method === 'GET')
        return Response.json(
          { default_profile: 'work', profiles: { work: { model: 'old' } } },
          { headers: { etag: 'profiles' } },
        );
      assert.equal(JSON.parse(options.body).profiles.work.model, 'gpt-5');
      return Response.json({ resource: { etag: 'new', value: {} } });
    }
    return Response.json({
      id: 'session',
      provider_profile: 'work',
      configuration_etag: 'session',
    });
  };
  const command = {
    ...modelEdit,
    operation: {
      operation_id: 'patchSession',
      method: 'PATCH',
      path_template: '/sessions/{session_id}/configuration',
      path: { session_id: { source: 'session', pointer: '/id' } },
      query: {},
      headers: {
        'If-Match': { source: 'session', pointer: '/configuration_etag' },
      },
      body: { '/model': { source: 'form', pointer: '/model' } },
    },
  };
  for (const machine of ['', 'c'.repeat(64)]) {
    const key = machine ? `${machine}~session` : 'session';
    const base = machine ? `/api/mesh/homes/${machine}` : '/api';
    steps.length = 0;
    await commands.invoke(key, command, 'gpt-5', 'input');
    assert.deepEqual(steps, [
      ['GET', `${base}/sessions/session`, undefined],
      ['PATCH', `${base}/sessions/session/configuration`, 'session'],
      ['GET', `${base}/settings/providers`, undefined],
      ['PATCH', `${base}/settings/providers`, 'profiles'],
    ]);
  }
});
