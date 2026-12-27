// The socket a browser window draws: the daemon relays the kernel's browser
// (extensions/browser) to one connection per viewer, frames one way and the
// few commands a person's pointer, keyboard and toolbar make the other.

import { listBrowserSessions } from '../api';
import {
  apiHome,
  sessionTarget,
  type ApiHome,
  type ApiSocket,
} from '../api/transport';
import {
  decodeFrame,
  type Bytes,
  type FrameMeta,
  type Target,
} from './browser-view';

/** What a viewer's socket is doing: trying, drawing, ended, or refused. */
export type ViewState = 'connecting' | 'live' | 'closed' | 'failed';

/** Commands the daemon forwards to the browser helper (the SPEC's client list). */
export type Command =
  | { type: 'ack'; seq: number }
  | { type: 'resize'; width: number; height: number; dpr: number }
  | { type: 'target'; id: string }
  | {
      type: 'mouse';
      event: 'move' | 'down' | 'up' | 'wheel';
      x: number;
      y: number;
      button: 'none' | 'left' | 'middle' | 'right';
      buttons: number;
      clickCount: number;
      modifiers: number;
      deltaX?: number;
      deltaY?: number;
    }
  | {
      type: 'key';
      event: 'down' | 'up';
      key: string;
      code: string;
      keyCode: number;
      text: string;
      modifiers: number;
    }
  | { type: 'text'; text: string }
  | { type: 'navigate'; url: string }
  | { type: 'history'; delta: -1 | 1 }
  | { type: 'reload' }
  | { type: 'ping' };

/**
 * How often a viewer says it is still there, and how a relay that dropped is
 * tried again: five waits, half a second doubling to eight, about fifteen
 * seconds together. A restart or a proxy hiccup comes back inside that. A
 * browser that is truly gone sends `closed`, or leaves the session's list,
 * and the view looks for another instead of waiting here.
 */
const PING = 20_000;
const RETRY = { first: 500, most: 8000, tries: 5 };

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null;
}

