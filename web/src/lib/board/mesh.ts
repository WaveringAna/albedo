import type { components } from '../api.gen';
import { apiFetch } from '../api/transport';
import { boardOf } from './board.svelte';
import { canonical, profile, type Shared } from './storage';
import { publish, restore, uuid } from './wire';

interface Catalogue {
  entries: { id: string; name: string; localOnly?: boolean }[];
  nameOf(id: string): string;
  placeholder(id: string): boolean;
  promote(id: string): void;
  deletedElsewhere(id: string, edited: boolean): void;
  receive(
    id: string,
    name: string,
    base: Shared | undefined,
    layout: Shared,
  ): boolean;
}

type Index = components['schemas']['MeshBoards'];
type Head = components['schemas']['MeshBoardHead'];
type Value = { name: string; layout: Shared };
type Revision = Head & { value: Value | null };
const url = '/api/server/mesh/boards';
const owner = `${profile}albedo.board.mesh`;
const baseline = (id: string) => `${owner}:${id}`;
const deleting = (id: string) => `${owner}.delete:${id}`;
const endpoint = /^[0-9a-f]{64}$/;
const bytes = (text: string) => new TextEncoder().encode(text).length;

/** Only explicit deletion queues a tombstone. Missing tabs are not deletion requests. */
export function queueDeletion(id: string) {
  if (localStorage.getItem(baseline(id)))
    localStorage.setItem(deleting(id), '1');
}

/** One writer at a time on this page. Edits remain in the normal board store until acknowledged. */
export class BoardSync {
  #stop = new AbortController();
  #seen = new Map<string, string>();
  #next = 0;
  #requests = 0;

  // Another tab can advance the stored checkpoint before this page sees the change.
  #bases = new Map<string, Revision>();
  constructor(private boards: Catalogue) {}

  #base(id: string) {
    if (!this.#bases.has(id)) {
      const saved = localStorage.getItem(baseline(id));
      if (saved && saved !== 'null') this.#bases.set(id, JSON.parse(saved));
    }
    return this.#bases.get(id);
  }

  #remember(record: Revision) {
    localStorage.setItem(baseline(record.id), JSON.stringify(record));
    this.#bases.set(record.id, record);
  }

  start() {
    let timer: ReturnType<typeof setTimeout>;
    let running = false;
    const poll = async () => {
      if (running || document.hidden || this.#stop.signal.aborted) return;
      clearTimeout(timer);
      running = true;
      let delay = 30000;
      try {
        if (await this.round()) delay = 3000;
      } catch {
        // Offline or disconnected. The next index read checks for an uncertain write.
      } finally {
        running = false;
        if (!this.#stop.signal.aborted) timer = setTimeout(poll, delay);
      }
    };
    document.addEventListener('visibilitychange', poll);
    void poll();
    return () => {
      this.#stop.abort();
      clearTimeout(timer);
      document.removeEventListener('visibilitychange', poll);
    };
  }

  async #request(path: string, body?: string) {
    const signal = AbortSignal.any([
      this.#stop.signal,
      AbortSignal.timeout(10000),
    ]);
    const response = await apiFetch(path, {
      cache: 'no-store',
      signal,
      ...(body && {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body,
      }),
    });
    if (!response.ok) return null;
    const result = await response.json();
    signal.throwIfAborted();
    return result;
  }

  async round() {
    const index: Index | null = await this.#request(url);
    if (!index || !endpoint.test(index.mesh) || !endpoint.test(index.self))
      return false;
    const binding = `${index.mesh}:${index.self}`;
    const bound = localStorage.getItem(owner);
    if (bound && bound !== binding) return false;
    if (!bound) localStorage.setItem(owner, binding);
    const heads = new Map(index.boards.map((head) => [head.id, head]));
    const entries = new Map(
      this.boards.entries.map((entry) => [entry.id, entry]),
    );
    const ids = [...new Set([...heads.keys(), ...entries.keys()])];
    this.#requests = 0;
    for (let count = 0; count < ids.length && this.#requests < 8; count++) {
      this.#next %= ids.length;
      const id = ids[this.#next++];
      if (!uuid.test(id) || entries.get(id)?.localOnly) continue;
      if (this.#stop.signal.aborted) return false;
      try {
        await this.#sync(index, id, heads.get(id), entries.get(id)?.name);
      } catch {
        // A malformed or oversized board cannot block the others.
      }
    }
    return true;
  }

  async #sync(index: Index, id: string, head?: Head, name?: string) {
    const { mesh, self } = index;
    const shared = boardOf(id)?.shared;
    const pending = localStorage.getItem(deleting(id));
    if (head?.deleted) {
      if (name) {
        const mine = shared?.snapshot();
        if (!mine || Object.keys(mine.away).length) return;
        const current = { name, layout: publish(mine, self) };
        this.boards.deletedElsewhere(
          id,
          canonical(current) !== canonical(this.#base(id)?.value),
        );
      }
      if (pending || name) {
        localStorage.removeItem(deleting(id));
        localStorage.removeItem(baseline(id));
      }
      this.#seen.delete(id);
      this.#bases.delete(id);
      return;
    }
    if (pending) {
      if (!head) return;
      this.#requests++;
      await this.#request(
        `${url}/${id}`,
        JSON.stringify({ mesh, self, base: head.revision, value: null }),
      );
      return;
    }
    const signature = `${head?.revision}:${shared?.version}:${name}`;
    if (this.#seen.get(id) === signature) return;
    const base = this.#base(id);
    if (head && (!name || head.revision !== base?.revision)) {
      if (Object.keys(boardOf(id)?.away ?? {}).length) return;
      return this.#pull(head, self, base?.value);
    }
    if (!name || !shared || this.boards.placeholder(id)) return;
    if (!head && base) return; // This replica has not caught up yet.
    const layout = shared.snapshot();
    if (!layout || Object.keys(layout.away).length) return;
    const value = { name, layout: publish(layout, self) };
    if (canonical(value) === canonical(base?.value)) {
      this.#seen.set(id, signature);
      return;
    }
    if (bytes(name) > 1024 || bytes(JSON.stringify(value)) > 512 * 1024) return;
    this.boards.promote(id);
    const body = JSON.stringify({
      mesh,
      self,
      base: head?.revision ?? null,
      value,
    });
    this.#requests++;
    // A delete during an unacknowledged creation still needs to reach the mesh.
    if (!head) localStorage.setItem(baseline(id), 'null');
    const saved: Revision | null = await this.#request(`${url}/${id}`, body);
    // A conflict leaves the checkpoint alone: the next round fetches and merges the new head.
    if (saved?.id === id && saved.value) this.#remember(saved);
  }

  async #pull(head: Head, self: string, base?: Value | null) {
    const { id } = head;
    this.#requests++;
    const remote: Revision | null = await this.#request(`${url}/${id}`);
    if (remote?.id !== id || remote.revision !== head.revision || !remote.value)
      return;
    if (localStorage.getItem(deleting(id))) return;
    const current = this.boards.nameOf(id);
    const renamed = current && base && current !== base.name;
    const root = boardOf(id)?.root;
    const layout = restore(remote.value.layout, self, root);
    const before = base && restore(base.layout, self, root);
    if (
      this.boards.receive(
        id,
        renamed ? current : remote.value.name,
        before ?? undefined,
        layout,
      )
    )
      this.#remember(remote);
  }
}
