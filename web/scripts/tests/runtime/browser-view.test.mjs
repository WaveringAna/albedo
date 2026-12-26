// A browser view draws frames the daemon relayed from another process: what a
// frame says, where its bitmap goes, and where a pointer over it lands. None
// of those can be read off a paint, and a wrong one moves the agent's page
// under a person's finger without anything failing.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const view = await import(
  `data:text/javascript;base64,${Buffer.from(
    stripTypeScriptTypes(
      await readFile(
        new URL('../../../src/lib/runtime/browser-view.ts', import.meta.url),
        'utf8',
      ),
      { mode: 'transform' },
    ),
  ).toString('base64')}`
);
const { decodeFrame, letterbox, modifiers, newest, pagePoint, printable } =
  view;

/** One frame as the socket frames it: length, metadata, JPEG. */
function frame(meta, jpeg = [0xff, 0xd8, 0xff, 0xd9]) {
  const json = new TextEncoder().encode(JSON.stringify(meta));
  const bytes = new Uint8Array(4 + json.byteLength + jpeg.length);
  new DataView(bytes.buffer).setUint32(0, json.byteLength, false);
  bytes.set(json, 4);
  bytes.set(jpeg, 4 + json.byteLength);
  return bytes.buffer;
}

const meta = fc.record({
  seq: fc.nat(100000),
  width: fc.integer({ min: 1, max: 2560 }),
  height: fc.integer({ min: 1, max: 2560 }),
  target: fc.string({ minLength: 1, maxLength: 16 }),
});
// A view of any size, a window resized to anything, and a heavy retina one.
const box = fc.record({
  width: fc.integer({ min: 1, max: 4000 }),
  height: fc.integer({ min: 1, max: 4000 }),
});

test('a frame reads back as it was framed, and nothing else does', () => {
  check(
    fc.property(
      meta,
      fc.array(fc.nat(255), { minLength: 1, maxLength: 64 }),
      (said, jpeg) => {
        const read = decodeFrame(frame(said, jpeg));
        assert.ok(read);
        assert.equal(read.meta.seq, said.seq);
        assert.equal(read.meta.width, said.width);
        assert.equal(read.meta.height, said.height);
        assert.equal(read.meta.target, said.target);
        assert.deepEqual(Array.from(read.jpeg), jpeg);
      },
    ),
  );

  const said = { seq: 1, width: 100, height: 80 };
  const good = frame(said);
  const head = new TextEncoder().encode(JSON.stringify(said)).byteLength;
  // Metadata cut short is not a frame. The JPEG bytes are not counted, so a
  // short image is passed on and it is its decoder that refuses it.
  assert.equal(decodeFrame(good.slice(0, 3 + head)), null);
  assert.equal(decodeFrame(new ArrayBuffer(0)), null);
  assert.equal(decodeFrame(new ArrayBuffer(3)), null);
  const empty = new Uint8Array(4 + 2 + 4);
  new DataView(empty.buffer).setUint32(0, 2, false);
  empty.set(new TextEncoder().encode('{}'), 4);
  assert.equal(decodeFrame(empty.buffer), null, 'no size is no frame');
  const huge = new Uint8Array(8);
  new DataView(huge.buffer).setUint32(0, 4096, false);
  assert.equal(decodeFrame(huge.buffer), null, 'a length past the frame');
  const notJson = new Uint8Array(4 + 2 + 1);
  new DataView(notJson.buffer).setUint32(0, 2, false);
  notJson.set(new TextEncoder().encode('{"'), 4);
  assert.equal(decodeFrame(notJson.buffer), null);

  const noJpeg = frame({ seq: 1, width: 10, height: 10 }, []);
  assert.equal(decodeFrame(noJpeg), null, 'metadata with nothing to draw');
});

test('a frame keeps its shape, centred, inside a box of any size', () => {
  check(
    fc.property(meta, box, (said, area) => {
      const place = letterbox(said, area);
      assert.ok(place);
      // Whole, and as wide as it can be: the letterbox never crops or stretches.
      assert.ok(place.width <= area.width + 1e-9);
      assert.ok(place.height <= area.height + 1e-9);
      assert.ok(
        Math.abs(place.width - area.width) < 1e-9 ||
          Math.abs(place.height - area.height) < 1e-9,
        'one side of the box is used up',
      );
      assert.ok(
        Math.abs(place.width / place.height - said.width / said.height) < 1e-6,
      );
      assert.ok(place.left >= -1e-9 && place.top >= -1e-9);
      // Centred: the bars on either side are the same.
      assert.ok(Math.abs(place.left - (area.width - place.width) / 2) < 1e-9);
      assert.ok(Math.abs(place.top - (area.height - place.height) / 2) < 1e-9);
    }),
  );

  assert.equal(
    letterbox({ width: 0, height: 10 }, { width: 10, height: 10 }),
    null,
  );
  assert.equal(
    letterbox({ width: 10, height: 10 }, { width: 10, height: 0 }),
    null,
  );
});

