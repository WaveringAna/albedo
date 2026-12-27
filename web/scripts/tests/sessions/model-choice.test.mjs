// Which saved choices also become the default for new sessions: the real lane,
// compiled with only its HTTP calls and the session list stubbed.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const strip = async (file) =>
  stripTypeScriptTypes(
    await readFile(
      new URL(`../../../src/lib/${file}`, import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  );
const imports = new Map([
  ['../api/transport', moduleURL(await strip('api/transport.ts'))],
  [
    '../api',
    moduleURL(`
      export class ApiError extends Error {}
      export const configureSession = (...args) => globalThis.lane.configure(...args);
      export const saveDefaultModel = (...args) => globalThis.lane.saveDefault(...args);
    `),
  ],
  [
    './sessions.svelte',
    moduleURL('export const sessions = { applyConfiguration() {} };'),
  ],
  [
    '../chat/model-choice-queue',
    moduleURL(await strip('chat/model-choice-queue.ts')),
  ],
]);
const { acquireModelChoice } = await import(
  moduleURL(
    compileModule(await strip('sessions/model-choice-state.svelte.ts'), {
      filename: 'model-choice-state.svelte.js',
      generate: 'client',
    }).js.code.replace(
      /from (['"])(.*?)\1/g,
      (_, _quote, path) =>
        `from ${JSON.stringify(imports.get(path) ?? import.meta.resolve(path))}`,
    ),
  )
);

const settle = () => new Promise((resolve) => setImmediate(resolve));
const choice = (model, effort = 'inherit') => ({
  provider_profile: 'work',
  model,
  effort,
});

function lane(t, id, busy, saveDefault = async () => {}) {
  const saves = [];
  globalThis.lane = {
    configure: async () => ({ etag: '"next"' }),
    saveDefault: (...args) => {
      saves.push(args);
      return saveDefault();
    },
  };
  const binding = acquireModelChoice(id, busy);
  t.after(() => binding.release());
  return { binding, saves };
}

test('a picked model becomes the default and a picked level does not', async (t) => {
  const { binding, saves } = lane(t, 'a', false);
  binding.choose(choice('opus', 'high'), '"seen"', false, false);
  await settle();
  assert.deepEqual(saves, []);
  binding.choose(choice('sonnet'), '"seen"', false, true);
  await settle();
  assert.deepEqual(saves, [['work', 'sonnet', '']]);
});

test('a level picked while a model waits keeps that model as the default', async (t) => {
  const peer = 'b'.repeat(64);
  const { binding, saves } = lane(t, `${peer}~b`, true);
  binding.choose(choice('sonnet'), '"seen"', false, true);
  binding.choose(choice('sonnet', 'high'), '"seen"', false, false);
  await settle();
  assert.deepEqual(saves, []);
  binding.observe(false);
  await settle();
  assert.deepEqual(saves, [['work', 'sonnet', peer]]);
});

test('a default that did not save is reported on the applied choice', async (t) => {
  const { binding } = lane(t, 'c', false, async () => {
    throw new Error('new sessions keep their old model');
  });
  binding.choose(choice('sonnet'), '"seen"', false, true);
  await settle();
  assert.equal(binding.lane.queue.pending, null);
  assert.match(binding.lane.queue.problem, /new sessions keep their old model/);
});
