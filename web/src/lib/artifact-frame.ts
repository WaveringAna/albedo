// Only the gateway's own artifacts load directly from /frame/. For paired
// browsers and mesh peers, the app serves files to a sandboxed document
// through a private channel (extensions/artifacts/README.md).
import { apiHome } from './api/transport';

/**
 * The static document that shows an artifact's page, at a folder's address.
 * Cloudflare Pages moves `/name.html` to `/name` and then applies the
 * site-wide headers, which forbid framing; a folder's address is final on
 * every host (robot-docs/web.md#deploy-the-static-site).
 */
export const FRAME_SHELL = '/artifact-frame/';

/**
 * What an artifact's page may do in its frame. The app's frame, the static
 * headers for `FRAME_SHELL`, and the dev server all use it, as `albedo web`
 * does on /frame/.
 */
export const FRAME_SANDBOX =
  'allow-scripts allow-forms allow-popups allow-popups-to-escape-sandbox allow-modals allow-downloads allow-pointer-lock';

/** `/frame/{id}.{key}/`: every file of one artifact is below it. */
export function frameRoot(artifact: { id: string; key: string }): string {
  return `/frame/${artifact.id}.${artifact.key}/`;
}

/**
 * The daemon address for a request an artifact's page makes, or null when the
 * page may not make it. The page is untrusted: it reads its own files and
 * saves its own state and errors, as `albedo web` allows, and reaches nothing
 * else on the daemon.
 */
