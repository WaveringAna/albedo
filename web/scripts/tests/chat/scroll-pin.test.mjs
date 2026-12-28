// Chat scroll-pinning state machine: any upward scroll from the bottom must
// unpin without jerking back, while layout growth under a pinned thread stays
// at the end.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;

const source = await readFile(
  new URL('../../../src/lib/chat/scroll-pin.ts', import.meta.url),
  'utf8',
);
const { PIN_THRESHOLD, SCROLL_TOLERANCE, ScrollPin } = await import(
  moduleURL(stripTypeScriptTypes(source, { mode: 'transform' }))
);

function startAtBottom(scrollHeight = 5600, clientHeight = 600) {
  const pin = new ScrollPin();
  const maxScroll = scrollHeight - clientHeight;
  pin.noteWrite(0, maxScroll);
  pin.onScroll({ scrollTop: maxScroll, scrollHeight, clientHeight });
  return { pin, maxScroll, scrollHeight, clientHeight };
}

test('slow 0.5px upward trackpad steps unpin and never snap back across the 40px mark', () => {
  const { pin, maxScroll, scrollHeight, clientHeight } = startAtBottom();
  let top = maxScroll;
  for (let step = 0; step < 120; step++) {
    top -= 0.5;
    const decision = pin.onScroll({
      scrollTop: top,
      scrollHeight,
      clientHeight,
    });
    assert.equal(decision.snapToBottom, false);
    if (maxScroll - top > SCROLL_TOLERANCE) {
      assert.equal(decision.pinned, false);
    }
  }
  assert.equal(pin.pinned, false);
});

test('upward scroll stays unpinned through the bottom 40px even when rows above grow', () => {
  const { pin, maxScroll, clientHeight } = startAtBottom();
  let scrollHeight = 5600;

  // First upward frame leaves the bottom by 12px (< 40px) and must unpin right away.
  let decision = pin.onScroll({
    scrollTop: maxScroll - 12,
    scrollHeight,
    clientHeight,
  });
  assert.equal(decision.pinned, false);
  assert.equal(decision.snapToBottom, false);
  assert.equal(decision.farFromBottom, false);

  // Measuring an overscan row grows scrollHeight before the next upward step.
  scrollHeight += 240;
  assert.equal(pin.pinned, false);

  // Continuing upward still within 40px of the bottom must not re-pin.
  decision = pin.onScroll({
    scrollTop: maxScroll - 24,
    scrollHeight: 5600,
    clientHeight,
  });
  assert.equal(decision.pinned, false);
  assert.equal(decision.snapToBottom, false);
});

test('composer or queue growing under a pinned thread keeps it pinned and snaps to bottom', () => {
  const { pin, maxScroll, scrollHeight } = startAtBottom(5600, 600);
  // Composer grows by 80px: clientHeight shrinks, scrollTop stays put.
  const decision = pin.onScroll({
    scrollTop: maxScroll,
    scrollHeight,
    clientHeight: 520,
  });
  assert.equal(decision.pinned, true);
  assert.equal(decision.snapToBottom, true);
});

test('composer shrinking clamps scrollTop downward at gap 0 without unpinning, then upward scroll still unpins', () => {
  const { pin, scrollHeight } = startAtBottom(5600, 520);
  // Composer shrinks by 80px: maxScroll drops from 5080 to 5000, browser clamps scrollTop to 5000.
  let decision = pin.onScroll({
    scrollTop: 5000,
    scrollHeight,
    clientHeight: 600,
  });
  assert.equal(decision.pinned, true);
  assert.equal(decision.snapToBottom, false);

  // Scrolling up 5px from the new bottom still unpins immediately.
  decision = pin.onScroll({
    scrollTop: 4995,
    scrollHeight,
    clientHeight: 600,
  });
  assert.equal(decision.pinned, false);
});

