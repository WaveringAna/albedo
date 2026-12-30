import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const read = async (path) =>
  stripTypeScriptTypes(
    await readFile(
      new URL(`../../../src/lib/${path}`, import.meta.url),
      'utf8',
    ),
  );
const prefs = moduleURL('export const prefs = { modelNames: "names" };');
const format = moduleURL(await read('ui/format.ts'));
const { modelName, modelNameIndex, proxyProfiles } = await import(
  moduleURL(
    (await read('ui/modelEffort.ts'))
      .replace("'./prefs.svelte'", `'${prefs}'`)
      .replace("'./format'", `'${format}'`),
  )
);
const { prefs: state } = await import(prefs);
const { shortModelId } = await import(format);

const router = 'accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast';
const short = 'deepseek-v4p1-flash-1214-ultrafast';
const withNames = (names, run) => {
  state.modelNames = names;
  try {
    run();
  } finally {
    state.modelNames = 'names';
  }
};

test('a model ID loses its namespace path', () => {
  assert.equal(shortModelId(router), short);
  assert.equal(shortModelId('gpt-5'), 'gpt-5');
});

test('a catalog display name wins over the ID', () => {
  assert.equal(modelName({ id: 'gpt-5', label: 'GPT-5' }), 'GPT-5');
});

test('an ID with no display name shows its last segment in every style', () => {
  withNames('names', () => {
    assert.equal(modelName({ id: router, label: router }), short);
  });
  withNames('lowercase', () => {
    assert.equal(modelName({ id: router, label: router }), short);
  });
  withNames('ids', () => {
    assert.equal(modelName({ id: router, label: 'DeepSeek V4' }), short);
  });
});

test('a short ID another model of the provider shares stays the full ID', () => {
  const routers = { id: 'accounts/fireworks/routers/foo' };
  const models = { id: 'accounts/fireworks/models/foo' };
  const other = { id: 'accounts/fireworks/routers/bar' };
  const provider = [routers, models, other];
  for (const names of ['names', 'lowercase', 'ids']) {
    withNames(names, () => {
      assert.equal(modelName(routers, provider), routers.id);
      assert.equal(modelName(models, provider), models.id);
      assert.equal(modelName(other, provider), 'bar');
    });
  }
  assert.equal(
    modelName({ ...routers, label: 'Foo' }, [routers, models]),
    'Foo',
  );
});

test('indexed names preserve collisions, duplicate IDs and missing defaults', () => {
  const provider = [
    { id: 'a/b', label: 'Bee' },
    { id: 'c/b' },
    { id: 'a/d' },
    { id: 'a/d' },
  ];
  const index = modelNameIndex(provider);
  for (const names of ['names', 'lowercase', 'ids']) {
    withNames(names, () => {
      for (const row of [...provider, { id: 'other/d' }, { id: 'other/e' }])
        assert.equal(modelName(row, index), modelName(row, provider));
    });
  }
});

test('proxy models keep the host profile, including on alternate routes', () => {
  const profiles = proxyProfiles([
    { id: 'lab', extension: 'albedo-proxy', endpoint: 'http://lab/v1/' },
    { id: 'messages', extension: 'anthropic-api', endpoint: 'http://lab' },
    { id: 'chat', extension: 'openai', endpoint: 'http://lab/v1' },
    { id: 'other', extension: 'openai', endpoint: 'http://lab/other' },
    { id: 'default', extension: 'openai' },
  ]);
  assert.deepEqual([...profiles], ['lab', 'messages', 'chat']);
  const rows = [{ id: `nexus/${router}` }, { id: `other/${short}` }];
  const index = modelNameIndex(rows, true);
  assert.equal(modelName(rows[0], index), `nexus/${short}`);
  assert.equal(modelName(rows[1], index), `other/${short}`);
  withNames('ids', () => {
    assert.equal(
      modelName({ ...rows[0], label: 'DeepSeek' }, index),
      `nexus/${short}`,
    );
  });
  assert.equal(
    modelName({ ...rows[0], label: 'DeepSeek' }, index),
    'nexus/DeepSeek',
  );
  withNames('lowercase', () => {
    assert.equal(
      modelName({ ...rows[0], label: 'nexus/DeepSeek' }, index),
      'nexus/deepseek',
    );
  });
  assert.equal(modelName({ id: 'bare' }, index), 'bare');
});

test('two paths on one host profile still need their full ids', () => {
  const rows = [{ id: 'a/models/foo' }, { id: 'a/routers/foo' }];
  const index = modelNameIndex(rows, true);
  for (const row of rows) assert.equal(modelName(row, index), row.id);
});