export function frameRequest(
  root: string,
  method: string,
  path: unknown,
): string | null {
  if (typeof path !== 'string' || !path.startsWith(root)) return null;
  // URL parsing removes tabs and newlines before resolving dot segments.
  if (/[\t\n\r#]/.test(path)) return null;
  const pathname = path.split('?')[0];
  // No segment may step out of the artifact's folder, written plainly or escaped.
  if (/%(2e|2f|5c)/i.test(pathname) || pathname.includes('\\')) return null;
  const segments = pathname.slice(root.length).split('/');
  if (segments.some((segment) => segment === '.' || segment === '..'))
    return null;
  if (segments.slice(0, -1).includes('')) return null;
  const saves = /\/\.albedo\/(state|errors)$/.test(pathname);
  if (method !== 'GET' && method !== 'HEAD' && !(method === 'POST' && saves))
    return null;
  // The connection to the daemon takes no `#`, `?`, or `%` in a path, even
  // escaped (native/iroh/src/routes.rs). A file whose name holds one is read
  // by name from the daemon's file selector instead, with each segment
  // decoded once. The page's own query is dropped, so it cannot add a name.
  const [version, ...name] = segments;
  if (name.length && name[0] !== '.albedo') {
    let decoded: string[];
    try {
      decoded = name.map((segment) => decodeURIComponent(segment));
    } catch {
      return null;
    }
    if (decoded.some((segment) => /[#?%]/.test(segment))) {
      if (decoded.some((segment) => /[/\\]/.test(segment))) return null;
      const file = decoded.join('/');
      const query = new URLSearchParams({
        name: file.endsWith('/') ? `${file}index.html` : file,
      });
      // A space as %20, which every query decoder reads the same way.
      return `/api/extensions/artifacts${root}${version}/.albedo/file?${String(query).replaceAll('+', '%20')}`;
    }
  }
  // The connection to the daemon takes these characters of a file name only
  // when they are escaped (native/iroh/src/routes.rs).
  const escaped = pathname.replace(
    /[!$&'()*,;=[\]]/g,
    (character) =>
      `%${character.charCodeAt(0).toString(16).toUpperCase().padStart(2, '0')}`,
  );
  // A folder means its index.html, as the daemon reads it. The connection
  // takes no address that ends in a slash.
  const file = escaped.endsWith('/') ? `${escaped}index.html` : escaped;
  return `/api/extensions/artifacts${file}${path.slice(pathname.length)}`;
}

type Ask =
  | { id: number; method: string; path: unknown; body?: ArrayBuffer }
  | { cancel: number };

/**
 * How much one preview may hold at once. The connection to the daemon carries
 * 32 streams, which the event socket and terminals share, and several
 * previews can be open on a board, so each runs a few requests at a time.
 * A version holds up to 2,000 files of up to 16 MiB and 64 MiB in all
 * (extensions/artifacts/src/albedo_ext_artifacts/ledger.gleam), so a page
 * that asks for every file at once waits in the queue rather than failing,
 * and a whole version may be in flight. Queued request bodies are page state
 * (up to 1 MiB) and errors.
 */
const FRAME_LIMITS = {
  /** Requests running at once. */
  active: 6,
  /** Requests waiting to run. Past this a request is refused with 503. */
  queued: 4096,
  /** Bytes of request bodies waiting to run. Past this, refused with 503. */
  queuedBytes: 8 * 1024 * 1024,
  /** Bytes of replies read and not yet handed on. Past this, reads wait. */
  buffered: 64 * 1024 * 1024,
};

type Limits = typeof FRAME_LIMITS;
type Fetch = (path: string, init: RequestInit) => Promise<Response>;

/**
 * Answers the page's requests on `port` until the returned function is
 * called, which aborts the requests still running, drops those waiting, and
 * closes the port. A `{ cancel: id }` message gives up one request: it
 * leaves the queue or is aborted, frees its place, and gets no reply. Requests past `active` wait their turn. Once the replies
 * being read hold `buffered` bytes, each waits before reading more, except
 * the oldest running one, so one reply always makes progress; the bytes held
 * stay under `buffered` plus that reply and one chunk of each other.
 */
export function serveFrame(
  port: MessagePort,
  root: string,
  { limits = FRAME_LIMITS, fetch }: { limits?: Limits; fetch: Fetch },
): () => void {
  type Job = {
    id: number;
    method: string;
    target: string;
    body?: ArrayBuffer;
    cancelled?: boolean;
  };
  const waiting: Job[] = [];
  let waitingBytes = 0;
  /** Running requests in the order they started, oldest first. */
  const running = new Map<Job, AbortController>();
  let buffered = 0;
  let wakers: (() => void)[] = [];
  let closed = false;

  const reply = (
    id: number,
    status: number,
    type: string,
    bytes: ArrayBuffer,
  ) => {
    if (!closed) port.postMessage({ id, status, type, body: bytes }, [bytes]);
  };
  const wake = () => {
    const woken = wakers;
    wakers = [];
    for (const one of woken) one();
  };

  /** Reads a reply's body within the preview's byte budget. */
  async function read(job: Job, response: Response, signal: AbortSignal) {
    const chunks: Uint8Array[] = [];
    let held = 0;
    const reader = response.body?.getReader();
    try {
      while (reader) {
        // Over the budget, wait before reading more, so the transfer pauses.
        while (
          buffered >= limits.buffered &&
          running.keys().next().value !== job
        ) {
          await new Promise<void>((resume) => wakers.push(resume));
          signal.throwIfAborted();
        }
        const { done, value } = await reader.read();
        if (done) break;
        signal.throwIfAborted();
        buffered += value.byteLength;
        held += value.byteLength;
        chunks.push(value);
      }
      const bytes = new Uint8Array(held);
      let at = 0;
      for (const chunk of chunks) {
        bytes.set(chunk, at);
        at += chunk.byteLength;
      }
      return bytes.buffer;
    } catch (error) {
      // Stops the transfer, which a request that was aborted may not have.
      reader?.cancel().catch(() => {});
      throw error;
    } finally {
      buffered -= held;
      wake();
    }
  }

  async function run(job: Job) {
    const control = new AbortController();
    running.set(job, control);
    let status = 502;
    let type = 'text/plain';
    let bytes = new ArrayBuffer(0);
    try {
      // A page posts its state and errors as JSON text, which the frame
      // forwards as bytes; the daemon reads only text or JSON.
      const response = await fetch(job.target, {
        method: job.method,
        ...(job.method === 'POST'
          ? {
              body: job.body,
              headers: { 'content-type': 'text/plain;charset=UTF-8' },
            }
          : {}),
        signal: control.signal,
      });
      status = response.status;
      type = response.headers.get('content-type') ?? type;
      bytes = await read(job, response, control.signal);
    } catch {
      status = 502;
      bytes = new ArrayBuffer(0);
    } finally {
      running.delete(job);
      wake();
    }
    if (!job.cancelled) reply(job.id, status, type, bytes);
    pump();
  }

  function pump() {
    while (!closed && running.size < limits.active && waiting.length) {
      const job = waiting.shift()!;
      waitingBytes -= job.body?.byteLength ?? 0;
      void run(job);
    }
  }

  function cancel(id: unknown) {
    for (let at = waiting.length - 1; at >= 0; at--) {
      if (waiting[at].id !== id) continue;
      waitingBytes -= waiting[at].body?.byteLength ?? 0;
      waiting.splice(at, 1);
    }
    for (const [job, control] of running)
      if (job.id === id) {
        job.cancelled = true;
        control.abort();
      }
  }

  port.onmessage = (event: MessageEvent<Ask>) => {
    const data = event.data;
    if (data && typeof data === 'object' && 'cancel' in data)
      return cancel(data.cancel);
    const { id, path, body } = data;
    const method = String(data.method);
    const target = frameRequest(root, method, path);
    if (!target) return reply(id, 403, 'text/plain', new ArrayBuffer(0));
    const size = method === 'POST' ? (body?.byteLength ?? 0) : 0;
    if (
      waiting.length >= limits.queued ||
      waitingBytes + size > limits.queuedBytes
    )
      return reply(id, 503, 'text/plain', new ArrayBuffer(0));
    waiting.push({ id, method, target, body: size ? body : undefined });
    waitingBytes += size;
    pump();
  };

  return () => {
    if (closed) return;
    closed = true;
    waiting.length = 0;
    waitingBytes = 0;
    for (const control of running.values()) control.abort();
    wake();
    port.onmessage = null;
    port.close();
  };
}

/** What `frameHost` does when the document in its frame asks. */
type Host = {
  /** Called when a document is set up and its page starts to load. */
  onstart?: () => void;
  /** Called with another page of the artifact that the reader followed. */
  onopen?: (path: string) => void;
  /** Answers a document's requests; `serveFrame` by default. */
  serve?: typeof serveFrame;
};

/**
 * Serves the documents that come to be in one frame of `FRAME_SHELL`, which
 * the app loaded with `token` after `#` in its address. Hand `receive` each
 * message from that frame's window. A frame keeps its window when it
 * navigates, so the token, not the window, names the document the app
 * loaded: only the first document to show it, with a port, is served.
 *
 * A document announces itself once, as it starts. So any later ready
 * message means the document served is gone, replaced by a reload or a
 * navigation, and its requests stop then, as they do when the frame is
 * removed. `stop` ends the frame's last service.
 */
export function frameHost(
  machine: string,
  root: string,
  page: string,
  token: string,
  { onstart, onopen, serve = serveFrame }: Host = {},
) {
  // Start the entry read while the browser loads the static shell. Only the
  // authenticated port can consume it, once, as a normal queued request.
  const { apiFetch } = apiHome(machine);
  const entry = frameRequest(root, 'GET', page);
  const control = new AbortController();
  let pending =
    entry && serve === serveFrame
      ? apiFetch(entry, { method: 'GET', signal: control.signal }).catch(
          () => new Response(null, { status: 502 }),
        )
      : null;
  const fetch: Fetch = (path, init) => {
    if (!pending || path !== entry || init.method !== 'GET')
      return apiFetch(path, init);
    const response = pending;
    pending = null;
    init.signal?.addEventListener('abort', () => control.abort(), {
      once: true,
    });
    return response;
  };
  let unused: string | null = token;
  let serving: (() => void) | undefined;
  const stop = () => {
    control.abort();
    pending = null;
    serving?.();
    serving = undefined;
  };
  return {
    receive(event: MessageEvent) {
      const message = event.data as {
        type?: unknown;
        path?: unknown;
        token?: unknown;
      } | null;
      if (message?.type === 'albedo-artifact-ready') {
        if (serving) stop();
        const port = event.ports[0];
        if (!unused || message.token !== unused || !port) return;
        unused = null;
        serving = serve(port, root, { fetch });
        port.postMessage({ type: 'albedo-artifact', page });
        onstart?.();
      } else if (
        message?.type === 'albedo-artifact-open' &&
        frameRequest(root, 'GET', message.path)
      ) {
        onopen?.(message.path as string);
      }
    },
    stop() {
      unused = null;
      stop();
    },
  };
}
