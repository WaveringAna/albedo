import type { useSvelteFlow } from '@xyflow/svelte';
import type { ChangeScope } from '../api/workspaces';
import {
  canvasOf,
  childrenOf,
  find,
  pathTo,
  windows as windowsIn,
  type Canvas,
  type ColumnExtent,
  type Leaf,
  type Placed,
  type Rect,
  type Side,
  type Tile,
} from '../tiles/tree';
import type { Target } from '../ui/quote';

export type { Target };

type Of<T extends string, D> = { id: string; type: T; data: D };
export type SessionWindow = Of<
  'session',
  {
    sessionId: string;
    /** The window that opened this chat when it is a child agent; draws a tether between them on a canvas. */
    parent?: string;
    zoom?: number;
  }
>;
/** The diff client for a session: one turn's tool edits, or the checkout's own changes. */
export type ReviewWindow = Of<
  'review',
  {
    sessionId: string;
    turnId: string;
    from: number;
    scope?: ChangeScope;
    parent?: string;
    jump?: { path: string; at: number };
    zoom?: number;
  }
>;
export type TerminalWindow = Of<
  'terminal',
  { sessionId: string; job: string; parent?: string; zoom?: number }
>;
/** One read-only human-authored shell command output window (`! cmd`). */
export type ShellCommandWindow = Of<
  'command',
  {
    sessionId: string;
    commandId: string;
    parent?: string;
    zoom?: number;
  }
>;
/** The browser the session's kernel registered with the browser extension. */
export type BrowserWindow = Of<
  'browser',
  {
    sessionId: string;
    /** Chosen registration id, or null to follow the newest. */
    browserId?: string | null;
    /** Chosen tab id, selected once when the view connects and the window is unlocked. */
    targetId?: string | null;
    locked?: boolean;
    parent?: string;
    zoom?: number;
  }
>;
export type SettingsWindow = Of<
  'settings',
  { sessionId?: undefined; parent?: undefined; zoom?: number }
>;
/** An interactive pseudo-terminal backed by a live shell on the daemon. */
export type PtyWindow = Of<
  'pty',
  {
    terminalId: string;
    /** A mesh viewer must attach explicitly and cannot end the shell by closing. */
    shared?: boolean;
    sessionId?: string;
    cwd?: string;
    title?: string;
    parent?: string;
    zoom?: number;
  }
>;
/** The trace of one task (or several, once the person asks to show earlier turns too). */
export type TraceWindow = Of<
  'trace',
  {
    sessionId: string;
    from: number;
    earlier?: number;
    parent?: string;
    zoom?: number;
  }
>;
export type ExtensionsWindow = Of<
  'extensions',
  { sessionId: string; parent?: string; zoom?: number }
>;
export type UsageWindow = Of<
  'usage',
  { sessionId?: undefined; parent?: undefined; zoom?: number }
>;
export type StatsWindow = Of<
  'stats',
  { sessionId?: undefined; parent?: undefined; zoom?: number }
>;
/** The overview of every session one session started. */
export type AgentsWindow = Of<
  'agents',
  {
    sessionId: string;
    parent?: string;
    zoom?: number;
  }
>;
/**
 * An artifact window: shows one version (or the newest when `version` is
 * null). `latest` is bumped when the chat hears of a newer version so the
 * frame reloads.
 */
export type ArtifactWindow = Of<
  'artifact',
  {
    artifact: string;
    sessionId: string;
    version: number | null;
    latest: number;
    parent?: string;
    zoom?: number;
  }
>;
/** Content the agent showed with `display(...)`: read from the history entry's tool result. */
export type DisplayWindow = Of<
  'display',
  {
    sessionId: string;
    entryId: string;
    index: number;
    title: string;
    parent?: string;
    zoom?: number;
  }
>;
export type ChipKind =
  'model' | 'context' | 'artifacts' | 'skills' | 'agents' | 'jobs';
/** A chat title-bar chip torn off into a window of its own, docked wherever the reader put it. */
export type ChipWindow = Of<
  'chip',
  { sessionId: string; chip: ChipKind; parent: string; zoom?: number }
>;
/**
 * A note: free, or tied to a window, a message or step in a chat, a passage
 * of text, lines in a diff, or a part of an artifact's page. An unsent note
 * goes with its session's next message unless it is `alone`, sent only by
 * its own button.
 */
export type NoteWindow = Of<
  'note',
  {
    text: string;
    target?: Target;
    sent?: boolean;
    alone?: boolean;
    zoom?: number;
  }
>;
export type Window =
  | SessionWindow
  | ReviewWindow
  | TerminalWindow
  | ShellCommandWindow
  | TraceWindow
  | AgentsWindow
  | ExtensionsWindow
  | UsageWindow
  | StatsWindow
  | ArtifactWindow
  | DisplayWindow
  | ChipWindow
  | NoteWindow
  | PtyWindow
  | BrowserWindow
  | SettingsWindow;