test('a layout clamp during an update keeps a pinned thread following when it grows back', () => {
  const { pin, maxScroll, scrollHeight, clientHeight } = startAtBottom();
  const before = { scrollTop: maxScroll, scrollHeight, clientHeight };
  const after = { scrollTop: maxScroll - 80, scrollHeight, clientHeight };
  assert.equal(pin.layoutClamp(before, after), true);
  assert.equal(pin.pinned, true);
  assert.equal(pin.pinnedTop, maxScroll - 80);

  // Following the end writes the bottom and its echoed event stays pinned.
  pin.noteWrite(after.scrollTop, maxScroll);
  const decision = pin.onScroll({
    scrollTop: maxScroll,
    scrollHeight,
    clientHeight,
  });
  assert.equal(decision.automatic, true);
  assert.equal(decision.pinned, true);
});

test('a layout clamp does not keep a reader already scrolled up before the update', () => {
  const { pin, maxScroll, scrollHeight, clientHeight } = startAtBottom();
  const before = { scrollTop: maxScroll - 12, scrollHeight, clientHeight };
  const after = { scrollTop: maxScroll - 20, scrollHeight, clientHeight };
  assert.equal(pin.layoutClamp(before, after), false);
  assert.equal(pin.pinned, true);
});

test('no-op scrollTo write does not leave a stale autoScrollTop that hides an upward scroll', () => {
  const { pin, maxScroll, scrollHeight, clientHeight } = startAtBottom();
  // Redundant write at the same scrollTop fires no browser scroll event.
  pin.noteWrite(maxScroll, maxScroll);
  assert.equal(pin.autoScrollTop, null);

  const decision = pin.onScroll({
    scrollTop: maxScroll - 0.5,
    scrollHeight,
    clientHeight,
  });
  assert.equal(decision.automatic, false);
});

test('scrolling down into the bottom threshold or to the bottom edge re-pins', () => {
  const { pin, maxScroll, scrollHeight, clientHeight } = startAtBottom();
  pin.onScroll({ scrollTop: maxScroll - 200, scrollHeight, clientHeight });
  assert.equal(pin.pinned, false);

  // Downward jump into bottom 40px re-pins.
  const fastDown = pin.onScroll({
    scrollTop: maxScroll - (PIN_THRESHOLD - 10),
    scrollHeight,
    clientHeight,
  });
  assert.equal(fastDown.pinned, true);

  // Scrolling upward even 5px from that re-pinned position unpins again.
  pin.onScroll({
    scrollTop: maxScroll - (PIN_THRESHOLD - 5),
    scrollHeight,
    clientHeight,
  });
  assert.equal(pin.pinned, false);

  // Crawling down in 0.5px increments re-pins once reaching the bottom edge.
  for (
    let top = maxScroll - (PIN_THRESHOLD - 5) + 0.5;
    top <= maxScroll;
    top += 0.5
  ) {
    pin.onScroll({ scrollTop: top, scrollHeight, clientHeight });
  }
  assert.equal(pin.pinned, true);
});

test('monotonic upward scroll from the bottom never snaps back or re-pins', () => {
  check(
    fc.property(
      fc.integer({ min: 800, max: 20000 }),
      fc.integer({ min: 200, max: 1200 }),
      fc.array(
        fc.record({
          up: fc.double({ min: 0.25, max: 80, noNaN: true }),
          growth: fc.integer({ min: 0, max: 300 }),
        }),
        { minLength: 1, maxLength: 60 },
      ),
      (initialHeight, clientHeight, steps) => {
        const scrollHeight0 = Math.max(initialHeight, clientHeight + 500);
        const { pin, maxScroll } = startAtBottom(scrollHeight0, clientHeight);
        let top = maxScroll;
        let scrollHeight = scrollHeight0;
        let unpinned = false;

        for (const { up, growth } of steps) {
          scrollHeight += growth;
          top = Math.max(0, top - up);
          const sample = { scrollTop: top, scrollHeight, clientHeight };
          const decision = pin.onScroll(sample);

          if (decision.pinned === false) unpinned = true;
          // Once the reader has scrolled past the bottom tolerance, the thread
          // must be unpinned and must never request a snap back to the end.
          if (maxScroll - top > SCROLL_TOLERANCE) {
            assert.equal(decision.pinned, false);
            assert.equal(decision.snapToBottom, false);
          }
          if (unpinned) {
            assert.equal(decision.pinned, false);
            assert.equal(decision.snapToBottom, false);
          }
        }
      },
    ),
  );
});
