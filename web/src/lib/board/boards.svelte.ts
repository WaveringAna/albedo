import { getContext } from 'svelte';
import { uuidv7, type Session } from '../api';
import { BOARD_CONTEXT, Board, popped } from './board.svelte';
import { BoardSync, queueDeletion } from './mesh';
import { loadBoard, profile, type Shared } from './storage';
import { uuid } from './wire';
import { hosts } from '../tiles/hosts';
import { layout } from '../ui/layout.svelte';
import { prefs } from '../ui/prefs.svelte';

// A board is a named canvas of panels: sessions from any folders, arranged
// however the reader likes. Open boards are the tabs; closing a tab keeps the
// board (and where its panels sit) until it is deleted.
// "Workspace" stays what albedo already means by it: a session's folder.

const STORAGE_KEY = `${profile}albedo.boards.v1`;

interface Entry {
  id: string;
  name: string;
  open: boolean;
  starter?: boolean;
  localOnly?: boolean;
}

function load(key = STORAGE_KEY): { entries: Entry[]; active: string | null } {
  try {
    const saved = JSON.parse(localStorage.getItem(key) ?? '');
    if (Array.isArray(saved?.entries))
      return { entries: saved.entries, active: saved.active ?? null };
  } catch {}
  return { entries: [], active: null };
}

const recovered = (id: string) => `albedo.board.recovered:${id}`;

function legacyBoard(entry: Entry) {
  if (!uuid.test(entry.id) || localStorage.getItem(recovered(entry.id)))
    return false;
  const saved = loadBoard(entry.id, '');
  if (Object.keys(saved.windows).length || Object.keys(saved.away).length)
    return true;
  return !/^board \d+$/.test(entry.name);
}

function forgetEarlierLayouts() {
  localStorage.removeItem('albedo.board.v1');
  localStorage.removeItem('albedo.tabs.v1');
  for (const key of Object.keys(localStorage))
    if (key.startsWith('albedo.board.v1:/')) localStorage.removeItem(key);
}

