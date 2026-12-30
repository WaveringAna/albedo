import type { IrohClient, IrohRequest, IrohSocket } from '#albedo-iroh-web';
import {
  ApiError,
  confirmPairingMove,
  pairingSettings,
  type Fetch,
} from '../api';
import {
  hostOn,
  readSigner,
  settleSignerRelay,
  type StagedMove,
} from './pairing-key';
import { protocolMatched, reloadForProtocol } from './startup';
import {
  defaultHome,
  type ApiHome,
  type ApiSocket,
  type ApiTransport,
} from '../api/transport';

const retryFirst = 500;
const retryMost = 15_000;
const maximumQueuedBytes = 1024 * 1024;

let loading: Promise<typeof import('#albedo-iroh-web')> | undefined;

export function loadIroh() {
  return (loading ??= start().catch((error: unknown) => {
    loading = undefined;
    throw error;
  }));
}

// Starting the module stays outside the import expression. Vite reports a
// failed import as a stale build, which reloads the page, and a browser that
// cannot start WebAssembly would reload forever.
async function start() {
  const module = await import('#albedo-iroh-web');
  await module.default();
  return module;
}

/** Connects with the saved pairing `id`, through `relay` when one is given. */
export async function connectSigner(id: string, relay?: string) {
  const signer = await readSigner(id);
  const host = relay === undefined ? signer.host : hostOn(signer.host, relay);
  // A move must prove which relay answered. Neither shortcut establishes that.
  if (relay === undefined && !signer.moving) {
    try {
      const client = await direct(host, id, signer.sign);
      if (client) {
        protocolMatched();
        return client;
      }
    } catch (error) {
      if (grantDenied(error) || invalidCredential(error)) throw error;
    }
  }
  const module = await loadIroh();
  const client = await module.connect(host, id, signer.sign);
  protocolMatched();
  return client;
}

async function direct(
  host: string,
  id: string,
  sign: Awaited<ReturnType<typeof readSigner>>['sign'],
) {
  if (location.protocol === 'albedo:') {
    const { desktopConnect } = await import('./desktop');
    return desktopConnect(host, id, sign);
  }
  if (location.origin === 'https://app.albedo.sh') {
    const [{ connectLocal }, module] = await Promise.all([
      import('./loopback'),
      loadIroh(),
    ]);
    return connectLocal(new module.LocalSocket(), host, id, sign);
  }
}

/**
 * What became of a staged relay move, as far as this browser can tell:
 * `moved` and `unchanged` are settled and saved, `pending` means the computer
 * still waits for a confirmation through the new relay, and `unknown` that
 * no answer came.
 */
type MoveOutcome = 'moved' | 'unchanged' | 'pending' | 'unknown';

/**
 * Settles the staged `move` of pairing `id` by asking the computer over
 * `client`. Over a connection through the new relay the confirmation commits
 * the move; over the old relay the computer only says whether the move still
 * waits. The new relay is saved only once the computer says it is in effect.
 */
export async function settleMove(
  id: string,
  client: IrohClient,
  move: StagedMove,
): Promise<MoveOutcome> {
  const fetch: Fetch = (url, init) =>
    requestOver(() => client, url.slice('/api'.length), init);
  // Only a 200 commits. Another success does not say, and no answer leaves
  // no code.
  const refusal = await confirmPairingMove(
    move.move,
    fetch,
    AbortSignal.timeout(confirmMs),
  ).then(
    (status) => (status === 200 ? undefined : ''),
    (error: unknown) => (error instanceof ApiError ? error.code : ''),
  );
  if (refusal === undefined) {
    await settleSignerRelay(id, move, true);
    return 'moved';
  }
  if (
    refusal === 'iroh_move_not_found' ||
    refusal === 'iroh_browser_forbidden'
  ) {
    await settleSignerRelay(id, move, false);
    return 'unchanged';
  }
  if (refusal === 'iroh_move_unproven') return 'pending';
  // No answer, or one that does not say, such as a save that is in place but
  // not yet durable: the relay in effect is the one the listing names.
  const listing = await pairingSettings(
    AbortSignal.timeout(confirmMs),
    fetch,
  ).catch(() => undefined);
  if (listing?.relay === move.relay) {
    await settleSignerRelay(id, move, true);
    return 'moved';
  }
  return 'unknown';
}

/** How long a move's confirmation or listing read may take. */
const confirmMs = 15_000;
/** How often a staged move is checked while its outcome is unknown. */
const recheckMs = 10_000;

/** A connection through a relay being moved to, beside the one in use. */
export type Proof = { home: ApiHome; client: IrohClient; close(): void };

