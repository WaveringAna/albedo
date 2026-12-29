import {
  pairedDirectory,
  readSigner,
  savePairedDirectory,
} from './pairing-key';
import { SvelteMap, SvelteSet } from 'svelte/reactivity';
import { replicaIndex, type Copy } from './replicas';
import {
  ApiError,
  apiClient,
  listGlobalExtensions,
  type Session,
} from '../api';
import { eventStream, type CollectionEvent } from '../api/stream';
import {
  apiFetch,
  defaultHome,
  pairHome,
  apiHome,
  forgetHome,
  pairedTransport,
  sessionKey,
  sessionTarget,
} from '../api/transport';
import { sessionRecords } from '../transcript/session-records.svelte';

type Access = 'checking' | 'online' | 'offline' | 'refused';

// Do not undo a refusal just because a subsequent retry lost the network.
function unavailable(error: unknown, prior: Access): Access {
  if (prior === 'refused') return prior;
  if (error instanceof Error && error.name === 'IrohGrantDenied')
    return 'refused';
  if (error instanceof ApiError && error.status < 500) return 'refused';
  return 'offline';
}

type Machine = { id: string; name: string; endpoint?: string; relay?: string };
type Index = { self?: Machine; peers: Machine[] };
type Read = (signal: AbortSignal, machine: string) => Promise<Session[]>;
type Apply = (events: CollectionEvent[], machine: string) => void;

// A peer may be unreachable even when discovery works. Its own reads decide
// availability, and never delay or cancel a different machine's refresh.
class Peer {
  name = $state('');
  access = $state<Access>('checking');
  offline = $derived(this.access === 'offline' || this.access === 'refused');
  services = $state.raw(new Set<string>());
  #inventoryAt = -Infinity;
  #timer?: ReturnType<typeof setTimeout>;
  #inflight?: AbortController;
  #stop: () => void;
  #streaming = false;

  constructor(
    readonly id: string,
    readonly read: Read,
    apply: Apply,
  ) {
    this.#stop = eventStream(apiHome(id)).followSessions(
      (events) => apply(events, id),
      (connected) => {
        if (connected === this.#streaming) return;
        this.#streaming = connected;
        this.later();
      },
    );
    void this.refresh();
  }

