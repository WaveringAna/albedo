// Keep the gateway's HTTP and WebSocket behavior behind the same entry points
// used by a paired page. Only pairing installs an alternate transport.
export interface ApiSocket {
  readyState: number;
  onopen: (() => void) | null;
  onmessage: ((event: MessageEvent) => void) | null;
  onerror: (() => void) | null;
  onclose: (() => void) | null;
  send(data: string | ArrayBuffer | ArrayBufferView): void;
  close(): void;
}

export interface ApiTransport {
  /** Dispatch `connected` when this transport becomes available. */
  readonly lifecycle?: EventTarget;
  fetch(path: string, init: RequestInit): Promise<Response>;
  socket(path: string): ApiSocket;
}

/** Bind requests and retries to this transport, or to the local gateway. */
export function createApiHome(transport?: ApiTransport) {
  const lifecycle = transport?.lifecycle ?? new EventTarget();

  function onApiReconnect(fn: () => void) {
    lifecycle.addEventListener('connected', fn);
    return () => lifecycle.removeEventListener('connected', fn);
  }

  function notifyApiConnected() {
    lifecycle.dispatchEvent(new Event('connected'));
  }

  let opening: { ready: Promise<void>; release: () => void } | undefined;

  /**
   * Chats mounted together give history this home's connection until the first
   * frame or 500 ms. Other homes use their own connections and never wait.
   */
  function prioritizeHistory(): (() => void) | undefined {
    if (!transport) return;
    if (opening) return opening.release;
    let resume!: () => void;
    const ready = new Promise<void>((resolve) => (resume = resolve));
    const release = () => {
      if (opening?.ready !== ready) return;
      clearTimeout(timer);
      opening = undefined;
      resume();
    };
    const timer = setTimeout(release, 500);
    opening = { ready, release };
    return release;
  }

  function apiFetch(url: string, init: RequestInit = {}): Promise<Response> {
    if (!transport) return fetch(url, init);
    if (!url.startsWith('/api/')) throw new Error('Invalid Albedo API path');
    const path = url.slice(4);
    if (
      opening &&
      (init.method ?? 'GET').toUpperCase() === 'GET' &&
      !/^\/sessions\/[^/]+\/history(?:\/content)?(?:\?|$)/.test(path)
    ) {
      return opening.ready.then(() => {
        init.signal?.throwIfAborted();
        return transport.fetch(path, init);
      });
    }
    return transport.fetch(path, init);
  }

  function openApiSocket(path: string): ApiSocket {
    if (transport) return transport.socket(path);
    const scheme = location.protocol === 'https:' ? 'wss:' : 'ws:';
    const socket = new WebSocket(`${scheme}//${location.host}/api${path}`);
    socket.binaryType = 'arraybuffer';
    // The transport reports the same events for both socket implementations.
    return socket as ApiSocket;
  }

  return {
    transport,
    prioritizeHistory,
    apiFetch,
    openApiSocket,
    onApiReconnect,
    notifyApiConnected,
  } as const;
}

export type ApiHome = ReturnType<typeof createApiHome>;
export let defaultHome = createApiHome();

export function installApiTransport(value: ApiTransport) {
  defaultHome = createApiHome(value);
}

/** Whether requests go through a paired connection instead of the gateway. */
export function pairedTransport(): boolean {
  return defaultHome.transport !== undefined;
}

/** See `ApiHome.prioritizeHistory`. */
export function prioritizeHistory() {
  return defaultHome.prioritizeHistory();
}

export function onApiReconnect(fn: () => void) {
  return defaultHome.onApiReconnect(fn);
}

export function notifyApiConnected() {
  defaultHome.notifyApiConnected();
}

export function apiFetch(url: string, init?: RequestInit) {
  return defaultHome.apiFetch(url, init);
}

export function openApiSocket(path: string) {
  return defaultHome.openApiSocket(path);
}
