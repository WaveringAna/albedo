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
  readonly signerId?: string;
  peer?(endpoint: string, relay: string): ApiTransport;
  close?(): void;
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
  for (const machine of new Set([...direct.keys(), ...peers.keys()]))
    forgetHome(machine);
  defaultHome = createApiHome(value);
}

/** Whether requests go through a paired connection instead of the gateway. */
export function pairedTransport(): boolean {
  return defaultHome.transport !== undefined;
}

export function onApiReconnect(fn: () => void) {
  return defaultHome.onApiReconnect(fn);
}

export function notifyApiConnected() {
  defaultHome.notifyApiConnected();
}

// Keep single-home board keys unchanged. The separator survives URL encoding
// and cannot occur in a daemon session id.
const machineId = /^[0-9a-f]{64}$/;
const peers = new Map<string, ApiHome>();

export function sessionKey(machine: string, id: string): string {
  if (!machine) return id;
  if (!machineId.test(machine) || !/^[\w-]+$/.test(id))
    throw new Error('Invalid machine or session id');
  return `${machine}~${id}`;
}

export function sessionTarget(key: string) {
  const at = key.indexOf('~');
  if (at < 0) return { machine: '', id: key };
  const machine = key.slice(0, at);
  const id = key.slice(at + 1);
  if (sessionKey(machine, id) !== key) throw new Error('Invalid session key');
  return { machine, id };
}

export function gatewayPath(machine: string, path: string) {
  if (!machineId.test(machine)) throw new Error('Machine unavailable');
  const prefix = `/mesh/homes/${machine}/`;
  const route = prefix + path.slice(1);
  if (
    !path.startsWith('/') ||
    !new URL(route, 'http://gateway').pathname.startsWith(prefix)
  )
    throw new Error('Invalid machine path');
  return route;
}

type Direct = { endpoint: string; relay: string; link: ApiTransport };
const direct = new Map<string, Direct>();

export function pairHome(machine: string, endpoint: string, relay: string) {
  const parent = defaultHome.transport;
  if (!parent?.peer || !machineId.test(machine) || !machineId.test(endpoint))
    throw new Error('Invalid peer');
  const current = direct.get(machine);
  if (current?.endpoint === endpoint && current.relay === relay) return;
  const link = parent.peer(endpoint, relay);
  const home = apiHome(machine);
  direct.set(machine, { endpoint, relay, link });
  link.lifecycle?.addEventListener('connected', () => {
    if (direct.get(machine)?.link === link) home.notifyApiConnected();
  });
  current?.link.close?.();
}

export function forgetHome(machine: string) {
  const current = direct.get(machine);
  direct.delete(machine);
  peers.delete(machine);
  current?.link.close?.();
}

function connected(machine: string, parent: ApiHome) {
  const link = direct.get(machine)?.link;
  if (parent !== defaultHome || !link) throw new Error('Machine unavailable');
  return link;
}

export function apiHome(machine: string): ApiHome {
  if (!machine) return defaultHome;
  let home = peers.get(machine);
  if (!home) {
    const gateway = defaultHome;
    home = gateway.transport
      ? createApiHome({
          fetch: async (path, init) =>
            connected(machine, gateway).fetch(path, init),
          socket: (path) => connected(machine, gateway).socket(path),
        })
      : createApiHome({
          fetch: (path, init) =>
            gateway.apiFetch(`/api${gatewayPath(machine, path)}`, {
              ...init,
              redirect: 'error',
            }),
          socket: (path) => gateway.openApiSocket(gatewayPath(machine, path)),
        });
    peers.set(machine, home);
  }
  return home;
}

/** Gives a chat's history priority on `machine`'s connection. */
export function prioritizeHistory(machine = '') {
  return apiHome(machine).prioritizeHistory();
}

export function apiFetch(url: string, init?: RequestInit) {
  // Hydrated media may carry the gateway spelling even on a paired page.
  if (pairedTransport() && url.startsWith('/api/mesh/homes/')) {
    const match = /^\/api\/mesh\/homes\/([0-9a-f]{64})(\/.*)$/.exec(url);
    if (!match) throw new Error('Invalid peer URL');
    return apiHome(match[1]).apiFetch('/api' + match[2], init);
  }
  // Both core and extension session routes carry the session in the path.
  const match =
    /^(\/api\/(?:extensions\/[\w-]+\/)?sessions\/)([^/?]+)(.*)$/.exec(url);
  if (match && match[2].includes('~')) {
    const { machine, id } = sessionTarget(match[2]);
    return apiHome(machine).apiFetch(match[1] + id + match[3], init);
  }
  return defaultHome.apiFetch(url, init);
}
