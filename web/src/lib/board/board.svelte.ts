import type { Edge, Node, Viewport } from '@xyflow/svelte';
import { sessionKey, sessionTarget, uuidv7 } from '../api/client';
import type { ChangeScope } from '../api/workspaces';
import { deleteTerminal } from '../runtime/terminals.svelte';
import {
  centerColumn,
  centerVisible,
  columnTile,
  columnWidth,
  setColumnWidth,
  shareWidth,
} from '../tiles/columns';
import { hosts } from '../tiles/hosts';
import { GLIDE, reflow } from '../tiles/reflow';
import { windowTitle } from '../tiles/title';
import {
  canvas as emptyCanvas,
  canvasOf,
  columnRow,
  empty as emptyRoot,
  find,
  leaf,
  paneTrail,
  parentOf,
  pathTo,
  place,
  raised,
  remove as removeWindow,
  shape,
  splitBeside,
  squeezed,
  swap as swapWindows,
  tileOut,
  trail,
  update,
  valid,
  VIEW,
  windows as windowsIn,
  type Canvas,
  type Leaf,
  type Placed,
  type Side,
  type Squeezed,
  type Tile,
} from '../tiles/tree';
import { BoardCamera } from './camera.svelte';
import {
  canvasEdges,
  clearOfCanvasNotes,
  findFloatSpot,
  flash,
  freeSpotOnCanvas,
  overlaps,
  paneRect,
  screenToCanvas,
  slotOf,
  tileElement,
} from './geometry';
import {
  arrangeCanvasNodes,
  buildSectionFromPicked,
  computeTileMove,
  computeWindowMove,
  extractGiven,
  placeNewWindow,
  putBackAway,
  raiseAlongPath,
  rearrangeBoardRoot,
  reconcileStepLayout,
  settleCanvases,
  spillInnerCanvas,
  spotOfPane,
  ungroupOnCanvas,
} from './layout-ops';
import { forgetSavedBoard, loadBoard, SharedBoard } from './storage';
import {
  adoptedWidth,
  AGENTS,
  ARTIFACT,
  BROWSER,
  CANVAS,
  canvases,
  chipForWindow,
  clamp,
  clampWindowZoom,
  cleaned,
  DISPLAY,
  holderOf,
  isNotePlaced,
  nodeIdOf,
  NOTE,
  placedBox,
  placedNodeOf,
  popped,
  SIZE,
  STATS,
  stepped,
  summarizeWindow,
  tileOf,
  TRACE,
  USAGE,
  WINDOW_ZOOM,
  withWindowZoom,
  type Away,
  type ChipKind,
  type DataOf,
  type Float,
  type Flow,
  type Given,
  type Layout,
  type Left,
  type MoveOptions,
  type NoteWindow,
  type Pane,
  type Place,
  type Saved,
  type Target,
  type Window,
  type WindowSummary,
  type WindowType,
} from './types';

export * from './types';
export { flash, slotOf, tileElement };

/** A canvas's child as Svelte Flow sees it. */
export type SlotNode = Node<{ tile: Tile; board: Board }, 'slot'>;

const all = new Map<string, Board>();

/** The board with `id`, while it exists. */
export function boardOf(id: string): Board | undefined {
  return all.get(id);
}

/** Every board, for the windows they have away. */
export function everyBoard(): Board[] {
  return [...all.values()];
}

/**
 * One window's data, read so that a patch to another window does not reach
 * it: `windows` is replaced whole on every patch, so a window reading it
 * straight saw a note's every keystroke and redid its own loading.
 */
export function windowData(
  board: Board,
  id: string,
): () => Window['data'] | undefined {
  return board.windowData(id);
}

/** One board's windows and layout. Only the active board is on screen, so each canvas's flow is known only while it is. */
export class Board {
  readonly id: string;
  root = $state.raw<Tile>(emptyCanvas());
  /** Windows floating over the board rather than placed in it: notes with no canvas to sit on. Positions are the board's own pixels. */
  floats = $state.raw<Float[]>([]);
  windows = $state.raw<Record<string, Window>>({});
  /** Panes popped out into pages of their own, by the window's or tile's id; each comes back when its page closes. */
  away = $state.raw<Record<string, Away>>({});
  /** On a popped-out pane's page, where the windows opened from it go instead: the board it came from. */
  #openElsewhere: ((window: Exclude<Window, NoteWindow>) => void) | null = null;
  /** The pane keys act on: a window, or a section, group or canvas by its tile's id. */
  #selected = $state<string | null>(null);
  /** The last explicit selection. Hover changes which pane keys act on, not the view. */
  revealPane = $state<string | null>(null);
  /** Destination of the tiled strip, kept across board switches but not saved. */
  stripOffset = $state(0);
  get selected() {
    return this.#selected;
  }
  private set selected(id: string | null) {
    this.#selected = id;
    this.revealPane = id;
  }
  /** A window carried out of the layout while it is dragged: its place closes until it lands or goes back. */
  lifted = $state<string | null>(null);
  /** Whether a slot's edges are being dragged: no page's frame may take the pointer meanwhile (views/ArtifactView.svelte). */
  resizing = $state(false);
  /** Where the next window opened or moved goes: on `side` of `pane`. */
  presel = $state<{ pane: string; side: Side } | null>(null);
  /** What is picked to make a section of, in the order it was picked: windows, and in the tiles a canvas or a section by its id. */
  picked = $state.raw<Set<string>>(new Set());
  /** The tile whose name field is open, in whichever view shows its name. */
  naming = $state<string | null>(null);
  #expanded = $state<string | null>(null);
  /** A window, section or canvas filling the board for now, over the rest: never saved and never a step. */
  expanded = $derived(
    this.#expanded && this.expandable(this.#expanded) ? this.#expanded : null,
  );
  /** Whether the expanded one is a window or a canvas carried off its canvas to fill the board, rather than a tile lifted out of the tiles. */
  expandedOver = $derived(
    !!this.expanded && !!canvasOf(this.root, this.expanded),
  );
  /** A window or tile just closed, for the board view to say where it was (`at`, on `canvas` when it sat on one); a new object each time. */
  told = $state.raw<{ text: string; at?: DOMRect; canvas?: string } | null>(
    null,
  );
  #before: Tile | null = null;
  /** The canvas root left for another layout, and the layout it became, to come back to while nothing moved. */
  #left = $state.raw<Left | null>(null);
  #closeGuards = new Map<string, () => boolean>();
  #past: Layout[] = [];
  #future: Layout[] = [];
  list = $derived(Object.values(this.windows));
  /** The innermost canvas under the pointer, while it is over one. */
  pointed = $state<string | null>(null);
  /** The canvas the view controls and keys work on: the one under the pointer, else the selected canvas or the selected pane's, else the first. */
  canvas = $derived(
    this.#canvasAt(this.pointed) ??
      this.#canvasAt(this.selected) ??
      (this.selected ? canvasOf(this.root, this.selected) : null) ??
      canvases(this.root)[0] ??
      null,
  );
  /** Notes made since the page loaded and not yet written in, which take the focus once. */
  fresh = new Set<string>();
  #camera: BoardCamera;
  #save: ReturnType<typeof setTimeout> | undefined;
  /** Artifact or display windows the reader closed, which a live arrival does not open again. */
  #dismissed = new Set<string>();
  /** In-memory detail for open display windows so they render without an extra trace fetch before reload. */
  #displays = new Map<string, string>();
  /** The last window pinched and its zoom before rounding, so a pinch's small steps add up rather than round away. */
  #pinched: { id: string; zoom: number } | null = null;
  readonly shared?: SharedBoard;
  #stop: () => void;
  /** How long the layout's next change slides, in ms, when a column key slows it; 0 is the usual pace. Not saved. */
  glide = $state(0);
  #glideFrame = 0;
  /** Widths columns had before `toggleMaximized` filled the view with them, by the column's tile id; not saved. */
  #unmaximized = new Map<string, number>();

