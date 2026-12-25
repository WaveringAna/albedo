// A daemon E2E cannot press Back while the browser's key save is in flight,
// and the daemon accepts an OpenRouter account on an Ollama Cloud setup (both
// openai). Compile the real connect steps, stubbing only the API they call.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const apiURL = moduleURL(`
  export const saves = [], listings = [];
  const deferred = (record) => new Promise((resolve, reject) => record.push({ resolve, reject }));
  export function saveKeyAccount(extension, endpoint, key, label) { return deferred(saves); }
  export function providerModels(extension, endpoint) { return new Promise((resolve, reject) => listings.push({ extension, endpoint, resolve, reject })); }
  // An agent enquiry answers script[0] to its PUT, then the next entry to
  // each read, the last one from then on.
  export const enquiries = { script: [], begun: [], reads: 0, cancelled: [] };
  export async function beginAgentEnquiry(profile, extension, agent) { enquiries.begun.push({ profile, extension, agent }); enquiries.reads = 0; return enquiries.script[0]; }
  export async function readAgentEnquiry(profile) { enquiries.reads++; return enquiries.script[Math.min(enquiries.reads, enquiries.script.length - 1)]; }
  export async function cancelAgentEnquiry(profile) { enquiries.cancelled.push(profile); }
`);
const api = await import(apiURL);
const typeless = async (path) =>
  stripTypeScriptTypes(
    (await readFile(new URL(path, import.meta.url), 'utf8')).replace(
      /^import type .*;\n/gm,
      '',
    ),
    { mode: 'transform' },
  );
const providersURL = moduleURL(
  await typeless('../../../src/lib/settings/providers.ts'),
);
const imports = new Map([
  ['../api', apiURL],
  ['./providers', providersURL],
]);
let code = compileModule(
  await typeless('../../../src/lib/settings/connect.svelte.ts'),
  { filename: 'connect.svelte.js', generate: 'client' },
).js.code;
code = code.replace(
  /from (['"])(.*?)\1/g,
  (_, _quote, path) =>
    `from ${JSON.stringify(imports.get(path) ?? import.meta.resolve(path))}`,
);
const { ConnectFlow } = await import(moduleURL(code));
const { connectOptions } = await import(providersURL);

const option = (id) => connectOptions([]).find((item) => item.id === id);
const settled = () => new Promise((resolve) => setImmediate(resolve));
function wizard() {
  api.saves.length = 0;
  api.listings.length = 0;
  let reloads = 0;
  const flow = new ConnectFlow(
    () => ({ profiles: {}, default_profile: null }),
    async () => {
      reloads++;
    },
  );
  return { flow, reloads: () => reloads };
}
async function submitKey(flow, id, key) {
  flow.choose(option(id));
  flow.form.key = key;
  const done = flow.credentials();
  await settled();
  return done;
}

test('a key saved after Back and another choice stays off the provider chosen since', async () => {
  const { flow, reloads } = wizard();
  const openrouter = submitKey(flow, 'openrouter', 'sk-or');
  flow.back();
  flow.choose(option('ollama'));
  api.saves[0].resolve({ id: 'openrouter-key' });
  await openrouter;

  assert.equal(reloads(), 1, 'the saved account is real, so the list shows it');
  assert.equal(flow.step, 'credentials');
  assert.equal(flow.option.id, 'ollama');
  assert.equal(flow.account, null);
  assert.equal(api.listings.length, 0);

  // Ollama Cloud's own key still goes through, to its own models.
  flow.form.key = 'sk-ollama';
  const ollama = flow.credentials();
  await settled();
  api.saves[1].resolve({ id: 'ollama-key' });
  await ollama;
  assert.equal(flow.step, 'model');
  assert.equal(flow.account, 'ollama-key');
  assert.deepEqual(
    api.listings.map(({ endpoint }) => endpoint),
    ['https://ollama.com/v1'],
  );
});

test('a stale save cannot clear the busy state or raise an error on the current attempt', async () => {
  const { flow } = wizard();
  const first = submitKey(flow, 'openrouter', 'sk-or');
  flow.back();
  const second = submitKey(flow, 'ollama', 'sk-ollama');
  api.saves[0].reject(new Error('openrouter refused the key'));
  await first;
  assert.equal(flow.busy, true);
  assert.equal(flow.problem, '');
  api.saves[1].resolve({ id: 'ollama-key' });
  await second;
  assert.equal(flow.busy, false);
  assert.equal(flow.account, 'ollama-key');
});

test('closing the wizard drops a pending save and model listing', async () => {
  const { flow, reloads } = wizard();
  const saving = submitKey(flow, 'openrouter', 'sk-or');
  flow.close();
  api.saves[0].resolve({ id: 'openrouter-key' });
  await saving;
  assert.equal(reloads(), 1);
  assert.equal(flow.account, null);
  assert.equal(api.listings.length, 0);

  const listing = submitKey(flow, 'ollama', 'sk-ollama');
  api.saves[1].resolve({ id: 'ollama-key' });
  await listing;
  flow.close();
  api.listings[0].resolve([
    { id: 'gpt-oss:120b', label: 'gpt-oss', efforts: [] },
  ]);
  await settled();
  assert.equal(flow.list, undefined);
  assert.equal(flow.pick.model, '');
});

test('an agent setup asks for no key and lists no models from the daemon', async () => {
  const { flow } = wizard();
  Object.assign(api.enquiries, { script: [], begun: [], cancelled: [] });
  flow.choose(option('agy'));
  assert.equal(flow.step, 'credentials');
  assert.equal(flow.agent.command, 'agy acp');
  assert.equal(flow.agent.flavor, 'antigravity');

  // A form without a command asks nobody, and stays open on why.
  flow.choose(option('acp'));
  assert.equal(flow.agent.command, '');
  await flow.toModel();
  assert.equal(api.listings.length, 0);
  assert.deepEqual(api.enquiries.begun, []);
  assert.equal(flow.step, 'credentials');
  assert.notEqual(flow.problem, '');
  // Another provider's form starts without the agent's.
  flow.choose(option('openrouter'));
  assert.equal(flow.agent, null);
});

// The page reads a running enquiry again after a pause, which these tests
// do not wait out.
function withoutPauses(run) {
  return async () => {
    const real = globalThis.setTimeout;
    globalThis.setTimeout = (fn) => setImmediate(fn);
    try {
      await run();
    } finally {
      globalThis.setTimeout = real;
    }
  };
}
const enquiry = (state, message = null, models = []) => ({
  profile: 'agy',
  state,
  message,
  models,
});
function agentWizard(script, id = 'agy') {
  const { flow } = wizard();
  Object.assign(api.enquiries, { script, begun: [], reads: 0, cancelled: [] });
  flow.choose(option(id));
  return flow;
}

test(
  'an agent setup lists what its agent answered once the person signed in',
  withoutPauses(async () => {
    const models = [
      { id: 'gemini-4-neon', name: 'Gemini 4 Neon' },
      { id: 'gemini-4-hydrogen', name: 'Gemini 4 Hydrogen' },
    ];
    const flow = agentWizard([
      enquiry('asking'),
      enquiry('signing_in', 'FINISH-zq'),
      enquiry('answered', null, models),
    ]);
    const asked = flow.toModel();
    await settled();
    await settled();
    assert.deepEqual(flow.asking, { message: 'FINISH-zq' });
    await asked;
    assert.equal(flow.asking, null);
    assert.equal(flow.step, 'model');
    assert.deepEqual(flow.agentModels, models);
    assert.equal(flow.pick.model, 'gemini-4-neon');
    assert.deepEqual(api.enquiries.begun, [
      {
        profile: 'agy',
        extension: 'acp',
        agent: {
          command: ['agy', 'acp'],
          environment: {},
          flavor: 'antigravity',
          fallback: null,
        },
      },
    ]);
    assert.deepEqual(api.enquiries.cancelled, []);
  }),
);

test(
  'the omp form asks its own agent',
  withoutPauses(async () => {
    const flow = agentWizard([enquiry('answered')], 'omp');
    await flow.toModel();
    assert.equal(flow.pick.name, 'omp');
    const [asked] = api.enquiries.begun;
    assert.deepEqual(asked.agent.command, ['omp', 'acp']);
    assert.equal(asked.agent.flavor, 'omp');
  }),
);

test(
  'an agent with no model setting leaves its model to be typed',
  withoutPauses(async () => {
    const flow = agentWizard([enquiry('answered')]);
    await flow.toModel();
    assert.equal(flow.step, 'model');
    assert.equal(flow.asking, null);
    assert.deepEqual(flow.agentModels, []);
    assert.equal(flow.pick.model, '');
    // The model step shows a text field whenever no list is known.
    assert.equal(flow.list, null);
  }),
);

test(
  'an agent that could not be asked leaves its form open on why',
  withoutPauses(async () => {
    const flow = agentWizard([enquiry('failed', 'RUN-zq')]);
    await flow.toModel();
    assert.equal(flow.step, 'credentials');
    assert.equal(flow.problem, 'RUN-zq');
    assert.equal(flow.asking, null);
  }),
);

test(
  'leaving gives a running agent enquiry up, and its late answer changes nothing',
  withoutPauses(async () => {
    for (const leave of ['stopAsking', 'back', 'close']) {
      const flow = agentWizard([
        enquiry('signing_in', 'FINISH-zq'),
        enquiry('signing_in', 'FINISH-zq'),
        enquiry('answered', null, [{ id: 'late', name: 'late' }]),
      ]);
      const asked = flow.toModel();
      await settled();
      flow[leave]();
      await asked;
      assert.deepEqual(api.enquiries.cancelled, ['agy'], leave);
      assert.equal(flow.asking, null, leave);
      assert.deepEqual(flow.agentModels, [], leave);
      if (leave !== 'close') assert.notEqual(flow.step, 'model', leave);
    }
  }),
);