function parseJsonObject(text: string): Record<string, unknown> | null {
  try {
    const parsed: unknown = JSON.parse(text);
    return isRecord(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

function parseTargets(value: unknown): Target[] {
  if (!Array.isArray(value)) return [];
  const targets: Target[] = [];
  for (const item of value) {
    if (!isRecord(item) || typeof item.id !== 'string') continue;
    targets.push({
      id: item.id,
      url: typeof item.url === 'string' ? item.url : '',
      title: typeof item.title === 'string' ? item.title : '',
    });
  }
  return targets;
}

function viewSocket(sessionId: string, browserId: string) {
  const { machine, id } = sessionTarget(sessionId);
  return apiHome(machine).openApiSocket(
    `/extensions/browser/view/${encodeURIComponent(id)}/${encodeURIComponent(browserId)}`,
  );
}

export class BrowserClient {
  readonly sessionId: string;
  readonly browserId: string;
  state = $state<ViewState>('connecting');
  /** What went wrong or why it ended, in the view's own words. */
  detail = $state('');
  targets = $state<Target[]>([]);
  /** The tab being shown, which input goes to. */
  active = $state<string | null>(null);
  /** The page size of the last frame, for mapping the pointer and the draw. */
  page = $state<{ width: number; height: number } | null>(null);

  #ws: ApiSocket | null = null;
  #disposed = false;
  #attempt = 0;
  #retry: ReturnType<typeof setTimeout> | undefined;
  #ping: ReturnType<typeof setInterval> | undefined;
  #onframe: ((meta: FrameMeta, jpeg: Bytes) => void) | null = null;
  /** Told when the browser itself is gone, so the view can look for another. */
  #onclosed: (() => void) | null = null;

  constructor(sessionId: string, browserId: string) {
    this.sessionId = sessionId;
    this.browserId = browserId;
  }

  onframe(callback: (meta: FrameMeta, jpeg: Bytes) => void) {
    this.#onframe = callback;
  }

  onclosed(callback: () => void) {
    this.#onclosed = callback;
  }

  /** Whether a command can be sent now. */
  get open(): boolean {
    return this.#ws?.readyState === WebSocket.OPEN;
  }

  connect() {
    if (this.#disposed || this.#ws) return;
    clearTimeout(this.#retry);

    let ws: ApiSocket;
    try {
      ws = viewSocket(this.sessionId, this.browserId);
    } catch (error) {
      this.state = 'failed';
      this.detail = String((error as Error).message ?? error);
      return;
    }
    this.#ws = ws;
    this.state = 'connecting';
    this.detail = '';

    ws.onopen = () => {
      if (this.#ws !== ws) return;
      this.#attempt = 0;
      this.state = 'live';
      this.#ping = setInterval(() => this.send({ type: 'ping' }), PING);
    };

    ws.onmessage = (event: MessageEvent) => {
      if (this.#ws !== ws) return;
      if (event.data instanceof ArrayBuffer) {
        const frame = decodeFrame(event.data);
        // A frame nothing can draw is still the server's turn to hear back, or
        // it holds its one frame in flight and the view stops moving.
        if (frame) {
          this.page = { width: frame.meta.width, height: frame.meta.height };
          if (frame.meta.target) this.active = frame.meta.target;
          this.#onframe?.(frame.meta, frame.jpeg);
        }
        return;
      }
      if (typeof event.data !== 'string') return;
      const message = parseJsonObject(event.data);
      if (!message) return;
      if (message.type === 'ready' || message.type === 'targets') {
        this.targets = parseTargets(message.targets);
        this.active =
          typeof message.active === 'string' ? message.active : null;
      } else if (message.type === 'error') {
        this.detail = String(message.detail || 'the browser refused that');
      } else if (message.type === 'closed') {
        this.state = 'closed';
        this.detail = String(message.detail || 'the browser closed');
        this.#end();
        this.#onclosed?.();
      }
    };

    ws.onerror = () => {
      if (this.#ws !== ws) return;
      if (this.state === 'live')
        this.detail = 'the connection to the browser failed';
    };

    ws.onclose = () => {
      if (this.#ws !== ws) return;
      this.#ws = null;
      this.#end();
      if (this.#disposed || this.state === 'closed') return;
      if (this.#attempt < RETRY.tries) {
        this.state = 'connecting';
        this.#again();
        return;
      }
      // Out of tries: the view says so, and offers to look again.
      this.state = 'failed';
      if (!this.detail) this.detail = 'the browser did not answer';
    };
  }

  #end() {
    clearInterval(this.#ping);
    this.#ping = undefined;
  }

  #again() {
    const wait = Math.min(RETRY.most, RETRY.first * 2 ** this.#attempt);
    this.#attempt += 1;
    clearTimeout(this.#retry);
    this.#retry = setTimeout(() => this.connect(), wait);
  }

  send(command: Command) {
    if (!this.open) return;
    this.#ws!.send(JSON.stringify(command));
  }

  /**
   * Asks the browser to draw the view at this size (CSS pixels; the helper
   * scales by the device pixel ratio itself and never moves the page's own
   * viewport, so the agent's coordinates stay put).
   */
  resize(width: number, height: number) {
    this.send({
      type: 'resize',
      width: Math.round(width),
      height: Math.round(height),
      dpr: devicePixelRatio,
    });
  }

  dispose() {
    this.#disposed = true;
    this.#end();
    clearTimeout(this.#retry);
    const ws = this.#ws;
    this.#ws = null;
    // 1000 closes the helper cleanly; it exits on the socket going away.
    ws?.close();
  }
}

/** How long a tab listing waits for a browser to answer before leaving it out. */
const PROBE_WAIT = 4000;

/**
 * The tabs one browser has open, and the one it shows: a view socket opened
 * only for its first `ready`, then closed, for the list a session's browser
 * button opens before any window does. Empty when the browser does not
 * answer in time.
 */
export function probeTabs(
  sessionId: string,
  browserId: string,
  signal?: AbortSignal,
): Promise<{ targets: Target[]; active: string | null }> {
  const none = { targets: [], active: null };
  return new Promise((resolve) => {
    let ws: ApiSocket;
    try {
      ws = viewSocket(sessionId, browserId);
    } catch {
      resolve(none);
      return;
    }
    const finish = (found: { targets: Target[]; active: string | null }) => {
      clearTimeout(timer);
      signal?.removeEventListener('abort', abort);
      ws.onmessage = ws.onclose = ws.onerror = null;
      ws.close();
      resolve(found);
    };
    const abort = () => finish(none);
    const timer = setTimeout(abort, PROBE_WAIT);
    signal?.addEventListener('abort', abort);
    ws.onmessage = (event) => {
      if (typeof event.data !== 'string') return;
      const message = parseJsonObject(event.data);
      if (!message) return;
      if (message.type === 'closed') return finish(none);
      if (message.type !== 'ready') return;
      finish({
        targets: parseTargets(message.targets),
        active: typeof message.active === 'string' ? message.active : null,
      });
    };
    ws.onclose = ws.onerror = abort;
  });
}

/** How often the sessions with a browser are asked for while a window wants to know. */
const PRESENCE_EVERY = 3000;

/**
 * Which sessions hold a browser, so a session window offers its browser only
 * when the agent has one. One request answers every window on that home; it
 * runs only while some window watches, and skips its turn while the page is
 * hidden.
 */
class BrowserPresence {
  #sessions = $state<ReadonlySet<string>>(new Set());
  #watchers = 0;
  #request: AbortController | undefined;

  constructor(readonly machine: string) {}

  has(sessionId: string): boolean {
    return this.#sessions.has(sessionId);
  }

  /** Starts watching; the returned function stops, for an `$effect` to return. */
  watch(): () => void {
    this.#watchers += 1;
    if (this.#watchers === 1) {
      this.#request = new AbortController();
      void this.#loop(this.#request.signal);
    }
    return () => {
      if (--this.#watchers === 0) {
        this.#request?.abort();
        this.#sessions = new Set();
      }
    };
  }

  async #loop(signal: AbortSignal) {
    while (!signal.aborted) {
      if (!document.hidden) {
        try {
          const found = await listBrowserSessions(signal, this.machine);
          if (signal.aborted) return;
          const same =
            found.length === this.#sessions.size &&
            found.every((id) => this.#sessions.has(id));
          if (!same) this.#sessions = new Set(found);
        } catch {
          // A hiccup: keep what was known and ask again next time.
        }
      }
      if (!signal.aborted)
        await new Promise((done) => setTimeout(done, PRESENCE_EVERY));
    }
  }
}

const presence = new WeakMap<ApiHome, BrowserPresence>();

export function browserPresence(machine: string) {
  const home = apiHome(machine);
  let browsers = presence.get(home);
  if (!browsers) {
    browsers = new BrowserPresence(machine);
    presence.set(home, browsers);
  }
  return browsers;
}
