// A stalled chat must not hold reads from the rest of the workspace.
import assert from 'node:assert/strict';
import test from 'node:test';
import {
  apiFetch,
  createApiHome,
  installApiTransport,
  prioritizeHistory,
} from '../../../src/lib/api/transport.ts';

test('paired history goes first without delaying writes or sending cancelled reads', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  assert.equal(prioritizeHistory(), undefined, 'gateway');
  const sent = [];
  installApiTransport({
    async fetch(path) {
      sent.push(path);
    },
  });
  const release = prioritizeHistory();
  const stop = new AbortController();
  const models = apiFetch('/api/models');
  const stale = apiFetch('/api/auth', { signal: stop.signal });
  stop.abort();
  const history = '/sessions/s/history';
  const content = `${history}/content?entries=1`;
  await apiFetch(`/api${history}?limit=6`);
  await apiFetch(`/api${content}`);
  await apiFetch('/api/sessions/s/interrupt', { method: 'POST' });
  assert.deepEqual(sent, [
    `${history}?limit=6`,
    content,
    '/sessions/s/interrupt',
  ]);
  release();
  await assert.rejects(stale, { name: 'AbortError' });
  await models;
  assert.equal(sent.at(-1), '/models');
  assert.ok(!sent.includes('/auth'));

  prioritizeHistory();
  const other = apiFetch('/api/settings/ui');
  t.mock.timers.tick(400);
  prioritizeHistory();
  release(); // The previous chat unmounted after the next opened.
  await Promise.resolve();
  assert.equal(sent.at(-1), '/models');
  t.mock.timers.tick(100);
  await other;
  assert.equal(sent.at(-1), '/settings/ui');
});

test('history on one machine does not hold reads on another', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const sent = [];
  const home = (name) =>
    createApiHome({
      async fetch(path) {
        sent.push(name + path);
      },
    });
  const [desk, laptop] = [home('desk'), home('laptop')];
  const release = desk.prioritizeHistory();
  const waiting = desk.apiFetch('/api/models');
  await laptop.apiFetch('/api/models');
  assert.deepEqual(sent, ['laptop/models']);
  release();
  await waiting;
  assert.equal(sent.at(-1), 'desk/models');
});