  constructor(id: string) {
    this.id = id;
    this.#camera = new BoardCamera(
      () => this.root,
      () => this.expanded,
    );
    all.set(id, this);
    this.#stop = () => {};
    if (popped) return;
    const saved = loadBoard(id);
    this.windows = saved.windows;
    // The overview map was one switch for the whole app before each canvas had its own.
    const root = saved.root;
    this.root =
      root.kind === 'canvas' &&
      root.map === undefined &&
      localStorage.getItem('albedo.minimap') === 'on'
        ? { ...root, map: true }
        : root;
    this.floats = saved.floats;
    this.#left = saved.left;
    this.away = saved.away;
    const now = () => {
      // Read either way, so the save follows the root once a lift ends.
      const { windows, floats, away, root: shown } = this;
      const root = this.#camera.stamp(this.#before ?? shown);
      return { windows, root, floats, left: this.#left, away };
    };
    const shared = new SharedBoard(id, saved, now, (next) => this.#share(next));
    this.shared = shared;
    this.#stop = $effect.root(() => {
      $effect(() => shared.follow());
      $effect(() => {
        now();
        clearTimeout(this.#save);
        this.#save = setTimeout(() => shared.save(), 250);
      });
    });
  }

  /** Shows the board as another page left it. Not while a window is carried, whose place is not in the layout. */
  #share(next: Saved): boolean {
    if (this.lifted) return false;
    const { settings } = this.windows;
    // Edits not yet saved keep it open, as they do when it is closed here.
    if (settings && !next.windows.settings && !this.canClose(['settings']))
      next.windows.settings = settings;
    const { root, floats } = reconcileStepLayout(
      next,
      { root: this.root, floats: this.floats, windows: next.windows },
      (at, window, width, height) => this.#placeNew(at, window, width, height),
    );
    const gone = Object.keys(this.windows).filter((id) => !next.windows[id]);
    for (const id of gone) this.#dismissed.add(id);
    this.#close(gone, false);
    this.windows = next.windows;
    this.root = root;
    this.floats = floats;
    this.#left = next.left;
    this.away = next.away;
    return true;
  }

  /**
   * One window's data, read so that a patch to another window does not reach
   * it: `windows` is replaced whole on every patch, so a window reading it
   * straight saw a note's every keystroke and redid its own loading.
   */
  windowData(id: string): () => Window['data'] | undefined {
    const data = $derived(this.windows[id]?.data);
    return () => data;
  }

  /** Whether `id` is an open window on this board. */
  hasWindow(id: string): boolean {
    return Object.hasOwn(this.windows, id);
  }

  /** Whether `id` is an open window eligible for a keyboard jump mark. */
  isMarkableWindow(id: string): boolean {
    const window = this.windows[id];
    return !!window && window.type !== 'note';
  }

  /** Artifact reference for an open artifact window, or null. */
  artifactWindowInfo(
    id: string,
  ): { artifact: string; version: number | null } | null {
    const node = this.windows[id];
    return node?.type === 'artifact'
      ? { artifact: node.data.artifact, version: node.data.version }
      : null;
  }

  /** Structured label metadata for describing a window in a note or prompt. */
  windowSummary(id: string): WindowSummary {
    return summarizeWindow(this.windows[id]);
  }

  /** Unique session ids that have targeted notes on this board. */
  notedSessions(): string[] {
    const found = new Set<string>();
    for (const node of this.list) {
      if (node.type !== 'note' || !node.data.target) continue;
      const session = this.sessionOf(node.data.target.window);
      if (session) found.add(session);
    }
    return [...found];
  }

  /** Selected pane as either a window id or a non-window tile, for spatial navigation. */
  selectedPane(): { id: string; tile: Tile | null } | null {
    const id = this.#selected;
    if (!id) return null;
    return { id, tile: this.windows[id] ? null : find(this.root, id) };
  }

  /** Neighbouring column tile in a scrolling column strip, relative to the selected pane. */
  adjacentColumn(step: -1 | 1): Tile | null {
    const root = this.root;
    if (!columnRow(root)) return null;
    const current = this.#selected && paneTrail(root, this.#selected)?.[1];
    const at = current ? root.children.indexOf(current) + step : 0;
    return root.children[at] ?? null;
  }

  /** The tiled root when the board can be interactively resized, else null. */
  resizableRoot(): Tile | null {
    if (this.root.kind === 'canvas' || this.expanded || this.lifted)
      return null;
    return this.root;
  }

  /** Whether `tile` is still this board's current root (used to guard async grabs). */
  isCurrentRoot(tile: Tile): boolean {
    return this.root === tile && !this.expanded && !this.lifted;
  }

  /** Lays a board with nothing on it yet out as tiles rather than a canvas, as a new board does when the preference says so. */
  startTiled() {
    if (windowsIn(this.root).length === 0 && !this.floats.length)
      this.root = emptyRoot('split');
  }

  /** Drops the saved layout, for a deleted board. */
  forget() {
    for (const window of this.list)
      if (window.type === 'settings')
        hosts.free(this.id, window.id, 'settings');
    this.#closeGuards.clear();
    clearTimeout(this.#save);
    this.#stop();
    all.delete(this.id);
    forgetSavedBoard(this.id);
  }

  attach(canvas: string, flow: Flow) {
    this.#camera.attach(canvas, flow);
  }

  detach(canvas: string, flow: Flow) {
    this.#camera.detach(canvas, flow);
  }

  /** The current canvas's view as it is drawn. */
  get viewport(): Viewport {
    return this.canvas ? this.#camera.shownOf(this.canvas.id) : VIEW;
  }

  #canvasAt(id: string | null): Canvas | null {
    const tile = id ? find(this.root, id) : null;
    return tile?.kind === 'canvas' ? tile : null;
  }

  viewOf(canvas: string): Viewport {
    return this.#camera.viewOf(canvas);
  }

  scaleOf(canvas: string): number {
    return this.#camera.scaleOf(canvas);
  }

  shownOf(canvas: string): Viewport {
    return this.#camera.shownOf(canvas);
  }

  #fillingBoard(window: string): boolean {
    if (!this.expanded) return false;
    if (this.expanded === window) return true;
    const tile = find(this.root, this.expanded);
    return !!tile && windowsIn(tile).includes(window);
  }

  /**
   * The zoom a window is drawn at on screen: the zoom of the canvas it sits on,
   * times its own. A window in a tile, or in what fills the board, counts its
   * canvas as 1.
   */
  zoomOf(window: string): number {
    const canvas = this.#fillingBoard(window)
      ? null
      : canvasOf(this.root, window);
    return (
      (canvas ? this.#camera.shownOf(canvas.id).zoom : 1) *
      this.windowZoom(window)
    );
  }

  moved(canvas: string, viewport: Viewport) {
    this.#camera.moved(canvas, viewport);
  }

  setView(viewport: Viewport, canvas = this.canvas?.id) {
    this.#camera.setView(viewport, canvas);
  }

  zoomAt(
    factor: number,
    point: { x: number; y: number },
    canvas = this.canvas?.id,
  ) {
    this.#camera.zoomAt(factor, point, canvas);
  }

  fit(canvas = this.canvas?.id) {
    this.#camera.fit(canvas);
  }

  zoomTo(zoom: number, canvas = this.canvas?.id) {
    this.#camera.zoomTo(zoom, canvas);
  }

  stepZoom(by: 1 | -1, canvas = this.canvas?.id) {
    this.#camera.stepZoom(by, canvas);
  }

  toggleMap(canvas = this.canvas?.id) {
    if (canvas)
      this.root = update(this.root, canvas, (tile) =>
        tile.kind === 'canvas' ? { ...tile, map: !tile.map } : tile,
      );
  }

  /** One window's own zoom, 1 when at 100%. */
  windowZoom(id: string): number {
    return this.windows[id]?.data.zoom ?? 1;
  }

  /** Sets one window's own zoom, clamped to WINDOW_ZOOM. */
  zoomWindow(id: string, zoom: number) {
    const next = clampWindowZoom(zoom);
    this.#patch(
      id,
      (window) =>
        ({
          ...window,
          data: withWindowZoom({ ...window.data, zoom: next }),
        }) as Window,
    );
  }

  /** Multiplies one window's zoom by `factor` (trackpad pinch or Alt+scroll). */
  zoomWindowBy(id: string, factor: number) {
    const now = this.windowZoom(id);
    const was = this.#pinched;
    const from =
      was?.id === id && (clampWindowZoom(was.zoom) ?? 1) === now
        ? was.zoom
        : now;
    const zoom = clamp(from * factor, WINDOW_ZOOM);
    this.#pinched = { id, zoom };
    this.zoomWindow(id, zoom);
  }

  /** Steps one window's zoom in or out by 10 points, landing on a multiple of 10. */
  stepWindowZoom(id: string, by: 1 | -1) {
    this.zoomWindow(
      id,
      stepped(Math.round(this.windowZoom(id) * 100), by, 10) / 100,
    );
  }

  #patch(id: string, change: (window: Window) => Window) {
    const window = this.windows[id];
    if (window) this.windows = { ...this.windows, [id]: change(window) };
  }

  /** Changes the data of window `id` when it is a `type` window. */
  #patchData<T extends WindowType>(
    id: string,
    type: T,
    change: (data: DataOf<T>) => Partial<DataOf<T>>,
  ) {
    this.#patch(id, (window) =>
      window.type === type
        ? ({
            ...window,
            data: { ...window.data, ...change(window.data as DataOf<T>) },
          } as Window)
        : window,
    );
  }

  openSession(sessionId: string, parent?: string) {
    this.#open({
      id: `session:${sessionId}`,
      type: 'session',
      data: parent ? { sessionId, parent } : { sessionId },
    });
  }

  openExtensions(sessionId: string, parent?: string) {
    this.#open(
      {
        id: `extensions:${sessionId}`,
        type: 'extensions',
        data: { sessionId, parent },
      },
      820,
    );
  }

  openUsage() {
    this.#open({ id: 'usage', type: 'usage', data: {} }, USAGE.width);
  }

  openStats() {
    this.#open({ id: 'stats', type: 'stats', data: {} }, STATS.width);
  }

  openSettings() {
    if (this.expanded && this.expanded !== 'settings') this.collapse();
    this.#open({ id: 'settings', type: 'settings', data: {} }, 940);
    // A new settings window mounts once its code has loaded.
    void import('../nodes/SettingsNode.svelte').then(
      () =>
        requestAnimationFrame(() =>
          hosts
            .slot('settings', this.id)
            ?.querySelector<HTMLElement>('[aria-current=page]')
            ?.focus({ preventScroll: true }),
        ),
      () => {},
    );
  }

  openAgents(sessionId: string, parent?: string) {
    this.#open(
      {
        id: `agents:${sessionId}`,
        type: 'agents',
        data: { sessionId, parent },
      },
      AGENTS.width,
    );
  }

  openReview(
    sessionId: string,
    turnId: string,
    from: number,
    parent?: string,
    path?: string,
  ) {
    const id = `review:${sessionId}`;
    const jump = path ? { path, at: Date.now() } : undefined;
    this.#open(
      {
        id,
        type: 'review',
        data: { sessionId, turnId, from, scope: 'turn', parent, jump },
      },
      900,
    );
    this.#patchData(id, 'review', () => ({
      turnId,
      from,
      scope: 'turn' as const,
      ...(jump ? { jump } : {}),
    }));
  }

  setReviewScope(id: string, scope: ChangeScope) {
    this.#patchData(id, 'review', () => ({ scope }));
  }

  openTerminal(sessionId: string, job: string, parent?: string) {
    this.#open(
      {
        id: `terminal:${sessionId}:${job}`,
        type: 'terminal',
        data: { sessionId, job, parent },
      },
      640,
    );
  }

  openShellCommand(sessionId: string, commandId: string, parent?: string) {
    this.#open(
      {
        id: `command:${sessionId}:${commandId}`,
        type: 'command',
        data: { sessionId, commandId, parent },
      },
      640,
    );
  }

  openPty(
    options: {
      terminalId?: string;
      sessionId?: string;
      cwd?: string;
      title?: string;
      parent?: string;
    } = {},
  ) {
    const session = sessionTarget(options.sessionId ?? '');
    const terminal = sessionTarget(options.terminalId ?? uuidv7());
    if (
      options.sessionId &&
      terminal.machine &&
      terminal.machine !== session.machine
    )
      throw new Error('Terminal and session are on different machines');
    const terminalId = sessionKey(
      terminal.machine || session.machine,
      terminal.id,
    );
    const id = `pty:${terminalId}`;
    this.#open(
      {
        id,
        type: 'pty',
        data: {
          terminalId,
          sessionId: options.sessionId,
          cwd: options.cwd,
          title: options.title,
          parent: options.parent,
        },
      },
      640,
    );
  }

  openBrowser(
    sessionId: string,
    parent?: string,
    browserId: string | null = null,
    targetId: string | null = null,
  ) {
    const id = `browser:${sessionId}`;
    if (this.windows[id]) {
      if (browserId) this.setBrowserWindow(id, { browserId, targetId });
      return this.focus(id);
    }
    this.#open(
      {
        id,
        type: 'browser',
        data: { sessionId, browserId, targetId, locked: false, parent },
      },
      BROWSER.width,
    );
  }

  setBrowserWindow(
    id: string,
    change: {
      browserId?: string | null;
      targetId?: string | null;
      locked?: boolean;
    },
  ) {
    this.#patchData(id, 'browser', () => change);
  }

  hasChip(parent: string, chip: ChipKind): boolean {
    return !!this.windows[`chip:${parent}:${chip}`];
  }

  undockChip(
    sessionId: string,
    chip: ChipKind,
    parent: string,
    target: string,
    where: Side | 'tab',
    options: MoveOptions = {},
  ): Squeezed | undefined {
    const id = `chip:${parent}:${chip}`;
    if (this.windows[id]) return;
    this.windows = {
      ...this.windows,
      [id]: { id, type: 'chip', data: { sessionId, chip, parent } },
    };
    const refused = this.#move(id, target, where, options, { [id]: null });
    if (!pathTo(this.root, id)) this.#close([id]);
    return refused;
  }

  openTrace(sessionId: string, from: number, parent?: string) {
    this.#open(
      {
        id: `trace:${sessionId}:${from}`,
        type: 'trace',
        data: { sessionId, from, parent },
      },
      TRACE.width,
    );
  }

  traceEarlier(id: string, earlier: number) {
    this.#patchData(id, 'trace', () => ({ earlier }));
  }

  openArtifact(
    artifact: string,
    sessionId: string,
    latest: number,
    parent?: string,
  ) {
    const id = `artifact:${artifact}`;
    this.#dismissed.delete(id);
    this.#heard(id, latest);
    this.#add(
      {
        id,
        type: 'artifact',
        data: { artifact, sessionId, version: null, latest, parent },
      },
      ARTIFACT.width,
    );
    this.#show(id, parent);
  }

  artifactMade(
    artifact: string,
    sessionId: string,
    version: number,
    parent: string,
  ) {
    const id = `artifact:${artifact}`;
    if (this.windows[id]) return this.#heard(id, version);
    if (!this.windows[parent] || this.#dismissed.has(id)) return;
    this.#add(
      {
        id,
        type: 'artifact',
        data: { artifact, sessionId, version: null, latest: version, parent },
      },
      ARTIFACT.width,
    );
    if (this.selected === parent) this.#show(id, parent);
  }

  #show(id: string, parent?: string) {
    this.select(id);
    const beside = parent && this.windows[parent];
    this.#camera.withFlow(canvasOf(this.root, id)?.id, () =>
      beside ? this.revealTogether([parent, id]) : this.reveal(id),
    );
  }

  pinArtifact(id: string, version: number | null) {
    this.#patchData(id, 'artifact', () => ({ version }));
  }

  #heard(id: string, version: number) {
    this.#patchData(id, 'artifact', (data) =>
      data.latest < version ? { latest: version } : {},
    );
  }

  openDisplay(
    sessionId: string,
    entryId: string,
    index: number,
    title: string,
    detail?: string,
    parent?: string,
  ) {
    const id = `display:${sessionId}:${entryId}:${index}`;
    this.#dismissed.delete(id);
    if (detail !== undefined) this.#displays.set(id, detail);
    this.#add(
      {
        id,
        type: 'display',
        data: { sessionId, entryId, index, title, parent },
      },
      DISPLAY.width,
    );
    this.#patchData(id, 'display', () => (title ? { title } : {}));
    this.#show(id, parent);
  }

  displayShown(
    sessionId: string,
    entryId: string,
    index: number,
    title: string,
    detail: string,
    parent: string,
  ) {
    const id = `display:${sessionId}:${entryId}:${index}`;
    if (detail) this.#displays.set(id, detail);
    if (this.windows[id] || !this.windows[parent] || this.#dismissed.has(id))
      return;
    this.#add(
      {
        id,
        type: 'display',
        data: { sessionId, entryId, index, title, parent },
      },
      DISPLAY.width,
    );
    if (this.selected === parent) this.#show(id, parent);
  }

  displayDetail(id: string): string | undefined {
    return this.#displays.get(id);
  }

  setDisplayTitle(id: string, title: string) {
    this.#patchData(id, 'display', (data) =>
      data.title === title ? {} : { title },
    );
  }

  addNote(
    position: { x: number; y: number },
    target?: Target,
    text = '',
    canvas?: string,
  ): string {
    const id = `note:${uuidv7()}`;
    this.windows = {
      ...this.windows,
      [id]: { id, type: 'note', data: { text, target } },
    };
    const home =
      canvas ??
      (target ? canvasOf(this.root, target.window)?.id : this.canvas?.id);
    if (home)
      this.root = place(this.root, home, leaf(id), {
        ...clearOfCanvasNotes(
          this.root,
          this.windows,
          home,
          this.#camera.shownOf(home),
          position,
        ),
        width: NOTE.width,
      });
    else
      this.floats = [
        ...this.floats,
        {
          tile: leaf(id),
          ...findFloatSpot(target?.window),
          width: NOTE.width,
          z: this.#topFloat() + 1,
        },
      ];
    this.select(id);
    this.fresh.add(id);
    return id;
  }

  updateNote(id: string, data: Partial<NoteWindow['data']>) {
    this.#patchData(id, 'note', () => data);
  }

  centreOn(
    screen: { x: number; y: number },
    zoom: number,
    canvas = this.canvas?.id,
  ) {
    this.#camera.centreOn(screen, zoom, canvas);
  }

  noteAt(
    screen?: { x: number; y: number },
    canvas = this.canvas?.id,
  ): string | null {
    if (!canvas) return this.addNote({ x: 0, y: 0 });
    const pane = paneRect(canvas);
    if (!pane) return null;
    const point = this.#camera.screenToFlow(
      canvas,
      screen ?? {
        x: pane.left + pane.width / 2,
        y: pane.top + pane.height / 2,
      },
    );
    if (!point) return null;
    return this.addNote(
      { x: point.x - NOTE.width / 2, y: point.y - 20 },
      undefined,
      '',
      canvas,
    );
  }

  besideWindow(
    window: string,
    screenY: number,
  ): { x: number; y: number; canvas: string } | null {
    const at = holderOf(this.root, window);
    const point =
      at && this.#camera.screenToFlow(at.canvas.id, { x: 0, y: screenY });
    if (!at || !point) return null;
    const { canvas, placed } = at;
    const right = { x: placed.x + placed.width + 40, y: point.y };
    const blocked = canvas.children.some(
      (other) =>
        other !== placed &&
        !isNotePlaced(other, this.windows) &&
        overlaps(placedBox(other, this.windows), right, NOTE.width, 160),
    );
    return {
      x: blocked ? placed.x - NOTE.width - 40 : right.x,
      y: point.y,
      canvas: canvas.id,
    };
  }

  noteBeside(target: Target, screenY: number): string | null {
    if (!this.windows[target.window]) return null;
    const spot = this.besideWindow(target.window, screenY);
    if (!spot) return this.addNote({ x: 0, y: 0 }, target);
    const id = this.addNote({ x: spot.x, y: spot.y }, target, '', spot.canvas);
    this.#camera.withFlow(spot.canvas, () => this.reveal(id));
    return id;
  }

  notesOn(window: string): NoteWindow[] {
    return this.list.filter(
      (note): note is NoteWindow =>
        note.type === 'note' && note.data.target?.window === window,
    );
  }

  sessionOf(window: string): string | null {
    const found = this.windows[window];
    return found && found.type !== 'note'
      ? (found.data.sessionId ?? null)
      : null;
  }

  placeOf(window: string): Place {
    if (this.floats.some((float) => float.tile.window === window))
      return 'float';
    if (this.placedOf(window)) return 'canvas';
    if (parentOf(this.root, window)?.kind === 'tabs') return 'tab';
    return canvasOf(this.root, window) ? 'group' : 'tile';
  }

  placedOf(window: string): Placed | null {
    const at = holderOf(this.root, window);
    return at && at.placed.tile.kind === 'leaf' ? at.placed : null;
  }

  #open(window: Exclude<Window, NoteWindow>, width = SIZE.width) {
    this.#add(window, width);
    this.focus(window.id);
  }

  #add(window: Exclude<Window, NoteWindow>, width: number) {
    if (this.windows[window.id]) return;
    if (this.#openElsewhere) return this.#openElsewhere(window);
    const kind = chipForWindow(window);
    const chip =
      kind && window.data.parent ? `chip:${window.data.parent}:${kind}` : null;
    const anchor =
      chip && this.windows[chip]
        ? chip
        : window.data.parent &&
            this.windows[window.data.parent]?.type !== 'note'
          ? window.data.parent
          : undefined;
    this.windows = { ...this.windows, [window.id]: window };
    this.root = this.#placeNew(this.root, window.id, width, undefined, anchor);
  }

  #placeNew(
    root: Tile,
    id: string,
    width: number,
    height: number | undefined,
    near?: string,
    add?: Tile,
  ): Tile {
    const presel = this.presel;
    this.presel = null;
    return placeNewWindow({
      root,
      id,
      width,
      height,
      windows: this.windows,
      selected: this.selected,
      presel,
      shownOf: (canvas) => this.#camera.shownOf(canvas),
      near,
      add,
    });
  }

  #setPlaced(canvas: string, node: string, change: (placed: Placed) => Placed) {
    this.root = update(this.root, canvas, (tile) =>
      tile.kind === 'canvas'
        ? {
            ...tile,
            children: tile.children.map((placed) =>
              nodeIdOf(placed) === node ? change(placed) : placed,
            ),
          }
        : tile,
    );
  }

  arrange(
    canvas: string,
    nodes: {
      id: string;
      position: { x: number; y: number };
      width?: number;
      height?: number;
    }[],
  ) {
    this.root = arrangeCanvasNodes(this.root, this.windows, canvas, nodes);
  }

  place(node: string, position: { x: number; y: number }) {
    const canvas = placedNodeOf(this.root, node)?.canvas;
    if (!canvas) return;
    const children = raised(
      canvas.children.map((placed) =>
        nodeIdOf(placed) === node ? { ...placed, ...position } : placed,
      ),
      (placed) => nodeIdOf(placed) === node,
    );
    this.root = update(this.root, canvas.id, () => ({ ...canvas, children }));
    if (this.windows[node]) this.selected = node;
  }

  select(id: string, source: 'explicit' | 'hover' = 'explicit') {
    const path = paneTrail(this.root, id);
    if (!this.windows[id] && !(path && path.length > 1)) return;
    if (source === 'hover') this.#selected = id;
    else this.selected = id;
    this.floats = raised(this.floats, (float) => float.tile.window === id);
    this.root = raiseAlongPath(this.root, path);
  }

  focus(id: string) {
    this.select(id);
    this.#camera.withFlow(canvasOf(this.root, id)?.id, () => this.reveal(id));
  }

  guardClose(id: string, guard: () => boolean): () => void {
    this.#closeGuards.set(id, guard);
    return () => {
      if (this.#closeGuards.get(id) === guard) this.#closeGuards.delete(id);
    };
  }

  canClose(ids: string[] = Object.keys(this.windows)): boolean {
    for (const id of ids) {
      if (this.#closeGuards.get(id)?.() === false) {
        this.focus(id);
        return false;
      }
    }
    return true;
  }

  remove(id: string, { undoable = true } = {}) {
    const window = this.windows[id];
    if (!window) {
      if (undoable) this.closeTile(id);
      return;
    }
    if (!this.canClose([id])) return;
    const gone = [
      id,
      ...this.list
        .filter((other) => other.type === 'chip' && other.data.parent === id)
        .map((chip) => chip.id),
    ];
    if (undoable && !(window.type === 'note' && !window.data.text.trim())) {
      this.#remember(
        Object.fromEntries(
          gone.map((closing) => [closing, this.windows[closing]]),
        ),
      );
      this.#tell(
        id,
        window.type === 'note'
          ? 'deleted note'
          : `closed ${windowTitle(window)}`,
      );
    }
    this.#close(gone);
  }

  #close(gone: string[], ending = true) {
    for (const id of ending ? gone : []) {
      const window = this.windows[id];
      if (window?.type === 'artifact' || window?.type === 'display')
        this.#dismissed.add(id);
      if (window?.type === 'display') this.#displays.delete(id);
      if (window?.type === 'pty' && !window.data.shared)
        deleteTerminal(window.data.terminalId);
      if (window?.type === 'settings') hosts.free(this.id, id, 'settings');
    }
    const windows = { ...this.windows };
    let root = this.root;
    for (const closing of gone) {
      delete windows[closing];
      root = removeWindow(root, closing);
    }
    this.windows = windows;
    this.root = root;
    this.floats = this.floats.filter(
      (float) => !gone.includes(float.tile.window),
    );
    if (this.selected && gone.includes(this.selected)) this.selected = null;
    if (this.#expanded && gone.includes(this.#expanded)) this.#expanded = null;
    this.#dropPicks(gone);
  }

  popOut(id: string) {
    if (this.lifted) this.unlift();
    const pane = this.pane(id);
    if (
      !pane ||
      Object.values(pane.windows).some(
        (window) => window.type === 'settings',
      ) ||
      this.windows[id]?.type === 'note' ||
      (!this.windows[id] && pane.tile === this.root)
    )
      return;
    const spot = spotOfPane(this.root, id);
    this.away = {
      ...this.away,
      [id]: {
        ...pane,
        spot,
        root: spot && 'canvas' in spot ? undefined : this.root,
      },
    };
    this.#close(windowsIn(pane.tile), false);
    if (find(this.root, pane.tile.id))
      this.root = update(this.root, pane.tile.id, () => null);
    if (this.selected === id) this.selected = null;
  }

  bringBack(id: string, pane?: Pane) {
    const gone = this.away[id];
    if (!gone) return;
    const { [id]: _, ...away } = this.away;
    this.away = away;
    const windows = { ...gone.windows, ...pane?.windows };
    let tile = pane?.tile ?? gone.tile;
    for (const window of windowsIn(tile))
      if (this.windows[window] || !windows[window])
        tile = removeWindow(tile, window);
    if (!windowsIn(tile).length && tile.kind !== 'canvas') return;
    if (tile.kind !== 'leaf' && gone.tile.kind !== 'leaf' && gone.tile.name)
      tile = { ...tile, name: gone.tile.name };
    this.windows = {
      ...this.windows,
      ...Object.fromEntries(
        windowsIn(tile).map((window) => [window, cleaned(windows[window])]),
      ),
    };
    this.#camera.dropCanvases(tile);
    this.root = settleCanvases(
      putBackAway({
        root: this.root,
        windows: this.windows,
        tile,
        gone,
        squeeze: (next) => this.squeeze(next),
        placeNew: (nextRoot, nextId, width, height, near, add) =>
          this.#placeNew(nextRoot, nextId, width, height, near, add),
      }),
      this.windows,
    );
    this.focus(tile.kind === 'leaf' ? tile.window : tile.id);
  }

  adopt(window: Exclude<Window, NoteWindow>) {
    this.#open(window, adoptedWidth(window));
  }

  pane(id: string): Pane | null {
    const tile = this.windows[id]
      ? pathTo(this.root, id)?.at(-1)
      : find(this.root, id);
    return tile
      ? {
          tile: this.#camera.stamp(tile),
          windows: Object.fromEntries(
            windowsIn(tile).map((window) => [window, this.windows[window]]),
          ),
        }
      : null;
  }

  /** The board's whole layout as a pane, for a popped-out page returning on close. */
  currentPane(): Pane | null {
    return this.pane(this.root.id);
  }

  give(ids: string | string[]): Given | null {
    if (this.lifted) this.unlift();
    const extracted = extractGiven(
      this.root,
      this.windows,
      this.#camera.snapshot(),
      (canvas) => this.#camera.shownOf(canvas),
      ids,
    );
    if (!extracted) return null;
    this.#close(extracted.moving, false);
    for (const tile of extracted.tiles)
      if (find(this.root, tile.id))
        this.root = update(this.root, tile.id, () => null);
    if (
      this.selected &&
      !this.windows[this.selected] &&
      !find(this.root, this.selected)
    )
      this.selected = null;
    if (
      this.#expanded &&
      !this.windows[this.#expanded] &&
      !find(this.root, this.#expanded)
    )
      this.#expanded = null;
    return extracted.given;
  }

  receive(given: Given) {
    this.windows = given.windows;
    this.root = settleCanvases(given.root, this.windows);
    this.selected = windowsIn(given.root)[0] ?? null;
  }

  showPane(
    id: string,
    { tile, windows }: Pane,
    onOpenElsewhere?: (window: Exclude<Window, NoteWindow>) => void,
  ) {
    this.windows = windows;
    this.root = tile.kind === 'leaf' ? tile : { ...tile, name: undefined };
    this.selected = windows[id] ? id : (windowsIn(tile)[0] ?? null);
    if (onOpenElsewhere !== undefined) this.#openElsewhere = onOpenElsewhere;
  }

  setRoot(kind: 'canvas' | 'split' | 'tabs') {
    this.#remember();
    const result = rearrangeBoardRoot({
      root: this.root,
      floats: this.floats,
      windows: this.windows,
      left: this.#left,
      kind,
      stamp: (tile) => this.#camera.stamp(tile),
      viewOf: (canvas) => this.#camera.viewOf(canvas),
      placeNew: (nextRoot, window, width, height) =>
        this.#placeNew(nextRoot, window, width, height),
    });
    this.floats = result.floats;
    for (const note of result.floatedNotes) this.#floatWhereShown(note);
    this.root = result.root;
    this.#left = result.left;
    if (result.opened)
      this.#camera.withFlow(this.root.id, () => this.reveal(result.opened!));
  }

  rename(id: string, name: string) {
    const tile = find(this.root, id);
    const next = name.trim() || undefined;
    if (!tile || next === tile.name || (!next && tile.kind !== 'leaf')) return;
    this.#remember();
    this.#name(id, next);
  }

  #name(id: string, name: string | undefined) {
    this.root = update(this.root, id, (tile) => ({ ...tile, name }));
  }

  ungroup(id: string) {
    if (find(this.root, id)?.kind === 'canvas') return this.ungroupCanvas(id);
    if (this.selected === id) this.selected = null;
    this.#dropPicks([id]);
    const at = placedNodeOf(this.root, id);
    if (!at) {
      this.#remember();
      return this.#name(id, undefined);
    }
    const next = ungroupOnCanvas(
      this.root,
      this.windows,
      at,
      this.#camera.shownOf(at.canvas.id),
    );
    if (!next) return;
    this.#remember();
    this.root = next;
  }

  togglePick(id: string) {
    if (!this.#isPane(id)) return;
    const picked = new Set(this.picked);
    if (!picked.delete(id)) picked.add(id);
    this.picked = picked;
  }

  #isPane(id: string): boolean {
    if (this.windows[id])
      return !!pathTo(this.root, id) && this.windows[id].type !== 'note';
    const path = trail(this.root, id);
    const tile = path.at(-1);
    return (
      !!tile &&
      tile.id !== this.root.id &&
      (tile.kind === 'canvas' || path.at(-2)?.kind === 'canvas' || !!tile.name)
    );
  }

  unpick() {
    if (this.picked.size) this.picked = new Set();
  }

  #dropPicks(ids: string[]) {
    if (!ids.some((id) => this.picked.has(id))) return;
    const picked = new Set(this.picked);
    for (const id of ids) picked.delete(id);
    this.picked = picked;
  }

  makeSection(): string | null {
    const result = buildSectionFromPicked({
      root: this.root,
      windows: this.windows,
      picked: this.picked,
      shownOf: (canvas) => this.#camera.shownOf(canvas),
    });
    if ('error' in result) return result.error;
    this.#remember();
    this.root = result.root;
    this.picked = new Set();
    this.naming = result.sectionId;
    return null;
  }

  closeTile(id: string) {
    const tile = find(this.root, id);
    if (!tile || tile.kind === 'leaf' || this.root.id === id) return;
    const inside = windowsIn(tile);
    if (!this.canClose(inside)) return;
    const gone = [
      ...inside,
      ...this.list
        .filter(
          (other) =>
            other.type === 'chip' && inside.includes(other.data.parent),
        )
        .map((chip) => chip.id),
    ];
    this.#remember(
      Object.fromEntries(
        gone.map((closing) => [closing, this.windows[closing]]),
      ),
    );
    const count = inside.length
      ? ` · ${inside.length} window${inside.length === 1 ? '' : 's'}`
      : '';
    const kind =
      tile.kind === 'canvas'
        ? 'canvas'
        : trail(this.root, id).at(-2)?.kind === 'canvas'
          ? 'group'
          : 'section';
    this.#tell(id, `closed ${tile.name || kind}${count}`);
    this.#close(gone);
    this.root = update(this.root, id, () => null);
    if (this.selected === id) this.selected = null;
    this.#dropPicks([id]);
  }

  ungroupCanvas(id: string) {
    const tile = find(this.root, id);
    if (tile?.kind !== 'canvas' || this.root.id === id) return;
    if (this.selected === id) this.selected = null;
    this.#dropPicks([id]);
    const outer = canvasOf(this.root, id);
    if (outer) {
      this.#remember();
      this.root = spillInnerCanvas(
        this.root,
        tile,
        outer,
        this.#camera.viewOf(tile.id),
        this.#camera.shownOf(tile.id),
        this.#camera.shownOf(outer.id),
      );
      return;
    }
    const notes = tile.children.filter((placed) =>
      isNotePlaced(placed, this.windows),
    );
    for (const note of notes) this.#floatWhereShown((note.tile as Leaf).window);
    this.#remember();
    this.root = update(this.root, id, () =>
      tileOut(tile.children.filter((placed) => !notes.includes(placed))),
    );
  }

  floatOut(note: string) {
    if (!canvasOf(this.root, note) || this.root.kind === 'canvas') return;
    this.#floatWhereShown(note);
    this.#remember();
    this.root = removeWindow(this.root, note);
  }

  dockFloat(window: string, canvas: string) {
    const float = this.floats.find(
      (candidate) => candidate.tile.window === window,
    );
    const shown = slotOf(window)?.getBoundingClientRect();
    const box =
      shown && screenToCanvas(canvas, this.#camera.shownOf(canvas), shown);
    if (!float || !box) return;
    this.#remember();
    this.floats = this.floats.filter((other) => other !== float);
    this.root = place(this.root, canvas, float.tile, {
      x: box.x,
      y: box.y,
      width: float.width,
    });
    this.select(window);
  }

  #floatWhereShown(note: string) {
    const shown = slotOf(note)?.getBoundingClientRect();
    const view = document.querySelector('.board-view')?.getBoundingClientRect();
    const at =
      shown && view
        ? {
            x: Math.round(shown.left - view.left),
            y: Math.round(shown.top - view.top),
          }
        : findFloatSpot();
    this.floats = [
      ...this.floats,
      { tile: leaf(note), ...at, width: NOTE.width, z: this.#topFloat() + 1 },
    ];
  }

  moveFloat(window: string, at: { x: number; y: number }) {
    const moved = this.floats.map((float) =>
      float.tile.window === window ? { ...float, ...at } : float,
    );
    this.floats = raised(moved, (float) => float.tile.window === window);
  }

  #topFloat() {
    return Math.max(0, ...this.floats.map((float) => float.z));
  }

  finishResize(before: Tile, next: Tile) {
    if (this.root !== before || next === before) return false;
    this.#remember();
    this.root = next;
    return true;
  }

  resize(split: string, sizes: number[]) {
    this.#remember();
    this.root = update(this.root, split, (tile) =>
      tile.kind === 'split' && sizes.length === tile.children.length
        ? { ...tile, sizes }
        : tile,
    );
  }

  activate(tabs: string, child: string) {
    this.root = update(this.root, tabs, (tile) =>
      tile.kind === 'tabs' && tile.children.some((tab) => tab.id === child)
        ? { ...tile, active: child }
        : tile,
    );
  }

  squeeze(next: Tile, before = this.root): Squeezed | null {
    const tile = tileElement(this.root.id);
    const box =
      tile
        ?.closest<HTMLElement>('.layout.scrolling')
        ?.getBoundingClientRect() ?? tile?.getBoundingClientRect();
    return box ? squeezed(before, next, box.width, box.height) : null;
  }

  move(
    id: string,
    target: string,
    where: Side | 'tab',
    options: MoveOptions = {},
  ): Squeezed | undefined {
    return this.windows[id]
      ? this.#move(id, target, where, options)
      : this.moveTile(id, target, where, options.index, options.extend);
  }

  #move(
    window: string,
    target: string,
    where: Side | 'tab',
    move: MoveOptions,
    windows?: Layout['windows'],
  ): Squeezed | undefined {
    if (!this.windows[window]) return;
    if (this.lifted === window) this.unlift();
    const next = computeWindowMove({
      root: this.root,
      windows: this.windows,
      window,
      target,
      where,
      move,
      selected: this.selected,
      shownOf: (canvas) => this.#camera.shownOf(canvas),
    });
    if (!next) return;
    const refused = where === 'tab' ? null : this.squeeze(next);
    if (refused) return refused;
    this.#remember(windows);
    this.root = settleCanvases(next, this.windows);
    this.floats = this.floats.filter((float) => float.tile.window !== window);
    this.select(window);
  }

  viewWidth(): number | null {
    const inside =
      tileElement(this.root.id) ??
      windowsIn(this.root)
        .map((window) => slotOf(window))
        .find((slot) => slot !== null);
    return inside?.closest('.layout')?.getBoundingClientRect().width || null;
  }

  arrangeColumns(next: Tile | null): Squeezed | undefined {
    if (!next || next === this.root || !valid(next)) return;
    const refused = this.squeeze(next);
    if (refused) return refused;
    this.#slowNext(GLIDE);
    if (shape(next, false) === shape(this.root, false)) reflow(this.id, GLIDE);
    this.#remember();
    this.root = settleCanvases(next, this.windows);
  }

  center(id?: string): boolean {
    const viewport = this.viewWidth();
    if (!viewport) return false;
    const offset = id
      ? centerColumn(this.root, id, viewport)
      : centerVisible(this.root, this.stripOffset, viewport);
    if (offset === null) return false;
    this.#slowNext(GLIDE);
    this.stripOffset = offset;
    return true;
  }

  #slowNext(ms: number) {
    cancelAnimationFrame(this.#glideFrame);
    this.glide = ms;
    this.#glideFrame = requestAnimationFrame(() => {
      this.#glideFrame = requestAnimationFrame(() => (this.glide = 0));
    });
  }

  toggleMaximized(id: string): Squeezed | undefined {
    const viewport = this.viewWidth();
    const column = columnTile(this.root, id);
    const now = viewport && columnWidth(this.root, id, viewport);
    if (!viewport || !column || !now) return;
    const full = shareWidth(1, viewport);
    const filling = Math.abs(now - full) < 1;
    const width = filling
      ? (this.#unmaximized.get(column.id) ?? shareWidth(1 / 2, viewport))
      : full;
    const before = this.root;
    const refused = this.arrangeColumns(
      setColumnWidth(this.root, id, width, viewport),
    );
    if (this.root !== before) {
      if (filling) this.#unmaximized.delete(column.id);
      else this.#unmaximized.set(column.id, now);
    }
    return refused;
  }

  swap(a: string, b: string): Squeezed | undefined {
    if (a === b || !pathTo(this.root, a) || !pathTo(this.root, b)) return;
    const next = swapWindows(this.root, a, b);
    const refused = this.squeeze(next);
    if (refused) return refused;
    this.#remember();
    this.root = next;
    this.select(a);
  }

  moveTile(
    id: string,
    target: string,
    where: Side | 'tab',
    index?: number,
    extend?: MoveOptions['extend'],
  ): Squeezed | undefined {
    if (this.lifted === id) this.unlift();
    const next = computeTileMove(this.root, id, target, where, index, extend);
    if (!next) return;
    const refused = where === 'tab' ? null : this.squeeze(next);
    if (refused) return refused;
    this.#remember();
    this.root = settleCanvases(next, this.windows);
    if (extend !== undefined) this.select(id);
  }

  expandable(id: string): boolean {
    return this.root.kind !== 'leaf' && this.#isPane(id);
  }

  toggleExpanded(id: string) {
    this.#expanded = this.expanded === id || !this.expandable(id) ? null : id;
    if (this.#expanded) this.select(id);
  }

  collapse() {
    this.#expanded = null;
  }

  lift(id: string) {
    const tile = tileOf(this.root, id);
    if (this.lifted || !tile || tile === this.root) return;
    for (const window of windowsIn(tile)) hosts.hold(this.id, window);
    this.#before = this.root;
    this.lifted = id;
    this.root = update(this.root, tile.id, () => null);
  }

  unlift() {
    const id = this.lifted;
    if (!id || !this.#before) return;
    const tile = tileOf(this.#before, id);
    this.root = this.#before;
    this.#before = null;
    this.lifted = null;
    for (const window of tile ? windowsIn(tile) : [])
      hosts.free(this.id, window);
  }

  undo() {
    this.#step(this.#past, this.#future);
  }

  redo() {
    this.#step(this.#future, this.#past);
  }

  #step(from: Layout[], to: Layout[]) {
    const layout = from.at(-1);
    if (!layout) return;
    const closing = Object.keys(layout.windows ?? {}).filter(
      (id) => !layout.windows![id] && this.windows[id],
    );
    if (!this.canClose(closing)) return;
    from.pop();
    this.unlift();
    this.#expanded = null;
    const back = layout.windows ?? {};
    to.push({
      root: this.root,
      floats: this.floats,
      windows:
        layout.windows &&
        Object.fromEntries(
          Object.keys(back).map((id) => [id, this.windows[id] ?? null]),
        ),
    });
    if (closing.length) this.#close(closing);
    for (const window of Object.values(back))
      if (window) this.#dismissed.delete(window.id);
    this.windows = {
      ...this.windows,
      ...Object.fromEntries(
        Object.values(back).flatMap((window) =>
          window ? [[window.id, window]] : [],
        ),
      ),
    };
    const reconciled = reconcileStepLayout(
      layout,
      this,
      (root, windowId, width, height) =>
        this.#placeNew(root, windowId, width, height),
    );
    this.root = reconciled.root;
    this.floats = reconciled.floats;
    const opened = Object.values(back).find(
      (window) => window && pathTo(this.root, window.id),
    );
    if (opened) this.focus(opened.id);
  }

  #tell(id: string, text: string) {
    const box = tileElement(id)?.getBoundingClientRect();
    const at = box?.width
      ? box
      : document
          .querySelector<HTMLElement>(`[data-dock-window="${CSS.escape(id)}"]`)
          ?.getBoundingClientRect();
    const canvas =
      this.expanded === id ? undefined : canvasOf(this.root, id)?.id;
    this.told = { text, at: at?.width ? at : undefined, canvas };
  }

  #remember(windows?: Layout['windows']) {
    this.#past.push({
      root: this.#before ?? this.root,
      floats: this.floats,
      windows,
    });
    if (this.#past.length > 50) this.#past.shift();
    this.#future = [];
  }

  addCanvas(beside: string, side: Side) {
    const home = canvasOf(this.root, beside);
    if (home) return this.addCanvasOn(home.id);
    const next = splitBeside(this.root, beside, emptyCanvas(), side);
    if (!valid(next)) return;
    this.#remember();
    this.root = next;
  }

  addCanvasOn(canvas = this.canvas?.id) {
    const home = canvas ? find(this.root, canvas) : null;
    if (home?.kind !== 'canvas') return;
    const made = emptyCanvas();
    this.#remember();
    this.root = place(
      this.root,
      home.id,
      made,
      freeSpotOnCanvas(
        home,
        made.id,
        CANVAS.width,
        CANVAS.height,
        this.windows,
        this.#camera.shownOf(home.id),
        this.selected,
      ),
    );
    this.naming = made.id;
    const at = placedNodeOf(this.root, made.id);
    if (at)
      this.#camera.withFlow(home.id, () =>
        this.#camera.revealOn(at.canvas, at.placed, this.windows),
      );
  }

  edgesOf(canvas: Canvas): Edge[] {
    return canvasEdges(canvas, this.list, this.windows);
  }

  reveal(id: string) {
    const path = paneTrail(this.root, id) ?? [];
    path
      .slice(0, -1)
      .forEach(
        (tile, at) =>
          tile.kind === 'tabs' &&
          tile.active !== path[at + 1].id &&
          this.activate(tile.id, path[at + 1].id),
      );
    for (let at = path.length - 2; at >= 0; at--) {
      const canvas = path[at];
      const placed =
        canvas.kind === 'canvas'
          ? canvas.children.find((child) => child.tile === path[at + 1])
          : undefined;
      if (placed) this.#camera.revealOn(canvas as Canvas, placed, this.windows);
    }
  }

  revealTogether(ids: string[]) {
    if (!this.#camera.revealTogether(ids, this.windows))
      this.reveal(ids.at(-1)!);
  }

  step(by: 1 | -1) {
    const ordered = windowsIn(this.root);
    const index = this.selected ? ordered.indexOf(this.selected) : -1;
    const next =
      ordered[
        index < 0 ? 0 : Math.min(ordered.length - 1, Math.max(0, index + by))
      ];
    if (next) this.focus(next);
  }
}
