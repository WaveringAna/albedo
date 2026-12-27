/** Output the session is writing now, before it commits: one message of thinking or reply. */
export interface Live {
  id: string;
  /** History already durable when the stream began this segment. */
  after: number;
  kind: 'text' | 'thinking';
  text: string;
  /** null only for a new text row awaiting its first nonempty delta. */
  frame?: LiveFrame | null;
}

/** Preserve the receipt clock across deltas. Replayed snapshots have no probe. */
export function appendLive(
  previous: Live | undefined,
  id: string,
  kind: Live['kind'],
  text: string,
  after: number,
  pending: LiveFrame | undefined,
  eligible?: () => boolean,
): Live {
  const row: Live = previous
    ? { ...previous, text: previous.text + text }
    : { id, kind, text, after };
  if (
    liveFramesEnabled &&
    kind === 'text' &&
    (!previous || previous.frame === null)
  ) {
    if (eligible && !eligible()) return row;
    if (row.text) {
      pending?.cancel();
      row.frame = startLiveFrame();
    } else row.frame = null;
  }
  return row;
}

// Read once, not on the streaming path. This diagnostic never writes storage.
function enabled() {
  try {
    return (
      typeof window !== 'undefined' &&
      window.localStorage.getItem('albedo.debug.liveFrames') === '1' &&
      typeof window.performance.now === 'function' &&
      typeof window.performance.measure === 'function' &&
      typeof window.performance.clearMeasures === 'function' &&
      typeof window.requestAnimationFrame === 'function' &&
      typeof window.cancelAnimationFrame === 'function' &&
      typeof window.document.addEventListener === 'function' &&
      typeof window.document.removeEventListener === 'function'
    );
  } catch {
    return false;
  }
}

export const liveFramesEnabled = enabled();
const name = 'albedo.liveFrames';
const limitMs = 5000;
const totals = {
  samples: 0,
  lost: 0,
  sumMs: 0,
  maxMs: 0,
  lastMs: null as number | null,
};

// A single page-local snapshot, not one timeline entry per message. User Timing
// clones detail; only aggregate numbers ever cross this boundary.
function record(ms?: number) {
  if (ms === undefined || ms >= limitMs) totals.lost++;
  else {
    totals.samples++;
    totals.sumMs += ms;
    totals.maxMs = Math.max(totals.maxMs, ms);
    totals.lastMs = ms;
  }
  try {
    window.performance.clearMeasures(name);
    window.performance.measure(name, {
      start: window.performance.now(),
      duration: 0,
      detail: totals,
    });
  } catch {
    // Missing User Timing Level 3 support must not interrupt streaming.
  }
}

export interface LiveFrame {
  rendered(): () => void;
  cancel(): void;
}

/** One live row, without a reference to its text, identifier, or transcript. */
function startLiveFrame(): LiveFrame | undefined {
  const { document, performance } = window;
  if (document.hidden) {
    record();
    return;
  }
  const start = performance.now();
  let done = false;
  let frame: number | undefined;
  function finish(ms?: number) {
    if (done) return;
    done = true;
    clearTimeout(deadline);
    document.removeEventListener('visibilitychange', cancel);
    if (frame !== undefined) window.cancelAnimationFrame(frame);
    record(ms);
  }
  const cancel = () => finish();
  // Virtualized or folded rows may never mount.
  const deadline = setTimeout(cancel, limitMs);
  document.addEventListener('visibilitychange', cancel);
  return {
    cancel,
    rendered() {
      // The first callback precedes paint. The second allows an intervening
      // frame, not proof of actual presentation or viewport visibility.
      if (!done && frame === undefined)
        frame = window.requestAnimationFrame(() => {
          frame = window.requestAnimationFrame(() => {
            finish(document.hidden ? undefined : performance.now() - start);
          });
        });
      return cancel;
    },
  };
}