class Boards {
  #boards = new Map<string, Board>();
  entries = $state.raw<Entry[]>([]);
  #legacy = $state.raw<Entry[]>([]);
  legacy = $derived(
    this.#legacy.filter(
      (old) => !this.entries.some((entry) => entry.id === old.id),
    ),
  );
  #active = $state<string | null>(null);
  /** The tab whose name is being edited. */
  renaming = $state<string | null>(null);
  tabs = $derived(this.entries.filter((entry) => entry.open));
  /**
   * The board on screen. Leaving one parks its windows out of sight first,
   * while they are still in the page: the board view showing them is destroyed
   * a moment later, and a window carried out of the page inside its slot loses
   * what it held (a chat its scroll, a frame its page) before `release` could
   * park it. Every way a board changes is this one.
   */
  get active() {
    return this.#active;
  }
  set active(id: string | null) {
    const leaving = this.#active;
    if (leaving && id !== leaving) hosts.shelter(leaving, false);
    this.#active = id;
  }
  closed = $derived(this.entries.filter((entry) => !entry.open));
  board = $derived(
    this.active ? (this.#boards.get(this.active) ?? null) : null,
  );

  constructor() {
    if (profile)
      this.#legacy = load('albedo.boards.v1').entries.filter(legacyBoard);
    else forgetEarlierLayouts();
    const saved = load();
    for (const entry of saved.entries) this.#get(entry.id);
    this.entries = saved.entries;
    this.active = this.tabs.some((tab) => tab.id === saved.active)
      ? saved.active
      : (this.tabs[0]?.id ?? null);
    if (!this.active) this.create(true);
    // A popped-out window's page reads the boards but never writes them.
    if (!popped)
      $effect.root(() => {
        $effect(() =>
          localStorage.setItem(
            STORAGE_KEY,
            JSON.stringify({ entries: this.entries, active: this.active }),
          ),
        );
        $effect(() => {
          hosts.setMaxKeptBoards(prefs.keptBoards);
        });
        $effect(() => {
          const active = this.board;
          if (active)
            hosts.keepBoard(active.id, (window) => !!active.windows[window]);
        });
      });
  }

  #get(id: string) {
    let board = this.#boards.get(id);
    if (!board) this.#boards.set(id, (board = new Board(id)));
    return board;
  }

  nameOf(id: string) {
    return this.entries.find((entry) => entry.id === id)?.name ?? '';
  }

  /** A legacy pairing left no identity on its boards. Only the person can associate one. */
  recover(id: string) {
    const entry = this.legacy.find((item) => item.id === id);
    if (!entry || !profile || localStorage.getItem(recovered(id))) return;
    const layout = loadBoard(id, '');
    for (const pane of [layout, ...Object.values(layout.away)]) {
      for (const window of Object.values(pane.windows)) {
        if (window.type !== 'pty') continue;
        window.data.shared = true;
        delete window.data.cwd;
      }
    }
    localStorage.setItem(
      `${profile}albedo.board.v3:${id}`,
      JSON.stringify(layout),
    );
    const board = this.#get(id);
    for (const pane of Object.keys(board.away)) board.bringBack(pane);
    this.#add({ id, name: entry.name, open: true });
    localStorage.setItem(recovered(id), '1');
    this.#legacy = this.#legacy.filter((item) => item.id !== id);
  }

  syncMesh() {
    if (popped) return () => {};
    return new BoardSync(this).start();
  }

  /** The automatically created blank tab is a placeholder, not a new shared board. */
  placeholder(id: string) {
    const entry = this.entries.find((entry) => entry.id === id);
    if (!entry?.starter) return false;
    const board = this.#get(id);
    if (board.list.length || Object.keys(board.away).length) return false;
    return board.root.kind !== 'leaf' && !board.root.children.length;
  }

  promote(id: string) {
    const entry = this.entries.find((item) => item.id === id);
    if (entry?.starter) this.rename(id, entry.name);
  }

  receive(id: string, name: string, base: Shared | undefined, layout: Shared) {
    const existing = this.entries.some((entry) => entry.id === id);
    if (!this.#get(id).shared?.receive(base, layout)) return false;
    if (existing) this.rename(id, name);
    else this.#add({ id, name, open: true });
    return true;
  }

  #add(entry: Entry) {
    const blank =
      this.active && this.placeholder(this.active) ? this.active : null;
    this.entries = [...this.entries, entry];
    if (blank) {
      this.active = entry.id;
      this.#drop(blank);
    }
  }

  create(starter = false) {
    const taken = new Set(this.entries.map((entry) => entry.name));
    let number = this.entries.length + 1;
    while (taken.has(`board ${number}`)) number++;
    const entry = {
      id: uuidv7(),
      name: `board ${number}`,
      open: true,
      starter,
    };
    const board = this.#get(entry.id);
    if (prefs.tiledBoards) board.startTiled();
    this.entries = [...this.entries, entry];
    this.active = entry.id;
  }

  show(id: string) {
    this.entries = this.entries.map((entry) =>
      entry.id === id ? { ...entry, open: true } : entry,
    );
    this.active = id;
  }

  /** Moves window or tile `ids` of the active board onto a new board, named after it when one, and shows that board. */
  popToBoard(ids: string | string[]): boolean {
    const given = this.board?.give(ids);
    if (!given) return false;
    this.create();
    this.board!.receive(given);
    if (given.name) this.rename(this.active!, given.name);
    return true;
  }

  rename(id: string, name: string) {
    const trimmed = name.trim();
    if (trimmed)
      this.entries = this.entries.map((entry) =>
        entry.id === id ? { ...entry, name: trimmed, starter: false } : entry,
      );
  }

  /** Hides the tab; the board stays and can be reopened. The last tab never closes, so there is always a canvas. */
  close(id: string) {
    if (this.tabs.length < 2) return;
    this.#leave(id);
    hosts.dropBoard(id);
    this.entries = this.entries.map((entry) =>
      entry.id === id ? { ...entry, open: false } : entry,
    );
  }

  delete(id: string) {
    const entry = this.entries.find((entry) => entry.id === id);
    if (!entry || !this.#get(id).canClose()) return;
    if (!entry.localOnly && !this.placeholder(id)) queueDeletion(id);
    this.#drop(id);
  }

  /** A remote tombstone must not discard an offline edit or a local draft. */
  deletedElsewhere(id: string, edited: boolean) {
    const board = this.#get(id);
    const draft = board.list.some(
      (node) => node.type === 'note' && !node.data.sent,
    );
    if (edited || draft || !board.canClose()) {
      this.entries = this.entries.map((entry) =>
        entry.id === id ? { ...entry, localOnly: true } : entry,
      );
      return;
    }
    this.#drop(id);
  }

  #drop(id: string) {
    this.#leave(id);
    hosts.dropBoard(id);
    this.entries = this.entries.filter((entry) => entry.id !== id);
    this.#get(id).forget();
    this.#boards.delete(id);
    if (!this.active) this.create(true);
  }

  #leave(id: string) {
    if (this.active !== id) return;
    const index = this.tabs.findIndex((tab) => tab.id === id);
    const others = this.tabs.filter((tab) => tab.id !== id);
    this.active = others[Math.min(index, others.length - 1)]?.id ?? null;
  }

  /** Steps to the neighbouring tab, wrapping at either end. */
  step(by: 1 | -1) {
    const index = this.tabs.findIndex((tab) => tab.id === this.active);
    if (index < 0 || this.tabs.length < 2) return;
    this.active =
      this.tabs[(index + by + this.tabs.length) % this.tabs.length].id;
  }

  /** Moves a tab to sit where another tab is now. */
  move(id: string, onto: string) {
    const moving = this.entries.find((entry) => entry.id === id);
    if (!moving || id === onto) return;
    const rest = this.entries.filter((entry) => entry.id !== id);
    const at = rest.findIndex((entry) => entry.id === onto);
    const after =
      this.entries.findIndex((entry) => entry.id === id) <
      this.entries.findIndex((entry) => entry.id === onto);
    rest.splice(at + (after ? 1 : 0), 0, moving);
    this.entries = rest;
  }

  #sessionBoard(id: string) {
    return this.tabs.find((tab) =>
      this.#get(tab.id).list.some(
        (node) => node.type === 'session' && node.data.sessionId === id,
      ),
    );
  }

  sessionIds(id: string): string[] {
    return this.#get(id)
      .list.filter((window) => window.type === 'session')
      .map((window) => window.data.sessionId);
  }

  /** Panels can stay open after their chat window closes. */
  referencedSessionIds() {
    const ids = new Set<string>();
    for (const tab of this.tabs)
      for (const { data } of this.#get(tab.id).list)
        if ('sessionId' in data && data.sessionId) ids.add(data.sessionId);
    return ids;
  }

  hasSession(id: string) {
    return !!this.#sessionBoard(id);
  }

  /** Reuses an open board's chat before opening a new window. */
  revealSession(session: Session) {
    const tab = this.#sessionBoard(session.id);
    if (tab) this.show(tab.id);
    this.openSession(session);
  }

  /** Reveals the current board's own settings window, opening one if it has none. Each board has one. */
  openSettings() {
    layout.unfocus();
    this.board?.openSettings();
  }

  /** Opens a session: a window on the canvas, or the whole screen on a phone. */
  openSession(session: Pick<Session, 'id'>) {
    if (layout.phone) layout.open(session.id);
    else this.board?.openSession(session.id);
  }
}

export const boards = new Boards();

/** The owning Board inside a hosted window, falling back to the active board. */
export function windowBoard(): () => Board | null {
  const owner = getContext<Board | undefined>(BOARD_CONTEXT);
  return () => owner ?? boards.board;
}