/**
 * Connects with pairing `id` through `relay`, keeping the connection the page
 * uses, and retries on the transport's backoff until `until`. Rejects when
 * no connection comes by then, when the grant is refused, or when `signal`
 * aborts; a connection that arrives after that is closed.
 */
export async function proveRelay(
  id: string,
  relay: string,
  until: number,
  signal: AbortSignal,
): Promise<Proof> {
  const home = defaultHome;
  let delay = retryFirst;
  for (;;) {
    signal.throwIfAborted();
    try {
      const client = await connectSigner(id, relay);
      if (signal.aborted) {
        client.close();
        signal.throwIfAborted();
      }
      return { home, client, close: () => client.close() };
    } catch (error) {
      if (signal.aborted || grantDenied(error) || invalidCredential(error))
        throw error;
      if (Date.now() + delay >= until) throw error;
    }
    await new Promise<void>((resolve, reject) => {
      const timer = setTimeout(done, delay);
      function done() {
        signal.removeEventListener('abort', stop);
        resolve();
      }
      function stop() {
        clearTimeout(timer);
        reject(signal.reason);
      }
      signal.addEventListener('abort', stop, { once: true });
    });
    delay = Math.min(retryMost, delay * 2);
  }
}

/**
 * Checks the staged move over the page's connection. A screen waiting on a
 * move hears a reconnect once the move is settled, also when a reconnect
 * already settled it while the screen was still waiting.
 */
export function recheckMove() {
  const active = defaultHome.transport;
  if (active instanceof IrohTransport) active.recheck(true);
}

/**
 * Makes `proof` the page's connection after a move through its relay, and
 * closes the connection through the old one. Closes `proof` when the page has
 * no paired connection to replace.
 */
export function adoptConnection(proof: Proof) {
  const active = defaultHome.transport;
  if (proof.home === defaultHome && active instanceof IrohTransport)
    active.adopt(proof.client);
  else proof.close();
}

/**
 * `other-version` means the computer refused this page's sign-in protocol
 * after the one reload for it, so the two run different builds. The
 * transport keeps retrying and holds that state through each retry until a
 * connection succeeds or another kind of failure replaces it.
 */
export type LinkState =
  | 'connecting'
  | 'connected'
  | 'offline'
  | 'other-version'
  | 'revoked'
  | 'invalid-pairing';

export function grantDenied(error: unknown): boolean {
  return error instanceof Error && error.name === 'IrohGrantDenied';
}

export function invalidCredential(error: unknown): boolean {
  return error instanceof Error && error.name === 'IrohCredentialInvalid';
}

/** Whether the computer runs a build that speaks another protocol. */
export function protocolMismatch(error: unknown): boolean {
  return error instanceof Error && error.name === 'IrohProtocolMismatch';
}

export class IrohTransport implements ApiTransport {
  readonly lifecycle = new EventTarget();
  #client?: IrohClient;
  #denied?: Error;
  #pending?: Promise<void>;
  #timer?: ReturnType<typeof setTimeout>;
  #recheck?: ReturnType<typeof setTimeout>;
  #delay = retryFirst;
  #state: LinkState = 'connecting';
  #closed = false;
  #peers = new Set<IrohTransport>();
  #route?: { host: string; parent: IrohTransport };
  readonly #again = () => this.retry();

