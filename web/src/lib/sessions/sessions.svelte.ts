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
import { pairedTransport } from '../api/transport';
import { busy } from '../transcript/live.svelte';
import { notifications } from './notifications.svelte';
import { uiSettings } from '../settings/ui-settings.svelte';
import { prefs } from '../ui/prefs.svelte';
import { filterKey, parseQuery } from '../api/session-filter';
import { sessionRecords } from '../transcript/session-records.svelte';
import { boards } from '../board/boards.svelte';

export type Link = 'connecting' | 'online' | 'offline' | 'unauthorized';

// While the list's stream is up, it carries every change and the list is
// read again only when it says to (and once a minute, in case). Without it
// the list is polled.
const POLL_MS = { streaming: 60_000, polling: 4000 };

// One shared summary follow stays live for background notifications.
// Chat streams and regular list polling still pause while hidden.
class Sessions {
  link = $state<Link>('connecting');
  loaded = $state(false);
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
  #stopStream: (() => void) | null = null;
  #soon: ReturnType<typeof setTimeout> | undefined;
  #savedAt = new Map<string, number>();

  start() {
    document.addEventListener('visibilitychange', () =>
      document.hidden ? this.#pause() : this.#resume(),
    );
    notifications.start();
    $effect.root(() => {
      let applied: string | undefined;
      $effect(() => {
        const filter = filterKey(this.defaults);
        if (applied !== undefined && applied !== filter)
          untrack(() => this.#later(250));
        applied = filter;
      });
      $effect(() => {
        if (!this.loaded) return;
        const ids = boards.tabs.flatMap((tab) => boards.sessionIds(tab.id));
        untrack(() => {
          for (const id of new Set(ids)) void this.ensure(id);
        });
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
    sessionRecords.list = this.list.map(apply);
    const agent = sessionRecords.agents.get(saved.id);
    if (agent)
      sessionRecords.agents = new Map(sessionRecords.agents).set(
        saved.id,
        apply(agent),
      );
    this.revision++;
  }

  async refresh() {
    clearTimeout(this.#timer);
    this.#inflight?.abort();
    const controller = (this.#inflight = new AbortController());
    try {
      const next = await this.#read(controller.signal);
      const listed = new Set(next.map((session) => session.id));
      const ids = new Set(
        boards.tabs.flatMap((tab) => boards.sessionIds(tab.id)),
      );
      const agents = (
        await Promise.all(
          [...ids]
            .filter((id) => !listed.has(id))
            .map((id) => getSession(id, controller.signal).catch(() => null)),
        )
      ).filter((session) => session !== null);
      if (controller.signal.aborted) return;
      const previous = this.byId;
      for (const session of [...next, ...agents])
        notifications.changed(previous.get(session.id), session);
      sessionRecords.list = next;
      if (agents.length)
        sessionRecords.agents = new Map([
          ...sessionRecords.agents,
          ...agents.map((session): [string, Session] => [session.id, session]),
        ]);
      notifications.prune([...next, ...sessionRecords.agents.values()]);
      this.link = 'online';
      this.loaded = true;
      this.revision++;
    } catch (error) {
      if (controller.signal.aborted) return;
      this.link =
        error instanceof ApiError && error.status === 401
          ? 'unauthorized'
          : 'offline';
    }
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
  async #read(signal: AbortSignal): Promise<Session[]> {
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
    const [page, pinned] = await Promise.all([
      listSessions(signal, { filter }),
      keepsPins
        ? listSessions(signal, {
            filter: {
              pinned: true,
              ...(filter.archived === false ? { archived: false } : {}),
            },
          })
        : null,
    ]);
    const listed = new Set(page.items.map((session) => session.id));
    return [
      ...page.items,
      ...(pinned?.items ?? []).filter((session) => !listed.has(session.id)),
    ];
  }

  #resume() {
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
    this.refresh();
  }

  #pause() {
    clearTimeout(this.#timer);
    clearTimeout(this.#soon);
    this.#inflight?.abort();
    if (!this.streaming) this.#later(30_000);
  }

  /** Keeps an agent's record for the window about to show it. */
  adopt(session: Session) {
    if (!this.list.some((listed) => listed.id === session.id))
      sessionRecords.agents = new Map(sessionRecords.agents).set(
        session.id,
        session,
      );
  }

  /** Brings the kept agents up to date from a read of their family. */
  refreshAgents(family: Session[]) {
    const changed = family.filter((session) =>
      sessionRecords.agents.has(session.id),
    );
    for (const session of changed)
      notifications.changed(sessionRecords.agents.get(session.id), session);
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
    this.list
      .filter((session) => session.preferences.pinned)
      .sort(
        (a, b) =>
          (a.preferences.pin_order ?? Infinity) -
          (b.preferences.pin_order ?? Infinity),
      ),
  );

  /** Pins or archives a session, shown at once and put back if the daemon refuses. */
  mark(id: string, change: { pinned?: boolean; archived?: boolean }) {
    const nextOrder = change.pinned
      ? Math.max(
          -1,
          ...this.pins.map((pin) => pin.preferences.pin_order ?? -1),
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
    const order = this.pins
      .map((session) => session.id)
      .filter((pin) => pin !== id);
    order.splice(before === null ? order.length : order.indexOf(before), 0, id);
    return this.#save(order, id, { pin_before: before }, (session) => {
      const place = order.indexOf(session.id);
      return place < 0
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
    const previous = new Map(
      this.list
        .filter((session) => touched.includes(session.id))
        .map((session) => [session.id, session.preferences]),
    );
    const now = Date.now();
    for (const sid of touched) this.#savedAt.set(sid, now);
    this.problem = '';
    const etag = this.byId.get(id)?.configuration_etag;
    sessionRecords.list = this.list.map(show);
    this.revision++;
    try {
      const validator = etag ?? (await getSession(id)).configuration_etag;
      const saved = await configureSession(
        id,
        { preferences },
        validator ?? '',
      );
      const settled = Date.now();
      for (const sid of touched) this.#savedAt.set(sid, settled);
      this.applyConfiguration(saved);
    } catch (error) {
      sessionRecords.list = this.list.map((session) => {
        const old = previous.get(session.id);
        return old ? { ...session, preferences: old } : session;
      });
      this.revision++;
      this.problem = error instanceof Error ? error.message : 'could not save';
    }
  }

  /** Reads the list again shortly, once for a burst of changes. */
  #later(ms = 150) {
    clearTimeout(this.#soon);
    this.#soon = setTimeout(() => this.refresh(), ms);
  }

  #apply(events: CollectionEvent[]) {
    let patched = this.list;
    let agents = sessionRecords.agents;
    for (const event of events) {
      if (event.type === 'activity') {
        const { session_id: id, status, activity } = event.data;
        const at = patched.findIndex((session) => session.id === id);
        const current = at < 0 ? agents.get(id) : patched[at];
        if (!current) continue;
        const next: Session = {
          ...current,
          status: status ?? current.status,
          activity: activity ?? current.activity,
        };
        // `observed_at` is when the session last said anything, a kernel
        // starting for a window that opened it too; only a turn in hand moves
        // the session, as the daemon's own `activity_at` counts it.
        if (busy(current) || busy(next))
          next.activity_at = activity?.observed_at ?? current.activity_at;
        notifications.changed(current, next);
        if (at < 0) agents = new Map(agents).set(id, next);
        else
          patched = patched.map((session, index) =>
            index === at ? next : session,
          );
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
    if (patched !== this.list) sessionRecords.list = patched;
    if (agents !== sessionRecords.agents) sessionRecords.agents = agents;
  }
}

export const sessions = new Sessions();
