import { untrack } from 'svelte';
import { SvelteMap } from 'svelte/reactivity';
import {
  ApiError,
  configureSession,
  getSession,
  listSessions,
  type PreferencePatch,
  type SessionConfigurationResource,
  type Session,
} from '../api';
import type { HistoryEntry, Usage } from '../transcript/context';
import { followSessions, type CollectionEvent } from '../api/stream';
import { pairedTransport, sessionKey, sessionTarget } from '../api/transport';
import { mesh } from '../pairing/mesh.svelte';
import { notifications } from './notifications.svelte';
import {
  refreshPeerSettings,
  uiSettings,
} from '../settings/ui-settings.svelte';
import { prefs } from '../ui/prefs.svelte';
import { filterKey, parseQuery } from '../api/session-filter';
import { sessionRecords } from '../transcript/session-records.svelte';
import { boards } from '../board/boards.svelte';
import { layout } from '../ui/layout.svelte';
import {
  evictSession,
  readSummaries,
  writeSummaries,
  workspaceSessionLimit,
} from '../workspace/cache';

// Pin positions belong to a single daemon.
export function pinOrder(a: Session, b: Session) {
  if (!a.preferences.pinned || !b.preferences.pinned)
    return Number(b.preferences.pinned) - Number(a.preferences.pinned);
  const home = sessionTarget(a.id).machine;
  return (
    home.localeCompare(sessionTarget(b.id).machine) ||
    (a.preferences.pin_order ?? Infinity) -
      (b.preferences.pin_order ?? Infinity)
  );
}

export type Link = 'connecting' | 'online' | 'offline' | 'unauthorized';

// While the list's stream is up, it carries every change and the list is
// read again only when it says to (and once a minute, in case). Without it
// the list is polled.
const POLL_MS = { streaming: 60_000, polling: 4000 };
const PREVIEW = 16;
const BUFFERED_SESSIONS = 256;

type Activity = Extract<CollectionEvent, { type: 'activity' }>['data'];

function messageMoved(
  previous: Session['activity'] | undefined,
  next: Session['activity'] | undefined,
) {
  if (!next) return false;
  const input = next.latest_input;
  if (
    input?.source === 'chat' &&
    input.input_id !== previous?.latest_input?.input_id
  )
    return true;
  const answer = next.latest_answer;
  return Boolean(
    answer && answer.message_id !== previous?.latest_answer?.message_id,
  );
}

function newer(
  left: Session | Activity | undefined,
  right: Session | Activity,
) {
  const a = left?.cursor;
  const b = right.cursor;
  return a && b && a.generation === b.generation && a.sequence > b.sequence;
}

function openSessions() {
  const ids = boards.referencedSessionIds();
  if (layout.focus) ids.add(layout.focus);
  if (layout.phone && layout.session) ids.add(layout.session);
  return ids;
}

function cacheSummaries(
  key: string,
  open: Set<string>,
  list: Session[],
  agents: Session[],
) {
  const saved = agents.slice(0, workspaceSessionLimit);
  // Give open sessions and pins first claim, without changing the list order.
  const selected = new Set<Session>();
  const take = (accept: (s: Session) => boolean) => {
    for (const row of list) {
      if (selected.size + saved.length >= workspaceSessionLimit) break;
      if (accept(row)) selected.add(row);
    }
  };
  take((s) => open.has(s.id));
  take((s) => s.preferences.pinned);
  take(() => true);
  writeSummaries(key, {
    agents: saved,
    list: list.filter((s) => selected.has(s)),
  });
}

