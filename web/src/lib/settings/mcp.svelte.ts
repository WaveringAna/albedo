// The MCP servers store: one module-level home for the server list, the
// group's ETag, its writes and its sign-ins. A store owns the sign-ins so
// closing Settings neither abandons nor cancels one; the gear button reads
// the same store, so its dot works with Settings closed.

import { SvelteMap, SvelteSet } from 'svelte/reactivity';
import type { components } from '../api.gen';
import {
  ApiError,
  patchSettingsGroup,
  readSettingsGroup,
  type LoginProvider,
  type SettingsRead,
  type SettingsSaved,
} from '../api';
import {
  needsSignIn,
  patchFor,
  sameDefinition,
  type Draft,
  type McpServer,
} from './mcp';
import { SignInFlow } from './sign-in-flow.svelte';

type MCPSettings = components['schemas']['MCPSettings'];
type Definitions = MCPSettings['definitions'];
type Saved = SettingsSaved<MCPSettings>;

// sessionStorage key for a sign-in this page started; it lets a reload pick
// the login back up instead of orphaning it.
export const RESUME_KEY = 'albedo.mcp.signIn';

export type CheckResult = { ok: boolean; at: Date; detail?: string };

/** The owner of the add form's problem and write; no server can be named it. */
export const ADDING = ':new';

/**
 * The last action that failed, and whose it is: a server's name (its card or
 * edit form shows it), `ADDING` (the add form), or '' (the page). `probe`
 * marks a save refused because the server failed its connection check, the
 * only failure that "… without checking" can get past, and `unchecked` is
 * the draft that failed it.
 */
export type Problem = {
  owner: string;
  text: string;
  probe: boolean;
  unchecked?: string;
};

/** A 412 that was not only auth churn: the caller shows what happened. */
export class Conflicted extends Error {
  constructor(
    readonly server: string,
    readonly reason: 'changed' | 'removed' | 'taken',
  ) {
    super(`${server} changed elsewhere`);
  }
}

const NOTICE_MS = 8_000;

/** The codes of a save refused because the server failed its connection check. */
const CHECK_FAILURES = new Set([
  'mcp_server_unstartable',
  'mcp_server_unreachable',
  'mcp_server_timeout',
  'mcp_server_refused',
  'mcp_server_malformed',
  'mcp_server_incompatible',
]);

/** Whether a write was refused because its server failed the check; its message names the server and why. */
const checkFailed = (error: unknown) =>
  error instanceof ApiError &&
  error.status === 422 &&
  CHECK_FAILURES.has(error.code);

const byName = (definitions: Definitions): McpServer[] =>
  Object.entries(definitions ?? {})
    .map(([name, server]) => ({ ...server, name }))
    .sort((a, b) => a.name.localeCompare(b.name));

const inert = (body: Record<string, unknown> | null) => {
  const text = JSON.stringify(body);
  return (
    text === JSON.stringify({}) ||
    text === JSON.stringify({ secrets: { oauth: null } })
  );
};

class McpStore {
  servers = $state.raw<McpServer[] | null>(null);
  etag = $state('');
  failure = $state('');
  notice = $state('');
  problem = $state<Problem | null>(null);
  /** Servers with a write in flight, and `ADDING` for the add form. */
  busy = new SvelteSet<string>();
  /** Servers whose [check connection] is running (its label says so). */
  checking = new SvelteSet<string>();
  formDirty = $state(false);
  lastCheck = $state.raw<Record<string, CheckResult>>({});
  /** A turn-on refused because the server failed its check; the card offers "anyway". */
  forceEnable = $state('');
  /** A card whose [sign in] should take focus once it renders (after an add). */
  focusSignIn = $state('');
  signIns = new SvelteMap<string, SignInFlow>();

  readonly attention = $derived((this.servers ?? []).filter(needsSignIn));

  #watchers = 0;
  #visible = false;
  #timer: ReturnType<typeof setInterval> | null = null;
  #noticeTimer: ReturnType<typeof setTimeout> | null = null;
  #lastFocusRefresh = 0;
  #refreshing: Promise<void> | null = null;
  // Bumped whenever the store adopts a list; a read that started before the
  // latest adoption is older than what is shown and is dropped.
  #generation = 0;
  #untrack = new Map<string, () => void>();

  server(name: string): McpServer | undefined {
    return (this.servers ?? []).find((s) => s.name === name);
  }

  isBusy(name: string): boolean {
    return this.busy.has(name);
  }