  later(ms = 150) {
    clearTimeout(this.#timer);
    this.#timer = setTimeout(() => this.refresh(), ms);
  }

  async refresh() {
    clearTimeout(this.#timer);
    this.#inflight?.abort();
    if (document.hidden) return;
    const request = (this.#inflight = new AbortController());
    try {
      const signal = AbortSignal.any([
        request.signal,
        AbortSignal.timeout(12000),
      ]);
      if (performance.now() - this.#inventoryAt > 60000) {
        void listGlobalExtensions(signal, this.id).then(
          (items) => {
            if (signal.aborted) return;
            this.services = new Set(
              items
                .filter((item) => item.enabled && !item.quarantined)
                .map((item) => item.id),
            );
            this.#inventoryAt = performance.now();
          },
          () => {},
        );
      }
      const list = await this.read(signal, this.id);
      if (request.signal.aborted) return;
      sessionRecords.remote.set(this.id, list);
      this.access = 'online';
    } catch (error) {
      if (request.signal.aborted) return;
      this.access = unavailable(error, this.access);
    }
    this.later(this.#streaming && !this.offline ? 60000 : 10000);
  }

  stop() {
    this.#stop();
    clearTimeout(this.#timer);
    this.#inflight?.abort();
    sessionRecords.remote.delete(this.id);
    forgetHome(this.id);
  }
}

export class Mesh {
  local = $state('');
  localId = $state('');
  primary = $state<Access>('checking');
  peers = new SvelteMap<string, Peer>();
  #timer?: ReturnType<typeof setTimeout>;
  #discovering = false;
  #primary?: typeof defaultHome;

  #denied = new SvelteSet<string>();
  #indexes = new SvelteMap<string, Copy[]>();
  #available = $derived.by(() => {
    const found = new Map<string, Copy>();
    for (const copies of this.#indexes.values()) {
      for (const copy of copies) {
        if (this.#denied.has(copy.id)) continue;
        const previous = found.get(copy.id);
        if (!previous || copy.synced_at > previous.synced_at)
          found.set(copy.id, copy);
      }
    }
    return found;
  });

  get copies() {
    if (this.#primary && this.#primary !== defaultHome)
      return new Map<string, Copy>();
    return this.#available;
  }

  primaryFailed(error: unknown) {
    this.primary = unavailable(error, this.primary);
  }

  observeAccess() {
    const reads = new WeakMap<Request, typeof defaultHome>();
    apiClient.use({
      onRequest: ({ request }) => {
        if (request.method === 'GET') reads.set(request, defaultHome);
      },
      onResponse: ({ request, response }) => {
        if (reads.get(request) !== defaultHome) return;
        const path = request.url.split('?')[0];
        const key = /^\/api\/sessions\/([^/]+)(?:\/history)?$/.exec(path)?.[1];
        if (!key) return;
        if (response.ok) this.#denied.delete(key);
        else if ([401, 403, 404, 410].includes(response.status))
          this.#denied.add(key);
      },
    });
  }

  // A copy uses the owner's ordinary board key. Only replica reads use the
  // holder, never live operations, drafts or the session list.
  watchCopies() {
    const local = this.localId;
    const generation = defaultHome;
    if (!local || this.primary === 'refused') return;
    const sources: string[] = [];
    const offline = new Set<string>();
    if (this.primary === 'offline') offline.add(local);
    if (this.primary === 'online') sources.push('');
    for (const [id, peer] of this.peers) {
      if (peer.access === 'offline') offline.add(id);
      if (peer.access === 'online') sources.push(id);
    }
    if (!offline.size || !sources.length) return;

    let stop: AbortController | undefined;
    const refresh = () => {
      stop?.abort();
      if (document.hidden || generation !== defaultHome) return;
      stop = new AbortController();
      for (const source of sources)
        void this.#readCopies(source, local, offline, stop.signal);
    };
    refresh();
    const timer = setInterval(refresh, 30000);
    document.addEventListener('visibilitychange', refresh);
    return () => {
      stop?.abort();
      clearInterval(timer);
      document.removeEventListener('visibilitychange', refresh);
      this.#indexes.clear();
    };
  }

  async #readCopies(
    holder: string,
    local: string,
    offline: Set<string>,
    stop: AbortSignal,
  ) {
    const signal = AbortSignal.any([stop, AbortSignal.timeout(10000)]);
    try {
      const home = apiHome(holder);
      const index = await replicaIndex(home, signal);
      signal.throwIfAborted();
      if (home !== apiHome(holder)) return;
      // Preserve the open page and its scroll position on an unchanged poll.
      const previous = new Map(
        this.#indexes.get(holder)?.map((copy) => [copy.id, copy]),
      );
      const copies: Copy[] = [];
      for (const row of index.replicas) {
        if (row.read_only !== true || !offline.has(row.owner)) continue;
        if (!Number.isFinite(new Date(row.synced_at * 1000).getTime()))
          continue;
        if (!/^[\w-]+$/.test(row.session)) continue;
        const id = sessionKey(
          row.owner === local ? '' : row.owner,
          row.session,
        );
        const prior = previous.get(id);
        const same =
          prior?.synced_at === row.synced_at &&
          prior.high_water === row.high_water;
        copies.push(same ? prior : { ...row, holder, id, home });
      }
      this.#indexes.set(holder, copies);
    } catch {
      if (!stop.aborted) this.#indexes.delete(holder);
    }
  }

  blocked(key: string) {
    const { machine } = sessionTarget(key);
    if (this.peers.size && this.#denied.has(key)) return true;
    if (machine) return this.peers.get(machine)?.offline ?? true;
    return (
      this.peers.size > 0 &&
      (this.primary === 'offline' || this.primary === 'refused')
    );
  }

  saved(query: string) {
    const text = query.trim().toLowerCase();
    return [...this.copies.values()].filter(
      (copy) =>
        !text || this.title(copy.id, copy.name).toLowerCase().includes(text),
    );
  }

  label(machine: string) {
    if (!machine) {
      if (!this.peers.size) return '';
      return this.primary === 'offline'
        ? `${this.local} · offline`
        : this.local;
    }
    const peer = this.peers.get(machine);
    if (!peer) return `${machine.slice(0, 8)} · unavailable`;
    if (peer.access === 'refused') return `${peer.name} · unavailable`;
    return peer.offline ? `${peer.name} · offline` : peer.name;
  }

  title(key: string, name?: string) {
    const label = this.label(sessionTarget(key).machine);
    return (label ? `${label} · ` : '') + (name || 'untitled session');
  }

  #apply({ self, peers }: Index, read: Read, apply: Apply) {
    const ids = new Set(peers.map((peer) => peer.id));
    for (const [id, peer] of this.peers) {
      if (ids.has(id)) continue;
      peer.stop();
      this.peers.delete(id);
    }
    this.local = self?.name ?? 'local';
    this.localId = self?.id ?? '';
    for (const { id, name, endpoint, relay } of peers) {
      if (id === self?.id || !/^[0-9a-f]{64}$/.test(id)) continue;
      if (pairedTransport()) {
        if (!endpoint || !relay) {
          this.peers.get(id)?.stop();
          this.peers.delete(id);
          continue;
        }
        pairHome(id, endpoint, relay);
      }
      const peer = this.peers.get(id) ?? new Peer(id, read, apply);
      peer.name = name;
      this.peers.set(id, peer);
    }
  }

  #again: (() => Promise<void>) | undefined;

  /** Reads the linked computers again now, once something has listed them. */
  async refresh() {
    await this.#again?.();
  }

  async discover(read: Read, apply: Apply) {
    this.#again = () => this.discover(read, apply);
    if (this.#discovering) return;
    clearTimeout(this.#timer);
    if (document.hidden) return;
    this.#discovering = true;
    const primary = defaultHome;
    const signer = primary.transport?.signerId;
    try {
      if (this.#primary !== primary) {
        this.#denied.clear();
        this.#indexes.clear();
        this.primary = 'checking';
        this.#apply({ peers: [] }, read, apply);
        this.#primary = primary;
        if (signer) {
          const saved = await readSigner(signer);
          if (primary !== defaultHome) return;
          if (saved.directory) this.#apply(saved.directory, read, apply);
        }
      }
      const response = await apiFetch(
        signer ? '/api/server/mesh/machines' : '/api/mesh/machines',
        {
          signal: AbortSignal.timeout(5000),
          cache: 'no-store',
        },
      );
      if (primary !== defaultHome) return;
      if ([401, 403].includes(response.status)) this.primary = 'refused';
      if (signer && response.status === 404) {
        this.#apply({ peers: [] }, read, apply);
        await savePairedDirectory(signer, undefined);
        return;
      }
      if (!response.ok) return;
      const body = await response.json();
      if (primary !== defaultHome) return;
      if (signer) {
        const index = pairedDirectory(body);
        if (!index) return;
        this.#apply(index, read, apply);
        await savePairedDirectory(signer, index);
      } else this.#apply(body, read, apply);
    } catch {
      // An older gateway has no index. A failed read does not revoke a peer.
    } finally {
      this.#discovering = false;
      this.#timer = setTimeout(() => this.discover(read, apply), 30000);
    }
  }
}

export const mesh = new Mesh();