export type WindowType = Window['type'];
export type DataOf<T extends WindowType> = Extract<Window, { type: T }>['data'];
export type Place = 'canvas' | 'float' | 'tab' | 'group' | 'tile';
export type MoveOptions = {
  at?: { x: number; y: number };
  index?: number;
  extend?: ColumnExtent | 'reorder';
};
/** What a window's component is mounted with (tiles/WindowSlot.svelte). */
export type WindowProps<W extends Window> = {
  id: string;
  data: W['data'];
  selected: boolean;
};

export type Flow = ReturnType<typeof useSvelteFlow>;

/** A window floating over the board, at a point in the board's own pixels. */
export type Float = Omit<Placed, 'tile'> & { tile: Leaf };
/** A step of the layout; `windows` are the windows it brings back (or, as null, closes again) on the way. */
export type Layout = {
  root: Tile;
  floats: Float[];
  windows?: Record<string, Window | null>;
};
export type Left = { canvas: Canvas; tiled: Tile };
/** Where a window sat, to put it back: its spot on a canvas, or beside the first of `beside` still there (a tile next to it, or its tabs and then a tab beside it). */
export type Spot =
  | { canvas: string; at: Omit<Placed, 'tile' | 'z'> }
  | { beside: string[]; where: Side | 'tab'; index?: number };
/** A piece of a board's layout, with every window in it and its canvases at their views. */
export type Pane = { tile: Tile; windows: Record<string, Window> };
/** A pane popped out into a page of its own (popouts.svelte.ts), as it left, with where it sat; off a canvas, also the layout it left. */
export type Away = Pane & { spot: Spot | null; root?: Tile };
export type Saved = {
  windows: Record<string, Window>;
  root: Tile;
  floats: Float[];
  left: Left | null;
  away: Record<string, Away>;
};
/** What one board gives another (`Board.give`): a piece of its layout, its windows, and a name for the board it becomes. */
export type Given = {
  name: string;
  root: Tile;
  windows: Record<string, Window>;
};

/** This page is a popped-out pane's own (popouts.svelte.ts): its board holds that pane and is never saved. */
export const BOARD_CONTEXT = Symbol('board');
export const popped = new URLSearchParams(location.search).has('pop');

/** A note's width, and about how tall one just made stands. */
export const NOTE = { width: 260, height: 110 };
/** An undocked title-bar chip window's default and minimum size, and about how tall one stands. */
export const CHIP = { width: 296, minWidth: 240, minHeight: 84, height: 132 };
export const ARTIFACT = { width: 720 };
export const DISPLAY = { width: 680 };
export const TRACE = { width: 940 };
export const BROWSER = { width: 760 };
export const AGENTS = { width: 520 };
export const USAGE = { width: 900 };
export const STATS = { width: 1020 };
/** Below this zoom a window's text is too small to read, so the view does not zoom out past it on its own. */
export const READABLE = 0.6;

export const SIZE = { width: 560, height: 720, minWidth: 360, minHeight: 320 };
export const ZOOM = { min: 0.1, max: 1.5 };
export const WINDOW_ZOOM = { min: 0.5, max: 2 };
export const GAP = 32;
/** Where a window carried onto open canvas is held: its corner this far up and left of the pointer, in canvas units. */
export const GRAB = { x: 40, y: 16 };
/** What a group adds around its windows on a canvas: its header above, its edge around (nodes/SlotNode.svelte). */
export const GROUP_EDGE = { width: 12, height: 30, top: 24 };
/** A new canvas made on a canvas. */
export const CANVAS = { width: 720, height: 520 };

/** Which title-bar chip lists and opens a given window type, when undocked. */
export function chipForWindow(window: Window): ChipKind | null {
  if (window.type === 'terminal') return 'jobs';
  if (window.type === 'artifact') return 'artifacts';
  if (
    window.type === 'agents' ||
    (window.type === 'session' && window.data.parent)
  )
    return 'agents';
  return null;
}

/** How small a window of a type may be resized on a canvas. */
export function limits(type: WindowType | undefined): {
  minWidth: number;
  minHeight: number;
} {
  if (type === 'chip')
    return { minWidth: CHIP.minWidth, minHeight: CHIP.minHeight };
  if (type === 'pty') return { minWidth: 420, minHeight: 260 };
  if (type === 'browser') return { minWidth: 420, minHeight: 300 };
  return { minWidth: SIZE.minWidth, minHeight: SIZE.minHeight };
}

/** About how big a window of a type stands when nothing has sized it. */
export function sizeOf(type: WindowType | undefined): {
  width: number;
  height: number;
} {
  return type === 'note' ? NOTE : type === 'chip' ? CHIP : SIZE;
}

/**
 * A terminal sends its size to its shell, so a slide resizes it only every
 * few frames (tiles/reflow.ts), not on each.
 */
export function buffered(type: WindowType | undefined) {
  return type === 'pty';
}

/** A note or chip window takes the height of what it holds. */
export function sizesItself(type: WindowType | undefined) {
  return type === 'note' || type === 'chip';
}

/** The id of a canvas child's flow node: its window's for a lone window, else its tile's. */
export function nodeIdOf(placed: Placed): string {
  return placed.tile.kind === 'leaf' ? placed.tile.window : placed.tile.id;
}