  /** Reads the group once; concurrent calls share the read. */
  refresh(): Promise<void> {
    if (this.#refreshing) return this.#refreshing;
    const started = this.#generation;
    this.#refreshing = (async () => {
      try {
        const read = await readSettingsGroup<MCPSettings>('mcp');
        if (started === this.#generation) this.#adopt(read);
        this.failure = '';
      } catch (error) {
        this.failure = this.servers
          ? `Could not refresh MCP servers: ${message(error)}. The list may be out of date.`
          : `Could not read MCP servers: ${message(error)}`;
      } finally {
        this.#refreshing = null;
      }
    })();
    return this.#refreshing;
  }

  /** Keeps the store fresh while someone holds it; returns the stop function. */
  watch(): () => void {
    this.#watchers++;
    void this.refresh();
    const onFocus = () => {
      if (document.visibilityState === 'hidden') return;
      const now = Date.now();
      if (now - this.#lastFocusRefresh < 15_000) return;
      this.#lastFocusRefresh = now;
      void this.refresh();
    };
    window.addEventListener('focus', onFocus);
    document.addEventListener('visibilitychange', onFocus);
    return () => {
      this.#watchers--;
      window.removeEventListener('focus', onFocus);
      document.removeEventListener('visibilitychange', onFocus);
      this.#retime();
    };
  }

  /** The 60 s poll runs only while the page can act on what it learns. */
  setVisible(visible: boolean) {
    this.#visible = visible;
    this.#retime();
  }

  #retime() {
    const wanted =
      this.#watchers > 0 && (this.#visible || this.signIns.size > 0);
    if (wanted && !this.#timer) {
      this.#timer = setInterval(() => {
        if (document.visibilityState === 'hidden' && !this.signIns.size) return;
        void this.refresh();
      }, 60_000);
    } else if (!wanted && this.#timer) {
      clearInterval(this.#timer);
      this.#timer = null;
    }
  }

  /** Clears what the last action said; a new action speaks for itself. */
  dismiss() {
    this.problem = null;
    this.forceEnable = '';
    this.#say('');
  }

  #say(text: string) {
    this.notice = text;
    if (this.#noticeTimer) clearTimeout(this.#noticeTimer);
    this.#noticeTimer = text
      ? setTimeout(() => {
          this.notice = '';
          this.#noticeTimer = null;
        }, NOTICE_MS)
      : null;
  }

  /** Records a failure; `unchecked` is a draft whose connection check failed. */
  #fail(owner: string, text: string, unchecked?: Draft) {
    this.problem = unchecked
      ? { owner, text, probe: true, unchecked: JSON.stringify(unchecked) }
      : { owner, text, probe: false };
  }

  /** Whether `owner`'s form may save `draft` without a check: it just failed one. */
  canSkipCheck(owner: string, draft: Draft): boolean {
    return (
      this.problem?.owner === owner &&
      this.problem.unchecked === JSON.stringify(draft)
    );
  }

  /** Forgets how `name`'s last check went, once something newer is known. */
  #clearCheck(name: string) {
    const { [name]: _gone, ...rest } = this.lastCheck;
    this.lastCheck = rest;
  }

  /**
   * One PATCH with the 412 policy (spec §6.6). The group's ETag covers
   * volatile auth, and a validated save can change it itself (its probe
   * records a 401 or refreshes a token), so a 412 is usually nobody's edit.
   * On 412, read the group again and retry exactly once when nothing the
   * user saw has changed:
   * - add (`create`): the name is still free;
   * - remove (`body` null): the server is already gone (nothing to do), or
   *   is the same as `base` apart from auth;
   * - otherwise: the server still exists and is the same as `base` apart
   *   from auth, or the body writes nothing the user chose ({} or sign-out).
   * Anything else, and a second 412, throws Conflicted after adopting the
   * fresh list, so nothing the user did not see is overwritten.
   */
  async write(
    name: string,
    body: Record<string, unknown> | null,
    opts: { base?: McpServer; validate?: boolean; create?: boolean } = {},
  ): Promise<Saved> {
    const attempt = (etag: string) =>
      patchSettingsGroup<MCPSettings>('mcp', etag, {
        definitions: { [name]: body },
        ...(opts.validate === undefined
          ? {}
          : { validate_connection: opts.validate }),
      });
    try {
      return this.#adopt(await attempt(this.etag));
    } catch (error) {
      if (!(error instanceof ApiError) || error.status !== 412) throw error;
    }
    const read = this.#adopt(await readSettingsGroup<MCPSettings>('mcp'));
    const fresh = this.server(name);
    const same = !!(fresh && opts.base && sameDefinition(opts.base, fresh));
    if (opts.create) {
      if (fresh) throw new Conflicted(name, 'taken');
    } else if (body === null) {
      if (!fresh)
        return {
          ...read,
          warnings: [],
          compositionChanged: false,
          validation: 'not_applicable',
        };
      if (!same) throw new Conflicted(name, 'changed');
    } else {
      if (!fresh) throw new Conflicted(name, 'removed');
      if (!same && !inert(body)) throw new Conflicted(name, 'changed');
    }
    try {
      return this.#adopt(await attempt(this.etag));
    } catch (error) {
      if (error instanceof ApiError && error.status === 412) {
        await this.refresh();
        throw new Conflicted(name, 'changed');
      }
      throw error;
    }
  }

  #begin(owner: string) {
    this.dismiss();
    this.busy.add(owner);
  }

  /** Returns true when the server was saved and the form may close. */
  async add(draft: Draft, validate = true): Promise<boolean> {
    const name = draft.name.trim();
    this.#begin(ADDING);
    try {
      const saved = await this.write(name, patchFor(draft), {
        create: true,
        ...(validate ? {} : { validate: false }),
      });
      const added = this.server(name);
      if (added && needsSignIn(added)) {
        this.focusSignIn = name;
        this.#say(`Added ${name}. It asks you to sign in.`);
      } else {
        this.#say(`Added ${name}.${reloadTail(saved)}`);
      }
      return true;
    } catch (error) {
      if (error instanceof Conflicted) {
        this.#fail(
          ADDING,
          error.reason === 'taken'
            ? `A server called ${name} was just added somewhere else; choose another name.`
            : `The servers changed while ${name} was being added, so nothing was saved. Try again.`,
        );
      } else if (validate && checkFailed(error)) {
        this.#fail(ADDING, message(error), draft);
      } else {
        this.#fail(ADDING, `Could not add ${name}: ${message(error)}`);
      }
      return false;
    } finally {
      this.busy.delete(ADDING);
    }
  }

  /** Returns true when the form may close (saved, or the server is gone). */
  async save(draft: Draft, base: McpServer, validate = true): Promise<boolean> {
    const name = base.name;
    this.#begin(name);
    try {
      const saved = await this.write(name, patchFor(draft, base), {
        base,
        ...(validate ? {} : { validate: false }),
      });
      this.#clearCheck(name);
      this.#say(`Saved ${name}.${reloadTail(saved)}`);
      return true;
    } catch (error) {
      if (error instanceof Conflicted && error.reason === 'removed') {
        this.#fail(
          '',
          `${name} was removed somewhere else, so the edit was not saved.`,
        );
        return true;
      }
      if (error instanceof Conflicted) {
        this.#fail(
          name,
          `${name} changed somewhere else, so nothing was saved. Its card shows it as it is now; check the form against it and save again.`,
        );
      } else if (validate && checkFailed(error)) {
        this.#fail(name, message(error), draft);
      } else {
        this.#fail(name, `Could not save ${name}: ${message(error)}`);
      }
      return false;
    } finally {
      this.busy.delete(name);
    }
  }

  async setEnabled(name: string, on: boolean, force = false): Promise<void> {
    const base = this.server(name);
    this.#begin(name);
    try {
      const saved = await this.write(
        name,
        { enabled: on },
        {
          base,
          ...(on && !force ? {} : { validate: false }),
        },
      );
      this.#clearCheck(name);
      this.#say(
        on
          ? `Turned ${name} on.${reloadTail(saved)}`
          : `Turned ${name} off.${saved.compositionChanged ? ' Open sessions drop its tools on their next turn.' : ''}`,
      );
    } catch (error) {
      if (error instanceof Conflicted) {
        this.#fail(name, conflictText(name, error));
      } else if (on && !force && checkFailed(error)) {
        // the card offers "turn on anyway"
        this.forceEnable = name;
        this.#fail(name, message(error));
      } else {
        this.#fail(
          name,
          `Could not turn ${on ? 'on' : 'off'} ${name}: ${message(error)}`,
        );
      }
    } finally {
      this.busy.delete(name);
    }
  }

  async remove(name: string): Promise<void> {
    const base = this.server(name);
    this.#begin(name);
    this.cancelSignIn(name);
    try {
      await this.write(name, null, { base, validate: false });
      this.#clearCheck(name);
      this.#say(`Removed ${name}.`);
    } catch (error) {
      this.#fail(
        name,
        error instanceof Conflicted
          ? conflictText(name, error)
          : `Could not remove ${name}: ${message(error)}`,
      );
    } finally {
      this.busy.delete(name);
    }
  }

  async signOut(name: string): Promise<void> {
    const base = this.server(name);
    this.#begin(name);
    try {
      await this.write(
        name,
        { secrets: { oauth: null } },
        { base, validate: false },
      );
      this.#clearCheck(name);
      this.#say(
        `Signed out of ${name}. It asks again the next time a session uses it.`,
      );
    } catch (error) {
      this.#fail(
        name,
        error instanceof Conflicted
          ? conflictText(name, error)
          : `Could not sign out of ${name}: ${message(error)}`,
      );
    } finally {
      this.busy.delete(name);
    }
  }

  /**
   * A no-op validated patch: the daemon probes the candidate, commits
   * nothing. A disabled server is never probed (the daemon answers 200
   * without trying), so it is never "checked".
   */
  async check(name: string): Promise<void> {
    const base = this.server(name);
    if (!base?.enabled) return;
    this.#begin(name);
    this.checking.add(name);
    try {
      await this.write(name, {}, { base });
      this.lastCheck = {
        ...this.lastCheck,
        [name]: { ok: true, at: new Date() },
      };
    } catch (error) {
      if (error instanceof Conflicted && error.reason === 'removed') {
        this.#clearCheck(name);
      } else {
        this.lastCheck = {
          ...this.lastCheck,
          [name]: { ok: false, at: new Date(), detail: message(error) },
        };
      }
    } finally {
      this.checking.delete(name);
      this.busy.delete(name);
    }
  }

  /** Starts the browser sign-in for one server; the store owns it. */
  signIn(name: string): SignInFlow {
    const existing = this.signIns.get(name);
    if (existing) {
      // a flow that ended on a problem starts over; a live one is reused
      if (existing.problem) void existing.start();
      return existing;
    }
    const flow = this.#flow(name, false);
    void flow.start();
    return flow;
  }

  cancelSignIn(name: string) {
    const flow = this.signIns.get(name);
    if (!flow) return;
    flow.stop();
    this.#drop(name);
  }

  /** A reload mid-sign-in picks the login back up instead of orphaning it. */
  resume() {
    let saved: unknown;
    try {
      const raw = sessionStorage.getItem(RESUME_KEY);
      if (!raw) return;
      saved = JSON.parse(raw);
    } catch {
      saved = null;
    }
    const entry = saved as {
      name?: unknown;
      id?: unknown;
      url?: unknown;
    } | null;
    if (
      !entry ||
      typeof entry.name !== 'string' ||
      typeof entry.id !== 'string'
    ) {
      sessionStorage.removeItem(RESUME_KEY);
      return;
    }
    if (this.signIns.has(entry.name)) return; // already followed (a second call)
    const flow = this.#flow(entry.name, true);
    void flow.resume(
      entry.id,
      typeof entry.url === 'string' ? entry.url : null,
    );
  }

  /**
   * A flow the store owns. The store, not the panel, keeps RESUME_KEY in step
   * with it, so a sign-in started and left with Settings closed survives a
   * reload. A resumed login that turns out to have ended (finished, expired,
   * the daemon restarted) is dropped quietly: the user never saw it start.
   */
  #flow(name: string, resumed: boolean): SignInFlow {
    const flow = new SignInFlow(
      () => mcpProvider(name),
      () => this.#signedIn(name),
    );
    this.signIns.set(name, flow);
    const stop = $effect.root(() => {
      $effect(() => {
        if (flow.problem) {
          sessionStorage.removeItem(RESUME_KEY);
          if (resumed) queueMicrotask(() => this.cancelSignIn(name));
        } else if (flow.id) {
          sessionStorage.setItem(
            RESUME_KEY,
            JSON.stringify({ name, id: flow.id, url: flow.url }),
          );
        }
      });
    });
    this.#untrack.set(name, stop);
    this.#retime();
    return flow;
  }

  #drop(name: string) {
    this.#untrack.get(name)?.();
    this.#untrack.delete(name);
    this.signIns.delete(name);
    sessionStorage.removeItem(RESUME_KEY);
    this.#retime();
  }

  #signedIn(name: string) {
    this.#drop(name);
    this.#clearCheck(name);
    void this.refresh().then(() => {
      this.#say(
        `Signed in to ${name}. Its tools join each session on its next turn.`,
      );
    });
  }

  #adopt<T extends SettingsRead<MCPSettings>>(read: T): T {
    this.#generation++;
    this.etag = read.etag;
    this.servers = byName(read.value.definitions);
    if (this.server(this.forceEnable)?.enabled !== false) this.forceEnable = '';
    return read;
  }
}

const reloadTail = (saved: Saved) =>
  saved.compositionChanged
    ? ' Open sessions pick it up on their next turn.'
    : '';

const conflictText = (name: string, error: Conflicted) =>
  error.reason === 'removed'
    ? `${name} was removed somewhere else.`
    : `${name} changed somewhere else, so nothing was changed. Its card shows it as it is now.`;

const mcpProvider = (name: string): LoginProvider => ({
  id: `mcp:${name}`,
  label: name,
  detail: 'mcp server',
  kind: 'service',
  flows: ['browser', 'manual'],
  fields: [],
  terms: null,
});

const message = (error: unknown) =>
  error instanceof Error ? error.message : String(error);

export const mcp = new McpStore();
