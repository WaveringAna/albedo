// An export outlives its dialog and may be approved only as it was read;
// both rules live in the client's store. Compile the real store and stub
// only its HTTP calls.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test, { mock } from 'node:test';
import { compileModule } from 'svelte/compiler';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const apiURL = moduleURL(`
  export const daemon = { jobs: [], calls: [], approve: null, revision: 1 };
  let next = 0;
  export const uuidv7 = () => 'id-' + ++next;
  const call = (...entry) => daemon.calls.push(entry);
  const find = (id) => daemon.jobs.find((job) => job.id === id);
  export const readExportModel = async () => ({ state: 'ready', bytes_total: 5, bytes_missing: 0, runnable: true });
  export const listExports = async () => daemon.jobs;
  export async function createExport(session, id, scope) {
    call('create', id, scope);
    if (daemon.refuse) { const error = daemon.refuse; daemon.refuse = null; throw error; }
    const job = { id, scope, state: 'running', phase: 'scanning', progress: { done: 0, total: 10 }, revision: 1, categories: [], omissions: [], findings: 0 };
    daemon.jobs.unshift(job);
    return job;
  }
  export const readExport = async ({id}) => ({ job: { ...find(id) }, etag: 'tag-' + find(id).revision });
  export const readExportPreview = async () => ({ items: [{ line: 1, offset: 0, complete: true, text: '{"type":"user","text":"hi"}' }], next: null });
  export const readExportFindings = async () => ({ items: [], next: null });
  export async function approveExport({id}, etag) {
    call('approve', id, etag);
    const job = find(id);
    if (etag !== 'tag-' + job.revision) throw new Error('changed');
    job.state = 'ready'; job.revision++;
    return { ...job };
  }
  export async function cancelExport({id}) { call('cancel', id); find(id).state = 'cancelled'; return find(id); }
  export async function deleteExport({id}) { call('delete', id); daemon.jobs = daemon.jobs.filter((job) => job.id !== id); }
  export const saveExport = async ({id}) => call('save', id);
`);
const { daemon } = await import(apiURL);
const base = new URL('../../../src/lib/sessions/export/', import.meta.url);
const rows = stripTypeScriptTypes(
  await readFile(new URL('export-rows.ts', base), 'utf8'),
  { mode: 'transform' },
);
const code = compileModule(
  stripTypeScriptTypes(
    await readFile(new URL('exports.svelte.ts', base), 'utf8'),
    { mode: 'transform' },
  ),
  { filename: 'exports.svelte.js', generate: 'client' },
).js.code.replace(
  /from (['"])(.*?)\1/g,
  (_, _quote, path) =>
    `from ${JSON.stringify(path === '../../api' ? apiURL : path === './export-rows' ? moduleURL(rows) : import.meta.resolve(path))}`,
);
const { sessionExports, Pace, duration, megabytes } = await import(
  moduleURL(code)
);

const settle = async () => {
  for (let i = 0; i < 20; i++) await Promise.resolve();
};

test('an export finishing out of sight is told, and only the copy read can be approved', async () => {
  mock.timers.enable({ apis: ['setTimeout'] });
  sessionExports.open('s');
  const flow = sessionExports.shown;
  await settle();
  assert.equal(flow.step, 'choose');
  daemon.refuse = new Error('offline');
  await flow.start();
  assert.equal(flow.problem, 'offline');
  await flow.start();
  const [first, again] = daemon.calls.filter(([name]) => name === 'create');
  assert.equal(first[1], again[1], 'a retry replays the same export');
  assert.equal(flow.step, 'running');

  sessionExports.close();
  Object.assign(daemon.jobs[0], { state: 'review', revision: 2 });
  mock.timers.tick(1000);
  await settle();
  assert.equal(sessionExports.told, flow);

  sessionExports.open('s');
  assert.equal(sessionExports.told, null);
  assert.equal(flow.step, 'review');
  await flow.approve();
  assert(!daemon.calls.some(([name]) => name === 'approve'));

  // The copy changed since it was read: approving asks for another look.
  flow.reviewed = true;
  daemon.jobs[0].revision = 3;
  await flow.approve();
  assert.match(flow.problem, /Check it again/);
  assert.equal(flow.reviewed, false);
  assert(!daemon.calls.some(([name]) => name === 'save'));

  flow.reviewed = true;
  await flow.approve();
  assert.equal(flow.step, 'saved');
  assert.equal(daemon.calls.at(-1)[0], 'save');
  mock.timers.reset();
});

test('time left waits for a measured speed and starts again with each phase', () => {
  const pace = new Pace();
  assert.equal(pace.left('downloading', 100, 300, 0), null);
  assert.equal(pace.left('downloading', 150, 300, 1000), null);
  assert.equal(pace.left('downloading', 200, 300, 5000), 5);
  assert.equal(pace.left('scanning', 0, 300, 6000), null);
  assert.equal(duration(3), '5 seconds');
  assert.equal(duration(130), '2 minutes');
  assert.equal(megabytes(400), 1);
});
