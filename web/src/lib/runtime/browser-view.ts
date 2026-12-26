// The browser view's pure half: what one screencast frame says, where its
// bitmap sits inside a canvas, and where a pointer over that canvas lands in
// the page. The daemon relays frames from the kernel's browser helper
// (extensions/browser); these are the parts that can be read without a DOM.
//
// Keep this module free of imports: web/scripts/browser-view.test.mjs loads it
// on its own, with no bundle around it.

/** A tab the browser offered, as the view socket lists them. */
export type Target = { id: string; url: string; title: string };

/** A browser the session's kernel registered, without the endpoint it relays from. */
export type BrowserHandle = {
  id: string;
  owned: boolean;
  /** When the kernel registered it: ISO text, or seconds or milliseconds. */
  registered_at: string | number;
};

/** A width and a height, in CSS pixels. */
export type Box = { width: number; height: number };

/**
 * One screencast frame's metadata. `width` and `height` are the page's own CSS
 * pixels, so a pointer mapped into them is where the agent's page expects it.
 */
export type FrameMeta = {
  seq: number;
  width: number;
  height: number;
  target?: string;
};

/** Bytes read out of a socket's buffer, as a Blob takes them without a copy. */
export type Bytes = Uint8Array<ArrayBuffer>;

/** A frame as it came off the socket: its metadata, then its JPEG bytes. */
export type Frame = { meta: FrameMeta; jpeg: Bytes };

/** Where a frame's bitmap goes inside a box: letterboxed, centred, at `scale`. */
export type Placement = {
  /** The page the frame shows, in its own CSS pixels. */
  page: Box;
  /** Page CSS pixels per box CSS pixel. */
  scale: number;
  left: number;
  top: number;
  width: number;
  height: number;
};

const HEADER = 4;

/**
 * The frame in `buffer`: four big-endian bytes of metadata length, that much
 * UTF-8 JSON, then the JPEG. Null for anything malformed, which is never worth
 * drawing and never worth breaking the socket over.
 */
export function decodeFrame(buffer: ArrayBuffer): Frame | null {
  if (buffer.byteLength < HEADER) return null;
  const length = new DataView(buffer).getUint32(0, false);
  if (length === 0 || HEADER + length > buffer.byteLength) return null;
  let meta: unknown;
  try {
    meta = JSON.parse(
      new TextDecoder().decode(new Uint8Array(buffer, HEADER, length)),
    );
  } catch {
    return null;
  }
  if (!meta || typeof meta !== 'object') return null;
  const { seq, width, height, target } = meta as Record<string, unknown>;
  if (
    typeof seq !== 'number' ||
    !Number.isFinite(seq) ||
    typeof width !== 'number' ||
    !Number.isFinite(width) ||
    typeof height !== 'number' ||
    !Number.isFinite(height) ||
    width <= 0 ||
    height <= 0
  )
    return null;
  const jpeg = new Uint8Array(buffer, HEADER + length);
  if (!jpeg.byteLength) return null;
  return {
    meta: {
      seq,
      width,
      height,
      ...(typeof target === 'string' ? { target } : {}),
    },
    jpeg,
  };
}

/**
 * Where a frame of `page` sits in a box of `box`: scaled to fit with its
 * aspect kept, and centred, so the page is never cropped and a click at a
 * letterbox bar lands outside the page. Null when either side is not a size.
 */
export function letterbox(page: Box, box: Box): Placement | null {
  if (
    !(page.width > 0) ||
    !(page.height > 0) ||
    !(box.width > 0) ||
    !(box.height > 0)
  )
    return null;
  const scale = Math.min(box.width / page.width, box.height / page.height);
  const width = page.width * scale;
  const height = page.height * scale;
  return {
    page: { width: page.width, height: page.height },
    scale,
    left: (box.width - width) / 2,
    top: (box.height - height) / 2,
    width,
    height,
  };
}

/**
 * A point in the box, as the page reads it: through the letterbox, and kept
 * inside the page so a drag that leaves the canvas still lands on it. Points
 * in a letterbox bar come back as the nearest edge of the page.
 */
export function pagePoint(
  x: number,
  y: number,
  place: Placement,
): { x: number; y: number } {
  const keep = (value: number, most: number) =>
    Math.min(most, Math.max(0, value));
  return {
    x: keep((x - place.left) / place.scale, place.page.width),
    y: keep((y - place.top) / place.scale, place.page.height),
  };
}

/** CDP's modifier bits, from an event's own. */
export function modifiers(event: {
  altKey: boolean;
  ctrlKey: boolean;
  metaKey: boolean;
  shiftKey: boolean;
}): number {
  return (
    (event.altKey ? 1 : 0) |
    (event.ctrlKey ? 2 : 0) |
    (event.metaKey ? 4 : 0) |
    (event.shiftKey ? 8 : 0)
  );
}

/**
 * What a key press types, for `Input.dispatchKeyEvent`'s `text`: the one
 * printable character it makes, and nothing for a key that types nothing — a
 * modifier, a dead key, or a chord the browser keeps for itself. Enter types a
 * carriage return, without which Chrome submits no form and breaks no line.
 */
export function printable(event: {
  key: string;
  ctrlKey: boolean;
  metaKey: boolean;
}): string {
  if (event.ctrlKey || event.metaKey) return '';
  if (event.key === 'Enter') return '\r';
  return event.key.length === 1 ? event.key : '';
}

/** When a registration happened, in milliseconds; 0 when it says nothing usable. */
export function startedAt(value: string | number | null | undefined): number {
  if (typeof value === 'number' && Number.isFinite(value))
    return value < 1e11 ? value * 1000 : value;
  if (typeof value !== 'string' || !value) return 0;
  // A numeric string is seconds or milliseconds, as a JSON number would be.
  if (/^\d+(\.\d+)?$/.test(value)) return startedAt(Number(value));
  const at = Date.parse(value);
  return Number.isFinite(at) ? at : 0;
}

/** The newest browser a session registered, which a window shows until asked for another; a tie keeps the later row. */
export function newest(browsers: BrowserHandle[]): string | null {
  let found: BrowserHandle | null = null;
  for (const browser of browsers)
    if (
      !found ||
      startedAt(browser.registered_at) >= startedAt(found.registered_at)
    )
      found = browser;
  return found?.id ?? null;
}

/** What a tab's row in the picker says: its title, else the address it shows. */
export function targetLabel(target: Target): string {
  const title = target.title?.trim();
  if (title) return title;
  try {
    const url = new URL(target.url);
    const address = `${url.host}${url.pathname === '/' ? '' : url.pathname}`;
    return address || target.url || 'new tab';
  } catch {
    return target.url || 'new tab';
  }
}