test('a point past the letterbox lands on the nearest edge of the page', () => {
  check(
    fc.property(
      meta,
      box,
      fc.double({ min: -400, max: 4400, noNaN: true }),
      fc.double({ min: -400, max: 4400, noNaN: true }),
      (said, area, x, y) => {
        const place = letterbox(said, area);
        assert.ok(place);
        const at = pagePoint(x, y, place);
        assert.ok(at.x >= 0 && at.x <= said.width);
        assert.ok(at.y >= 0 && at.y <= said.height);
        // The page's own corners map to its own corners, however it is drawn.
        assert.deepEqual(pagePoint(place.left, place.top, place), {
          x: 0,
          y: 0,
        });
        const far = pagePoint(
          place.left + place.width,
          place.top + place.height,
          place,
        );
        assert.ok(Math.abs(far.x - said.width) < 1e-6);
        assert.ok(Math.abs(far.y - said.height) < 1e-6);
        // And a point inside the frame maps straight through the scale.
        const share = pagePoint(
          place.left + place.width / 4,
          place.top + place.height / 2,
          place,
        );
        assert.ok(Math.abs(share.x - said.width / 4) < 1e-6);
        assert.ok(Math.abs(share.y - said.height / 2) < 1e-6);
      },
    ),
  );
});

test('modifier bits are CDPs, and only a single printable key types', () => {
  const bits = (held) => modifiers(held);
  assert.equal(
    bits({ altKey: false, ctrlKey: false, metaKey: false, shiftKey: false }),
    0,
  );
  assert.equal(
    bits({ altKey: true, ctrlKey: true, metaKey: true, shiftKey: true }),
    15,
  );
  assert.equal(
    bits({ altKey: true, ctrlKey: false, metaKey: false, shiftKey: false }),
    1,
  );
  assert.equal(
    bits({ altKey: false, ctrlKey: true, metaKey: false, shiftKey: false }),
    2,
  );
  assert.equal(
    bits({ altKey: false, ctrlKey: false, metaKey: true, shiftKey: false }),
    4,
  );
  assert.equal(
    bits({ altKey: false, ctrlKey: false, metaKey: false, shiftKey: true }),
    8,
  );

  assert.equal(printable({ key: 'a', ctrlKey: false, metaKey: false }), 'a');
  assert.equal(printable({ key: 'ä', ctrlKey: false, metaKey: false }), 'ä');
  assert.equal(
    printable({ key: 'Enter', ctrlKey: false, metaKey: false }),
    '\r',
  );
  assert.equal(printable({ key: 'Enter', ctrlKey: true, metaKey: false }), '');
  assert.equal(printable({ key: 'Shift', ctrlKey: false, metaKey: false }), '');
  assert.equal(printable({ key: 'c', ctrlKey: true, metaKey: false }), '');
  assert.equal(printable({ key: 'v', ctrlKey: false, metaKey: true }), '');
});

test('a window shows the newest browser the session registered', () => {
  const at = (id, seconds) => ({ id, owned: true, registered_at: seconds });
  assert.equal(newest([]), null);
  assert.equal(newest([at('a', 10)]), 'a');
  assert.equal(newest([at('a', 10), at('b', 30), at('c', 20)]), 'b');
  // Milliseconds, ISO text and a numeric string all read as the same moment.
  assert.equal(
    newest([
      { id: 'a', owned: true, registered_at: 1_700_000_000_000 },
      { id: 'b', owned: true, registered_at: '2023-11-14T22:13:20Z' },
    ]),
    'b',
  );
  assert.equal(
    newest([
      { id: 'a', owned: true, registered_at: '1700000000' },
      { id: 'b', owned: true, registered_at: 1_700_000_001_000 },
    ]),
    'b',
  );
  // Nothing to tell them apart: the later row is the newer one.
  assert.equal(
    newest([
      { id: 'a', owned: true, registered_at: 0 },
      { id: 'b', owned: true, registered_at: 0 },
    ]),
    'b',
  );
});
