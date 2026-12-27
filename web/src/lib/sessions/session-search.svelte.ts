import { untrack } from 'svelte';
import { listSessions, type Session } from '../api';
import {
  appliedFilter,
  filterKey,
  sameFilter,
  type SessionFilter,
} from '../api/session-filter';
import { sessions } from './sessions.svelte';

type Cursors = Map<string, string | null>;
const PAGE = 50;
const SETTLE_MS = 150;

/** What a query asks the daemon for: its filter tokens and its text. */
type Asked = { filter: SessionFilter; search: string };

/**
 * The sessions a query asks for. The shared list already holds the default
 * filter's sessions, so it serves a query that names nothing else; otherwise
 * the daemon is asked, a page at a time, with the filter and the text. Make
 * one in a component's setup, with the filter and text its query holds.
 */
export class SessionSearch {
  #found = $state.raw<Session[]>([]);
  #next = $state.raw<Cursors | null>(null);
  #settling = $state(false);
  #fetching = $state(false);
  #typed: () => SessionFilter;
  #text: () => string;
  #wanted = $derived.by(() => {
    const search = this.#text().trim();
    // A search drops the saved browse defaults; only typed tokens narrow it.
    const filter = appliedFilter(sessions.defaults, this.#typed(), search);
    return sameFilter(filter, sessions.defaults) && !search
      ? null
      : { filter, search };
  });
  #key = $derived(
    this.#wanted
      ? `${filterKey(this.#wanted.filter)}&search=${this.#wanted.search}`
      : '',
  );
  #inflight: AbortController | undefined;
  #answered = $state.raw({ key: '', text: '' });
  /** Whether the daemon holds matches beyond those shown. */
  more = $derived(this.#next !== null);
  loading = $derived(this.#settling || this.#fetching);
  items = $derived(this.#wanted ? this.#found : sessions.all);
  /** The search text `items` answer: the last query's while a new one settles. */
  text = $derived(this.#wanted ? this.#answered.text : '');
  /** Whether `items` answer the query as it stands. */
  current = $derived(this.#answered.key === this.#key);
  /** Whether the last read failed, until the next one succeeds or the query changes. */
  failed = $state(false);

  constructor(typed: () => SessionFilter, text: () => string = () => '') {
    this.#typed = typed;
    this.#text = text;
    let shown = '';
    $effect(() => {
      const key = this.#key;
      const asked = untrack(() => this.#wanted);
      void sessions.revision;
      void sessions.mesh.peers.size;
      // Keep the results on screen while a changed query settles; the next
      // page is no longer the same query's, so paging waits for its first.
      if (key !== shown) {
        shown = key;
        this.#next = null;
        this.failed = false;
      }
      if (!asked) {
        this.#settling = false;
        this.#fetching = false;
        return;
      }
      this.#settling = true;
      const timer = setTimeout(() => {
        this.#settling = false;
        untrack(() => void this.#read(asked, null));
      }, SETTLE_MS);
      return () => {
        clearTimeout(timer);
        this.#inflight?.abort();
        this.#settling = false;
      };
    });
  }

  /** Shows the next page of matches. */
  async load() {
    if (this.#next) await this.retry();
  }

  /** Reads on from what is shown: the next page, or the first when there is none. */
  async retry() {
    if (this.#wanted && !this.loading)
      await this.#read(this.#wanted, this.#next);
  }

  async #read(wanted: Asked, after: Cursors | null) {
    const controller = (this.#inflight = new AbortController());
    const key = this.#key;
    this.#fetching = true;
    try {
      const cursors = after ?? new Map([['', null]]);
      if (!after) {
        for (const [id, peer] of sessions.mesh.peers)
          if (!peer.offline) cursors.set(id, null);
      }
      const next: Cursors = new Map();
      let first = !after;
      this.failed = false;
      await Promise.all(
        [...cursors].map(async ([machine, cursor]) => {
          try {
            const signal = machine
              ? AbortSignal.any([controller.signal, AbortSignal.timeout(8000)])
              : controller.signal;
            const page = await listSessions(signal, {
              machine,
              filter: wanted.filter,
              search: wanted.search || undefined,
              limit: after
                ? PAGE
                : Math.min(200, Math.max(PAGE, this.#found.length)),
              next: cursor,
            });
            if (controller.signal.aborted) return;
            this.#found = first ? page.items : [...this.#found, ...page.items];
            first = false;
            if (page.next) next.set(machine, page.next);
            this.#answered = { key, text: wanted.search };
          } catch {
            if (controller.signal.aborted) return;
            this.failed = true;
            next.set(machine, cursor);
          }
        }),
      );
      if (controller.signal.aborted) return;
      if (first) this.#found = [];
      this.#next = next.size ? next : null;
    } finally {
      if (this.#inflight === controller) this.#fetching = false;
    }
  }
}