  constructor(
    readonly signerId: string,
    private readonly onState?: (state: LinkState) => void,
  ) {
    window.addEventListener('online', this.#again);
  }

  /** A direct connection from this pairing, never from another peer. */
  peer(endpoint: string, relay: string): IrohTransport {
    if (this.#closed || this.#route) throw new Error('Pairing unavailable');
    const peer = new IrohTransport(this.signerId);
    const host = JSON.stringify({ v: 1, endpoint_id: endpoint, relay });
    peer.#route = { host, parent: this };
    this.#peers.add(peer);
    peer.retry();
    return peer;
  }

  #report(state: LinkState) {
    if (this.#state === state) return;
    this.#state = state;
    this.onState?.(state);
    if (state === 'connected') this.#notifyConnected();
  }

  #notifyConnected() {
    this.lifecycle.dispatchEvent(new Event('connected'));
  }

  retry() {
    if (
      !this.#closed &&
      !this.#client &&
      !this.#pending &&
      this.#state !== 'revoked' &&
      this.#state !== 'invalid-pairing'
    )
      this.#connect();
  }

  close() {
    this.#closed = true;
    for (const peer of this.#peers) peer.close();
    if (this.#route) this.#route.parent.#peers.delete(this);
    window.removeEventListener('online', this.#again);
    clearTimeout(this.#timer);
    clearTimeout(this.#recheck);
    this.#client?.close();
    this.#client = undefined;
  }

  /** Uses `client`, a connection through a relay this browser moved to. */
  adopt(client: IrohClient) {
    if (this.#closed || this.#route) {
      client.close();
      return;
    }
    clearTimeout(this.#timer);
    const previous = this.#client;
    this.#use(client);
    previous?.close();
  }

  #use(client: IrohClient) {
    this.#client = client;
    this.#denied = undefined;
    this.#delay = retryFirst;
    this.#report('connected');
    void client.closed().then(() => this.#lost(client));
    this.recheck();
  }

  /**
   * Asks the computer, over the connection in use, what became of a staged
   * relay move, and asks again every `recheckMs` while it still waits. Over
   * the old relay that only reads the outcome; a reconnect through the new
   * relay settles it. Screens hear of a settled move as a reconnect.
   */
  recheck = (announce = false) => {
    clearTimeout(this.#recheck);
    const client = this.#client;
    if (this.#route || this.#closed || !client) return;
    void readSigner(this.signerId)
      .then(async ({ moving }) => {
        if (this.#client !== client) return;
        if (!moving) {
          if (announce) this.#notifyConnected();
          return;
        }
        const outcome = await settleMove(this.signerId, client, moving);
        if (this.#client !== client) return;
        if (outcome === 'moved' || outcome === 'unchanged')
          this.#notifyConnected();
        else this.#recheck = setTimeout(() => this.recheck(), recheckMs);
      })
      .catch(() => {});
  };

  #connect() {
    clearTimeout(this.#timer);
    if (this.#state !== 'other-version') this.#report('connecting');
    this.#pending = this.#reach()
      .then((client) => {
        if (this.#closed || this.#client) {
          client.close();
          return;
        }
        this.#use(client);
      })
      .catch((error: unknown) => {
        if (this.#closed) return;
        if (invalidCredential(error)) return this.#report('invalid-pairing');
        if (error instanceof Error && grantDenied(error)) this.#denied = error;
        // A peer may not have received this signer yet. Only the primary
        // can revoke the pairing or trigger a page reload.
        if (!this.#route) {
          if (grantDenied(error)) return this.#report('revoked');
          if (protocolMismatch(error) && reloadForProtocol()) return;
        }
        this.#reconnect(protocolMismatch(error) ? 'other-version' : 'offline');
      })
      .finally(() => (this.#pending = undefined));
  }

  /**
   * A connection through the saved relay, or, while a relay move's outcome
   * is unknown, through the relay it moved to. A move the computer
   * committed after its answer was lost closed the old relay, so only the
   * new one reaches the computer then, and the confirmation repeated there
   * saves it. Over the saved relay, the computer says whether the move still
   * waits, so a move it dropped is forgotten.
   */
  async #reach(): Promise<IrohClient> {
    const { moving, sign } = await readSigner(this.signerId);
    if (this.#route) {
      const module = await loadIroh();
      if (this.#closed) throw new Error('Pairing closed');
      return module.connect(this.#route.host, this.signerId, async (proof) => {
        if (this.#closed) throw new Error('Pairing closed');
        return sign(proof);
      });
    }
    try {
      return await connectSigner(this.signerId);
    } catch (error) {
      if (
        !moving ||
        grantDenied(error) ||
        invalidCredential(error) ||
        protocolMismatch(error)
      )
        throw error;
      const client = await connectSigner(this.signerId, moving.relay).catch(
        () => {
          throw error;
        },
      );
      const outcome = await settleMove(this.signerId, client, moving);
      if (outcome === 'unchanged' || outcome === 'pending') {
        client.close();
        throw error;
      }
      return client;
    }
  }

  #reconnect(state: 'offline' | 'other-version' = 'offline') {
    this.#report(state);
    this.#timer = setTimeout(this.#again, this.#delay);
    this.#delay = Math.min(retryMost, this.#delay * 2);
  }

  #lost(client: IrohClient) {
    if (this.#closed || this.#client !== client) return;
    this.#client = undefined;
    client.close();
    this.#reconnect();
  }

  #available(): IrohClient {
    // Reconnecting never reissues an API operation.
    if (this.#denied) throw this.#denied;
    if (!this.#client) throw new Error('Not connected to your computer.');
    return this.#client;
  }

  fetch(path: string, init: RequestInit): Promise<Response> {
    return requestOver(() => this.#available(), path, init);
  }

  socket(path: string): ApiSocket {
    return new PairedSocket(() => this.#available().socket(path));
  }
}

/** One request over the connection `client` gives once the body is read. */
async function requestOver(
  client: () => IrohClient,
  path: string,
  init: RequestInit,
): Promise<Response> {
  // Request normalizes headers and preserves the content type of a Blob.
  const input = new Request(new URL('/api', location.origin), init);
  // Read the bytes without looking at `Request.body` first. Firefox does
  // not have that property, so a check on it would drop every body there.
  const body = new Uint8Array(await input.arrayBuffer());
  input.signal.throwIfAborted();
  const request = client().request(
    input.method,
    path,
    JSON.stringify([...input.headers]),
    body,
  );
  return fetchResponse(request, input);
}

async function fetchResponse(
  request: IrohRequest,
  input: Request,
): Promise<Response> {
  const signal = input.signal;
  let stopReading: (() => void) | undefined;
  let finished = false;
  function finish() {
    if (finished) return;
    finished = true;
    signal.removeEventListener('abort', abort);
    request.cancel();
  }
  function abort() {
    stopReading?.();
    finish();
  }
  signal.addEventListener('abort', abort, { once: true });
  try {
    signal.throwIfAborted();
    const { status, headers } = JSON.parse(await request.response()) as {
      status: number;
      headers: [string, string][];
    };
    signal.throwIfAborted();
    if (input.method === 'HEAD' || [204, 205, 304].includes(status)) {
      finish();
      return new Response(null, { status, headers });
    }
    const body = new ReadableStream<Uint8Array>(
      {
        start(controller) {
          stopReading = () => controller.error(signal.reason);
        },
        async pull(controller) {
          try {
            const chunk = await request.read();
            if (finished) return;
            if (chunk) controller.enqueue(chunk);
            else {
              stopReading = undefined;
              finish();
              controller.close();
            }
          } catch (error) {
            stopReading = undefined;
            if (finished) return;
            finish();
            controller.error(error);
          }
        },
        cancel() {
          stopReading = undefined;
          finish();
        },
      },
      { highWaterMark: 0 },
    );
    return new Response(body, { status, headers });
  } catch (error) {
    finish();
    signal.throwIfAborted();
    throw error;
  }
}

class PairedSocket implements ApiSocket {
  readyState: number = WebSocket.CONNECTING;
  onopen: ApiSocket['onopen'] = null;
  onmessage: ApiSocket['onmessage'] = null;
  onerror: ApiSocket['onerror'] = null;
  onclose: ApiSocket['onclose'] = null;

  #socket?: IrohSocket;
  #send = Promise.resolve();
  #queuedBytes = 0;

  constructor(open: () => IrohSocket) {
    // Give callers the same opportunity to attach handlers as a WebSocket.
    queueMicrotask(() => void this.#run(open));
  }

  async #run(open: () => IrohSocket) {
    try {
      if (this.readyState !== WebSocket.CONNECTING) return;
      const socket = open();
      this.#socket = socket;
      await socket.ready();
      if (this.readyState !== WebSocket.CONNECTING) return;
      this.readyState = WebSocket.OPEN;
      this.onopen?.();
      while (this.readyState === WebSocket.OPEN) {
        const data = await socket.read();
        if (this.readyState !== WebSocket.OPEN) return;
        if (data === undefined) {
          this.close();
          return;
        }
        this.onmessage?.(
          new MessageEvent('message', {
            data: typeof data === 'string' ? data : data.buffer,
          }),
        );
      }
    } catch {
      this.#fail();
    }
  }

  send(data: string | ArrayBuffer | ArrayBufferView) {
    if (this.readyState !== WebSocket.OPEN || !this.#socket) return;
    const bytes = typeof data === 'string' ? data.length * 3 : data.byteLength;
    if (this.#queuedBytes + bytes > maximumQueuedBytes) {
      this.#fail();
      return;
    }
    this.#queuedBytes += bytes;
    const message =
      typeof data === 'string'
        ? data
        : data instanceof ArrayBuffer
          ? new Uint8Array(data.slice(0))
          : new Uint8Array(
              data.buffer,
              data.byteOffset,
              data.byteLength,
            ).slice();
    const socket = this.#socket;
    this.#send = this.#send
      .then(async () => {
        if (this.readyState === WebSocket.OPEN) await socket.send(message);
      })
      .catch(() => this.#fail())
      .finally(() => (this.#queuedBytes -= bytes))
      .then(() => {});
  }

  #fail() {
    if (this.readyState === WebSocket.CLOSED) return;
    this.onerror?.();
    this.close();
  }

  close() {
    if (this.readyState === WebSocket.CLOSED) return;
    this.readyState = WebSocket.CLOSED;
    this.#socket?.close();
    // Like a native socket, deliver the close event after the current callback.
    queueMicrotask(() => this.onclose?.());
  }
}
