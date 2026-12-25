// How the form of a setup an external agent runs reads the saved agent and
// writes the change. The daemon validates what is saved; these check what
// the page sends: a command split without a shell, references told from
// literals, and a variable the form dropped removed rather than kept.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  (
    await readFile(
      new URL('../../../src/lib/settings/providers.ts', import.meta.url),
      'utf8',
    )
  ).replace(/^import type .*;\n/gm, ''),
  { mode: 'transform' },
);
const agent = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

const saved = {
  command: ['agy', 'acp', '--label', 'two words'],
  environment: {
    KEY: { source: 'env', value: 'AGY_KEY' },
    TERM: { source: 'literal', value: 'dumb' },
  },
  mode: 'plan',
  flavor: 'antigravity',
  models: ['gemini-4-neon', 'gemini-4-hydrogen'],
  fallback: 'claude',
};

test('a saved agent reads into the form and back unchanged', () => {
  const draft = agent.agentDraft(saved);
  assert.deepEqual(draft, {
    command: "agy acp --label 'two words'",
    flavor: 'antigravity',
    environment: 'KEY=$AGY_KEY\nTERM=dumb',
    fallback: 'claude',
  });
  // The change names neither mode nor models: no field edits what a person
  // wrote of them by hand, and a member a merge patch leaves out is kept.
  const { mode: _mode, models: _models, ...edited } = saved;
  assert.deepEqual(agent.agentChange(draft, saved), edited);
});

test('an emptied field is removed and a dropped variable is cleared', () => {
  const draft = {
    ...agent.agentDraft(saved),
    environment: 'KEY=$AGY_KEY\n\n  PLAIN=a=b $x  ',
    flavor: '',
    fallback: '',
  };
  assert.deepEqual(agent.agentChange(draft, saved), {
    command: saved.command,
    environment: {
      KEY: { source: 'env', value: 'AGY_KEY' },
      TERM: null,
      PLAIN: { source: 'literal', value: 'a=b $x' },
    },
    flavor: null,
    fallback: null,
  });
});

test('a form that names no agent says what is wrong', () => {
  const blank = agent.agentDraft(null);
  assert.equal(typeof agent.agentChange(blank), 'string');
  assert.equal(
    typeof agent.agentChange({ ...blank, command: "agy 'acp" }),
    'string',
  );
  for (const environment of ['KEY', '1KEY=v', '=v', 'A B=v'])
    assert.equal(
      typeof agent.agentChange({ ...blank, command: 'agy', environment }),
      'string',
      environment,
    );
  assert.deepEqual(agent.agentChange({ ...blank, command: 'agy' }), {
    command: ['agy'],
    environment: {},
    flavor: null,
    fallback: null,
  });
});

test('a command splits on spaces outside quotes', () => {
  assert.deepEqual(agent.splitCommand(`/opt/a\\ b/agent --x "two words" ''`), [
    '/opt/a b/agent',
    '--x',
    'two words',
    '',
  ]);
  assert.equal(agent.splitCommand('agy "acp'), null);
  assert.deepEqual(agent.splitCommand('   '), []);
});

test('each known agent has a form that starts it, and its own name in a list', () => {
  const known = agent.knownAgents.map((form) => [
    form.label,
    agent.agentChange(agent.agentDraft(form.agent)),
  ]);
  const change = (flavor, ...command) => ({
    command,
    environment: {},
    flavor,
    fallback: null,
  });
  assert.deepEqual(known, [
    ['Antigravity', change('antigravity', 'agy', 'acp')],
    ['omp', change('omp', 'omp', 'acp')],
  ]);
  assert.equal(agent.agentSummary('omp', 'Opus'), 'omp · Opus');
  assert.equal(
    agent.agentSummary('antigravity', 'Gemini'),
    'Antigravity · Gemini',
  );
  assert.equal(agent.agentSummary(null, 'm'), null);
  assert.equal(agent.agentTitle('agy', 'antigravity'), 'Antigravity');
  assert.equal(agent.agentTitle('work', 'antigravity'), 'work');
  assert.equal(agent.agentTitle('agy', null), 'agy');
});

test('a fallback is another setup no agent runs', () => {
  const profiles = {
    agy: { agent: saved },
    other: { agent: { ...saved, command: ['x'] } },
    claude: { agent: null },
    work: {},
  };
  assert.deepEqual(agent.fallbacksFor(profiles, 'agy'), ['claude', 'work']);
  assert.deepEqual(agent.fallbacksFor(profiles, 'work'), ['claude']);
});