// One shared summary follow stays live for background notifications.
// Chat streams and regular list polling still pause while hidden.
class Sessions {
  mesh = mesh;
  link = $state<Link>('connecting');
  #localLoaded = $state(false);
  loaded = $derived(this.#localLoaded || sessionRecords.remote.size > 0);
  streaming = $state(false);
  /** Incremented when collection membership or preferences refresh (not live activity ticks). */
  revision = $state(0);
  /** Why the last pin or archive was refused, until the next one. */
  problem = $state('');
  /** The newest usage and history entries each open chat has read, shared with undocked context chips. */
  readings = new SvelteMap<
    string,
    { usage: Usage | null; entries: HistoryEntry[] }
  >();
  /** The filter every list starts from: the tokens of the `sessionFilter` preference. */
  defaults = $derived(parseQuery(prefs.sessionFilter).filter);

  get list() {
    return sessionRecords.list;
  }

  get all() {
    return sessionRecords.all;
  }

  get byId() {
    return sessionRecords.byId;
  }

  recordReading(
    sessionId: string,
    usage: Usage | null,
    entries: HistoryEntry[],
  ) {
    const prev = this.readings.get(sessionId);
    if (prev && prev.usage === usage && prev.entries === entries) return;
    this.readings.set(sessionId, { usage, entries });
  }

  clearReading(sessionId: string) {
    this.readings.delete(sessionId);
  }

  #timer: ReturnType<typeof setTimeout> | undefined;
  #inflight: AbortController | undefined;
  #duringRead = new Map<string, Activity>();
  // A failed child read can leave its cached answer visible after the list loads.
  #cacheOnly = new Set<string>();
  #again = false;
  #browse = () => true;
  #preview = false;
  #stopStream: (() => void) | null = null;
  #soon: { timer: ReturnType<typeof setTimeout>; delay: number } | undefined;
  #savedAt = new Map<string, number>();

  start(browse = () => true) {
    if (pairedTransport()) {
      this.#browse = browse;
      const cached = readSummaries(filterKey(this.defaults));
      sessionRecords.list = cached.list;
      const open = openSessions();
      sessionRecords.agents = new Map(
        cached.agents.filter((s) => open.has(s.id)).map((s) => [s.id, s]),
      );
      this.#cacheOnly = new Set(this.byId.keys());
    }
    document.addEventListener('visibilitychange', () =>
      document.hidden ? this.#pause() : this.#resume(),
    );
    notifications.start();
    this.mesh.observeAccess();
    $effect.root(() => {
      $effect(() => this.mesh.watchCopies());
      $effect(() => {
        if (this.#browse() && this.#preview) this.#later(0);
      });
      let applied: string | undefined;
      $effect(() => {
        const filter = filterKey(this.defaults);
        if (applied !== undefined && applied !== filter)
          untrack(() => {
            this.#later(250);
            for (const peer of this.mesh.peers.values()) peer.later(250);
          });
        applied = filter;
      });
      $effect(() => {
        if (!this.loaded) return;
        for (const id of openSessions()) {
          const { machine } = sessionTarget(id);
          if (machine ? sessionRecords.remote.has(machine) : this.#localLoaded)
            untrack(() => void this.ensure(id));
        }
      });
    });
    this.#resume();
  }

  applyConfiguration(resource: SessionConfigurationResource) {
    const saved = resource.value;
    const apply = (session: Session): Session =>
      session.id === saved.id
        ? {
            ...session,
            configuration_etag: resource.etag,
            prompts:
              saved.prompts === undefined ? session.prompts : saved.prompts,
            assistant_name:
              saved.assistant_name === undefined
                ? session.assistant_name
                : saved.assistant_name,
            name: saved.name ?? session.automatic_name,
            provider_profile: saved.provider_profile,
            model: saved.model,
            effort: saved.effort,
            tier: saved.tier === undefined ? session.tier : saved.tier,
            fast: saved.fast,
            cyber_access: saved.cyber_access,
            preferences: { ...session.preferences, ...saved.preferences },
          }
        : session;
    this.#update(saved.id, apply);
  }

  #update(id: string, apply: (session: Session) => Session) {
    const { machine } = sessionTarget(id);
    if (machine) {
      const list = sessionRecords.remote.get(machine);
      if (list) sessionRecords.remote.set(machine, list.map(apply));
    } else sessionRecords.list = this.list.map(apply);
    const agent = sessionRecords.agents.get(id);
    if (agent)
      sessionRecords.agents = new Map(sessionRecords.agents).set(
        id,
        apply(agent),
      );
    this.revision++;
    if (!machine && this.#inflight) this.#again = true;
  }

  async #readOpen(ids: Set<string>, page: Session[], signal: AbortSignal) {
    const listed = new Set(page.map((s) => s.id));
    const missing = new Set<string>();
    const failed = new Set<string>();
    const extra = await Promise.all(
      [...ids]
        .filter((id) => !sessionTarget(id).machine && !listed.has(id))
        .map(async (id) => {
          try {
            return await getSession(id, signal);
          } catch (error) {
            if (error instanceof ApiError && error.status === 404)
              missing.add(id);
            else failed.add(id);
          }
        }),
    );
    return { missing, failed, extra: extra.filter((s) => s !== undefined) };
  }

  #observe(session: Session, notify = true) {
    const live = this.#duringRead.get(session.id);
    let next = live ? this.#activity(session, live) : session;
    if (this.#cacheOnly.delete(session.id)) return next;
    const before = this.byId.get(session.id);
    if (before && newer(before, next)) next = this.#activity(next, before);
    if (before && notify) notifications.changed(before, next);
    return next;
  }

  async refresh(machine = '') {
    if (machine) return this.mesh.peers.get(machine)?.refresh();
    clearTimeout(this.#timer);
    clearTimeout(this.#soon?.timer);
    this.#soon = undefined;
    this.#again = false;
    if (pairedTransport() && !this.streaming && !this.#localLoaded)
      void uiSettings.refresh();
    this.#duringRead.clear();
    this.#inflight?.abort();
    const controller = (this.#inflight = new AbortController());
    try {
      const signal = pairedTransport()
        ? AbortSignal.any([controller.signal, AbortSignal.timeout(12000)])
        : controller.signal;
      const key = filterKey(this.defaults);
      this.#preview = !this.#browse();
      const page = await this.#read(signal);
      if (controller.signal.aborted) return;
      const ids = openSessions();
      const { missing, failed, extra } = await this.#readOpen(
        ids,
        page,
        signal,
      );
      if (controller.signal.aborted) return;
      const previous = this.byId;
      const next = page.map((session) => this.#observe(session));
      const agents = extra.map((session) => this.#observe(session));
      sessionRecords.list = next;
      const kept = new Map(sessionRecords.agents);
      for (const id of missing) {
        kept.delete(id);
        this.#cacheOnly.delete(id);
        if (pairedTransport()) evictSession(id);
      }
      // Transient failures keep the window usable without refreshing its cache age.
      for (const id of failed) {
        const old = previous.get(id);
        if (old) kept.set(id, old);
      }
      for (const session of next) kept.delete(session.id);
      for (const session of agents) kept.set(session.id, session);
      sessionRecords.agents = kept;
      if (pairedTransport()) cacheSummaries(key, ids, next, agents);
      notifications.prune([...this.all, ...sessionRecords.agents.values()]);
      this.link = 'online';
      this.mesh.primary = 'online';
      this.#localLoaded = true;
      this.revision++;
    } catch (error) {
      if (controller.signal.aborted) return;
      this.mesh.primaryFailed(error);
      this.link =
        error instanceof ApiError && [401, 403].includes(error.status)
          ? 'unauthorized'
          : 'offline';
    }
    this.#inflight = undefined;
    this.#duringRead.clear();
    if (this.#again) return this.#later(0);
    if (!document.hidden || !this.streaming) {
      const delay = document.hidden
        ? 30_000
        : this.streaming
          ? POLL_MS.streaming
          : POLL_MS.polling;
      this.#timer = setTimeout(() => this.refresh(), delay);
    }
  }

  /** The sessions under the default filter, and the pinned ones it would leave out. */
  async #read(signal: AbortSignal, machine = ''): Promise<Session[]> {
    const filter = this.defaults;
    // Pins stay while the default only excludes worktrees, children, or empty sessions.
    const keepsPins =
      (filter.worktree === false ||
        filter.children === false ||
        filter.empty === false) &&
      filter.worktree !== true &&
      filter.children !== true &&
      filter.empty !== true &&
      filter.pinned === undefined &&
      !filter.archived;
    const short = !machine && this.#preview && filter.pinned !== true;
    const pins = keepsPins
      ? {
          pinned: true,
          ...(filter.archived === false ? { archived: false } : {}),
        }
      : short && filter.pinned === undefined
        ? { ...filter, pinned: true }
        : null;
    const [page, pinned] = await Promise.all([
      listSessions(signal, {
        machine,
        filter,
        limit: short ? PREVIEW : undefined,
      }),
      pins ? listSessions(signal, { machine, filter: pins }) : null,
    ]);
    if (!machine && !signal.aborted) this.#preview = short && !!page.next;
    const listed = new Set(page.items.map((session) => session.id));
    return [
      ...page.items,
      ...(pinned?.items ?? []).filter((session) => !listed.has(session.id)),
    ];
  }

  #resume() {
    for (const peer of this.mesh.peers.values()) void peer.refresh();
    void this.mesh.discover(
      (signal, machine) => this.#read(signal, machine),
      (events, machine) => this.#apply(events, machine),
    );
    const wait = pairedTransport() && !this.#stopStream;
    if (!pairedTransport() || this.streaming || this.#localLoaded)
      void uiSettings.refresh();
    this.#stopStream ??= followSessions(
      (events) => this.#apply(events),
      (connected) => {
        const resumed = pairedTransport() && connected && !this.streaming;
        this.streaming = connected;
        if (!connected || resumed) this.#later(0);
      },
      true,
    );
    // The first paired batch resets the list. Poll if it never arrives.
    if (wait) this.#later(POLL_MS.polling);
    else void this.refresh();
  }

  #pause() {
    clearTimeout(this.#timer);
    // A paired reset or invalidation still supplies the notification baseline.
    if (pairedTransport() && this.streaming) return;
    clearTimeout(this.#soon?.timer);
    this.#soon = undefined;
    this.#inflight?.abort();
    this.#inflight = undefined;
    this.#duringRead.clear();
    if (!this.streaming) this.#later(30_000);
  }

  /** Keeps an agent's record for the window about to show it. */
  adopt(session: Session) {
    if (!this.all.some((listed) => listed.id === session.id))
      sessionRecords.agents = new Map(sessionRecords.agents).set(
        session.id,
        this.#observe(session, false),
      );
  }

  /** Brings the kept agents up to date from a read of their family. */
  refreshAgents(family: Session[]) {
    const changed = family
      .filter((session) => sessionRecords.agents.has(session.id))
      .map((session) => this.#observe(session));
    if (changed.length)
      sessionRecords.agents = new Map([
        ...sessionRecords.agents,
        ...changed.map((session): [string, Session] => [session.id, session]),
      ]);
  }

  /** Whether the session is known, reading an agent's record from the daemon when it is not in the list. */
  async ensure(id: string): Promise<boolean> {
    if (this.byId.has(id)) return true;
    try {
      const session = await getSession(id);
      if (!this.byId.has(id)) this.adopt(session);
      return true;
    } catch (error) {
      // Only the daemon saying it has no such session makes it gone; a read that failed is no answer.
      return (
        this.byId.has(id) ||
        !(error instanceof ApiError && error.status === 404)
      );
    }
  }

  /** The pinned sessions, first to last. */
  pins = $derived(
    this.all.filter((session) => session.preferences.pinned).sort(pinOrder),
  );

  pinsFor(id: string) {
    const { machine } = sessionTarget(id);
    return this.pins.filter((pin) => sessionTarget(pin.id).machine === machine);
  }

  /** Pins or archives a session, shown at once and put back if the daemon refuses. */
  mark(id: string, change: { pinned?: boolean; archived?: boolean }) {
    const nextOrder = change.pinned
      ? Math.max(
          -1,
          ...this.pinsFor(id).map((pin) => pin.preferences.pin_order ?? -1),
        ) + 1
      : null;
    return this.#save([id], id, change, (session) =>
      session.id !== id
        ? session
        : {
            ...session,
            preferences: {
              ...session.preferences,
              ...change,
              ...(change.pinned === false
                ? { pin_order: null }
                : change.pinned === true &&
                    session.preferences.pin_order === null
                  ? { pin_order: nextOrder }
                  : {}),
            },
          },
    );
  }

  /** Moves a pinned session before another pinned one, or last for null. */
  movePin(id: string, before: string | null) {
    const order = this.pinsFor(id).map((session) => session.id);
    const from = order.indexOf(id);
    if (from < 0) return;
    order.splice(from, 1);
    const to = before === null ? order.length : order.indexOf(before);
    if (to < 0 || to === from) return;
    order.splice(to, 0, id);
    const positions = new Map(order.map((pin, index) => [pin, index]));
    return this.#save(order, id, { pin_before: before }, (session) => {
      const place = positions.get(session.id);
      return place === undefined
        ? session
        : {
            ...session,
            preferences: { ...session.preferences, pin_order: place },
          };
    });
  }

  async #save(
    touched: string[],
    id: string,
    preferences: PreferencePatch,
    show: (session: Session) => Session,
  ) {
    const { machine } = sessionTarget(id);
    const previous = new Map(touched.map((sid) => [sid, this.byId.get(sid)]));
    const quiet = !machine && preferences.pin_before === undefined;
    if (quiet) this.#savedAt.set(id, Date.now());
    this.problem = '';
    const etag = this.byId.get(id)?.configuration_etag;
    this.#update(id, show);
    try {
      const validator = etag ?? (await getSession(id)).configuration_etag;
      const saved = await configureSession(
        id,
        { preferences },
        validator ?? '',
      );
      if (quiet) this.#savedAt.set(id, Date.now());
      this.applyConfiguration(saved);
      // A move can change neighbours' validators as well as their order.
      if (preferences.pin_before !== undefined) void this.refresh(machine);
    } catch (error) {
      this.#update(id, (session) => {
        const old = previous.get(session.id);
        return old && old.configuration_etag === session.configuration_etag
          ? { ...session, preferences: old.preferences }
          : session;
      });
      this.problem = error instanceof Error ? error.message : 'could not save';
      return this.problem;
    }
  }

  /** Reads the list again shortly, once for a burst of changes. */
  #later(delay = 150) {
    if (this.#soon && this.#soon.delay <= delay) return;
    clearTimeout(this.#soon?.timer);
    const timer = setTimeout(() => {
      this.#soon = undefined;
      // Restarting a slow read on every invalidation can starve the list.
      if (this.#inflight && pairedTransport()) this.#again = true;
      else void this.refresh();
    }, delay);
    this.#soon = { timer, delay };
  }

  #activity(current: Session, data: Activity | Session): Session {
    const { cursor, status, activity, current_progress } = data;
    if (cursor && current.cursor) {
      if (cursor.generation !== current.cursor.generation) {
        const { machine } = sessionTarget(current.id);
        if (machine) this.mesh.peers.get(machine)?.later();
        else this.#later();
        return current;
      }
      if (cursor.sequence <= current.cursor.sequence) return current;
    }
    const next: Session = {
      ...current,
      cursor: cursor ?? current.cursor,
      current_progress: current_progress ?? current.current_progress,
      status: status ?? current.status,
      activity: activity ?? current.activity,
    };
    // Only a user message or an assistant message moves the session; kernel
    // starts and tool calls keep its place.
    if (messageMoved(current.activity, activity))
      next.activity_at =
        'activity_at' in data
          ? (data.activity_at ?? current.activity_at)
          : (activity?.observed_at ?? current.activity_at);
    return next;
  }

  #apply(events: CollectionEvent[], machine = '') {
    const list = machine
      ? (sessionRecords.remote.get(machine) ?? [])
      : this.list;
    let patched = list;
    let agents = sessionRecords.agents;
    for (const event of events) {
      if (event.type === 'activity') {
        const id = sessionKey(machine, event.data.session_id);
        if (!machine && this.#inflight) {
          const pending = this.#duringRead.get(id);
          if (newer(pending, event.data)) continue;
          if (pending || this.#duringRead.size < BUFFERED_SESSIONS)
            this.#duringRead.set(id, event.data);
          else this.#again = true;
        }
        const at = patched.findIndex((session) => session.id === id);
        const current = at < 0 ? agents.get(id) : patched[at];
        if (!current) continue;
        const cached = this.#cacheOnly.delete(id);
        const next = this.#activity(
          cached ? { ...current, cursor: null } : current,
          event.data,
        );
        if (next === current) continue;
        if (!cached) notifications.changed(current, next);
        if (at < 0) agents = new Map(agents).set(id, next);
        else
          patched = patched.map((session, index) =>
            index === at ? next : session,
          );
      } else if (machine) {
        const reset = event.type === 'reset' || event.type === 'overflow';
        const settings =
          event.type === 'invalidate' && event.data.urls?.includes('/settings');
        if (reset || settings) void refreshPeerSettings(machine);
        if (event.type !== 'ready') this.mesh.peers.get(machine)?.later();
      } else if (event.type === 'mail')
        notifications.mail(event.data, [...patched, ...agents.values()]);
      else if (event.type === 'invalidate') {
        if (event.data.urls?.includes('/settings')) void uiSettings.refresh();
        const ids = event.data.session_ids ?? [];
        const now = Date.now();
        if (
          !event.data.scope_dirty &&
          ids.length > 0 &&
          ids.every((sid) => now - (this.#savedAt.get(sid) ?? 0) < 2000)
        ) {
          continue;
        }
        this.#later();
      } else if (event.type === 'reset' || event.type === 'overflow') {
        void uiSettings.refresh();
        this.#later();
      }
    }
    if (patched !== list) {
      if (machine) sessionRecords.remote.set(machine, patched);
      else sessionRecords.list = patched;
    }
    if (agents !== sessionRecords.agents) sessionRecords.agents = agents;
  }
}

export const sessions = new Sessions();