/** Every canvas in a tree. */
export function canvases(tile: Tile): Canvas[] {
  return [
    ...(tile.kind === 'canvas' ? [tile] : []),
    ...childrenOf(tile).flatMap(canvases),
  ];
}

/** `value` kept within `range`. */
export function clamp(
  value: number,
  range: { min: number; max: number },
): number {
  return Math.min(range.max, Math.max(range.min, value));
}

/** `percent` stepped by `step` points up or down, landing on a multiple of `step`. */
export function stepped(percent: number, by: 1 | -1, step: number): number {
  return by > 0
    ? Math.floor(percent / step) * step + step
    : Math.ceil(percent / step) * step - step;
}

/** A window's zoom within WINDOW_ZOOM in 5% steps, undefined at 100%. */
export function clampWindowZoom(zoom: unknown): number | undefined {
  if (typeof zoom !== 'number' || !Number.isFinite(zoom)) return undefined;
  const clamped = Math.round(clamp(zoom, WINDOW_ZOOM) * 20) / 20;
  return clamped === 1 ? undefined : clamped;
}

export function withWindowZoom<T extends { zoom?: number }>(data: T): T {
  const zoom = clampWindowZoom(data.zoom);
  if (zoom === undefined) {
    const { zoom: _, ...rest } = data;
    return rest as T;
  }
  return { ...data, zoom };
}

/** A note saved when `alone` was called `held`. */
function aloneOnce({
  held,
  ...data
}: NoteWindow['data'] & { held?: boolean }): NoteWindow['data'] {
  return held && data.alone === undefined ? { ...data, alone: true } : data;
}

export function cleaned(window: Window): Window {
  const data = window.type === 'note' ? aloneOnce(window.data) : window.data;
  return {
    id: window.id,
    type: window.type,
    data: withWindowZoom(data),
  } as Window;
}

export function isNotePlaced(
  placed: Placed,
  windows: Record<string, Window>,
): boolean {
  return (
    placed.tile.kind === 'leaf' && windows[placed.tile.window]?.type === 'note'
  );
}

export function placedBox(
  placed: Placed,
  windows: Record<string, Window>,
): Rect {
  const type =
    placed.tile.kind === 'leaf' ? windows[placed.tile.window]?.type : undefined;
  return {
    x: placed.x,
    y: placed.y,
    width: placed.width,
    height: placed.height ?? sizeOf(type).height,
  };
}

/** The tile `id` names, a window's leaf for a window. */
export function tileOf(root: Tile, id: string): Tile | null {
  return find(root, id) ?? pathTo(root, id)?.at(-1) ?? null;
}

/** The canvas a window is placed freely on, and the child of it that holds the window. */
export function holderOf(
  root: Tile,
  window: string,
): { canvas: Canvas; placed: Placed } | null {
  const canvas = canvasOf(root, window);
  const placed = canvas?.children.find((child) =>
    windowsIn(child.tile).includes(window),
  );
  return canvas && placed ? { canvas, placed } : null;
}

export function placedNodeOf(
  root: Tile,
  node: string,
): { canvas: Canvas; placed: Placed } | null {
  for (const canvas of canvases(root)) {
    const placed = canvas.children.find((child) => nodeIdOf(child) === node);
    if (placed) return { canvas, placed };
  }
  return null;
}

export function adoptedWidth(window: Exclude<Window, NoteWindow>): number {
  const widths: Partial<Record<WindowType, number>> = {
    artifact: ARTIFACT.width,
    trace: TRACE.width,
    agents: AGENTS.width,
    usage: USAGE.width,
    stats: STATS.width,
    review: 640,
    terminal: 640,
    command: 640,
    pty: 640,
    browser: BROWSER.width,
    settings: 940,
  };
  return widths[window.type] ?? sizeOf(window.type).width;
}

export type WindowSummary =
  | { kind: 'closed' }
  | { kind: 'settings' }
  | { kind: 'usage' }
  | { kind: 'stats' }
  | {
      kind: Exclude<WindowType, 'note' | 'settings' | 'usage' | 'stats'>;
      sessionId?: string;
      artifact?: string;
      title?: string;
      chip?: ChipKind;
      cwd?: string;
      job?: string;
    };

export function summarizeWindow(node: Window | undefined): WindowSummary {
  if (!node || node.type === 'note') return { kind: 'closed' };
  if (
    node.type === 'settings' ||
    node.type === 'usage' ||
    node.type === 'stats'
  )
    return { kind: node.type };
  return {
    kind: node.type,
    sessionId: node.data.sessionId,
    ...(node.type === 'artifact' ? { artifact: node.data.artifact } : {}),
    ...(node.type === 'display' || node.type === 'pty'
      ? { title: node.data.title }
      : {}),
    ...(node.type === 'chip' ? { chip: node.data.chip } : {}),
    ...(node.type === 'pty' ? { cwd: node.data.cwd } : {}),
    ...(node.type === 'terminal' ? { job: node.data.job } : {}),
  };
}
