// `albedo web` marks the page it serves. Without the mark the same files
// show the pairing gate, so a wrong reading puts every user on the wrong
// screen.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/pairing/mode.ts', import.meta.url),
    'utf8',
  ),
);
let copy = 0;
// Each import gets its own URL, so the module evaluates again.
const mode = async () =>
  await import(
    `data:text/javascript;base64,${Buffer.from(`${source}\n// ${copy++}`).toString('base64')}`
  );

test('a page is paired-mode only when a document lacks the gateway mark', async (t) => {
  t.after(() => delete globalThis.document);
  const page = (html) => {
    const mark = html.match(/<meta name="albedo-gateway"[^>]*>/)?.[0];
    const origin = mark?.match(/data-link-origin="([^"]*)"/)?.[1];
    return {
      // The selector the page uses, answered from the served markup.
      querySelector: (selector) =>
        /meta\[name="albedo-gateway"\]/.test(selector) && mark
          ? {
              getAttribute: (name) =>
                name === 'data-link-origin' ? (origin ?? null) : null,
            }
          : null,
    };
  };
  delete globalThis.document;
  assert.equal((await mode()).paired, false, 'no document, as in these tests');
  globalThis.document = page('<head><meta charset="utf-8" /></head>');
  const staticPage = await mode();
  assert.equal(staticPage.paired, true, 'a static host');
  assert.equal(staticPage.gatewayHref('/frame/a'), '/frame/a');
  globalThis.document = page(
    '<head><meta name="albedo-gateway" content="1" /></head>',
  );
  const local = await mode();
  assert.equal(local.paired, false, 'served by albedo web');
  assert.equal(local.gatewayHref('/frame/a'), '/frame/a');
  globalThis.document = page(
    '<head><meta name="albedo-gateway" content="1" data-link-origin="http://100.64.0.8:4317" /></head>',
  );
  const shared = await mode();
  assert.equal(
    shared.gatewayHref('/frame/a'),
    'http://100.64.0.8:4317/frame/a',
  );
});
