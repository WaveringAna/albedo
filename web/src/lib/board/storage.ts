import type { Viewport } from '@xyflow/svelte';
import { pairedTransport } from '../api/transport';
import { pairingKey } from '../pairing/pairing-key';
import {
  canvas as emptyCanvas,
  canvasOf,
  leaf,
  pathTo,
  remove as removeWindow,
  update,
  valid,
  VIEW,
  windows as windowsIn,
  type Canvas,
  type Placed,
  type Tile,
} from '../tiles/tree';
import {
  canvases,
  cleaned,
  nodeIdOf,
  NOTE,
  placedNodeOf,
  SIZE,
  sizeOf,
  sizesItself,
  type Away,
  type Float,
  type Saved,
  type Window,
} from './types';

// A pairing site can connect to unrelated computers in the same browser.
export const profile = pairedTransport()
  ? `${localStorage.getItem(pairingKey)}:`
  : '';

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null;
}

function read(key: string): Record<string, unknown> | null {
  try {
    const parsed: unknown = JSON.parse(localStorage.getItem(key) ?? '');
    return isRecord(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

type LegacyNode = Window & {
  position?: { x: number; y: number };
  width?: number;
  height?: number;
};

type LegacyPlaced = Placed & { name?: string };

function isViewport(value: unknown): value is Viewport {
  return (
    isRecord(value) &&
    typeof value.x === 'number' &&
    typeof value.y === 'number' &&
    typeof value.zoom === 'number' &&
    !!value.zoom
  );
}

/** A board saved before layouts: one canvas, its windows where they sat. */
function fromCanvas(saved: Record<string, unknown> | null): Saved {
  const nodes: LegacyNode[] = Array.isArray(saved?.nodes)
    ? (saved.nodes as LegacyNode[])
    : [];
  const windows: Record<string, Window> = {};
  const children: Placed[] = [];
  nodes.forEach((node, at) => {
    if (!node?.id || windows[node.id]) return;
    windows[node.id] = cleaned(node);
    const width = node.width ?? sizeOf(node.type).width;
    const height = sizesItself(node.type)
      ? undefined
      : (node.height ?? SIZE.height);
    children.push({
      tile: leaf(node.id),
      x: node.position?.x ?? 0,
      y: node.position?.y ?? 0,
      width,
      height,
      z: at + 1,
    });
  });
  return {
    windows,
    root: emptyCanvas(
      children,
      isViewport(saved?.viewport) ? saved.viewport : VIEW,
    ),
    floats: [],
    left: null,
    away: {},
  };
}

/** A tree saved before tiles had names: a group's name was on its place on the canvas, and tabs held windows and named the shown one. */
function named(tile: Tile): Tile {
  if (tile?.kind === 'canvas' && Array.isArray(tile.children)) {
    for (const placed of tile.children as LegacyPlaced[]) {
      if (placed?.name !== undefined && placed.tile)
        placed.tile.name ??= placed.name;
      delete placed?.name;
      named(placed?.tile);
    }
  } else if (
    (tile?.kind === 'split' || tile?.kind === 'tabs') &&
    Array.isArray(tile.children)
  ) {
    tile.children.forEach(named);
    if (tile.kind === 'tabs') {
      const shown = tile.children.find(
        (child) => child?.kind === 'leaf' && child.window === tile.active,
      );
      if (shown) tile.active = shown.id;
    }
  }
  return tile;
}

export function loadBoard(id: string, scope = profile): Shared {
  const saved = read(`${scope}albedo.board.v3:${id}`);
  if (
    !saved ||
    !isRecord(saved.root) ||
    typeof saved.root.kind !== 'string' ||
    !isRecord(saved.windows)
  )
    return fromCanvas(read(`${scope}albedo.board.v2:${id}`));
  const windows: Record<string, Window> = {};
  for (const window of Object.values(saved.windows as Record<string, Window>))
    if (window?.id) windows[window.id] = cleaned(window);
  let root: Tile = named(saved.root as Tile);
  for (const missing of windowsIn(root).filter((window) => !windows[window]))
    root = removeWindow(root, missing);
  if (!valid(root))
    root = emptyCanvas(
      Object.keys(windows).map((window, at) => ({
        tile: leaf(window),
        x: at * 40,
        y: at * 40,
        width: SIZE.width,
        height: SIZE.height,
        z: at + 1,
      })),
    );
  const floats: Float[] = (
    Array.isArray(saved.floats) ? (saved.floats as Float[]) : []
  ).filter(
    (float) =>
      float?.tile?.kind === 'leaf' &&
      windows[float.tile.window] &&
      !pathTo(root, float.tile.window),
  );
  // A note never sits in a tile: one tiled before notes floated floats now.
  for (const note of windowsIn(root).filter(
    (window) => windows[window].type === 'note' && !canvasOf(root, window),
  )) {
    root = removeWindow(root, note);
    floats.push({
      tile: leaf(note),
      x: 40 + floats.length * 24,
      y: 40 + floats.length * 24,
      width: NOTE.width,
      z: floats.length + 1,
    });
  }
  const shown = new Set([
    ...windowsIn(root),
    ...floats.map((float) => float.tile.window),
  ]);
  for (const window of Object.keys(windows))
    if (!shown.has(window)) delete windows[window];
  const left =
    isRecord(saved.left) &&
    isRecord(saved.left.canvas) &&
    saved.left.canvas.kind === 'canvas' &&
    isRecord(saved.left.tiled) &&
    typeof saved.left.tiled.kind === 'string'
      ? {
          canvas: named(saved.left.canvas as Canvas) as Canvas,
          tiled: named(saved.left.tiled as Tile),
        }
      : null;
  const away: Record<string, Away> = {};
  for (const [awayId, gone] of Object.entries(
    (isRecord(saved.away) ? saved.away : {}) as Record<
      string,
      Away & { window?: Window }
    >,
  )) {
    const awayRoot = gone?.root?.kind ? gone.root : undefined;
    // Saved when only a window popped out, as `window`.
    const pane =
      gone?.window?.id === awayId
        ? {
            tile:
              (awayRoot && pathTo(awayRoot, awayId)?.at(-1)) || leaf(awayId),
            windows: { [awayId]: gone.window },
          }
        : gone;
    if (!pane?.tile?.kind || typeof pane.windows !== 'object') continue;
    away[awayId] = {
      tile: pane.tile,
      windows: Object.fromEntries(
        Object.entries(pane.windows).map(([window, record]) => [
          window,
          cleaned(record),
        ]),
      ),
      spot: gone.spot ?? null,
      root: awayRoot,
    };
  }
  const { changed } = saved as Partial<Shared>;
  return { windows, root, floats, left, away, changed };
}

/** The tree with each canvas's view as it now stands. */
export function withViews(root: Tile, views: Record<string, Viewport>): Tile {
  let next = root;
  for (const canvas of canvases(root))
    if (views[canvas.id])
      next = update(
        next,
        canvas.id,
        (tile) => ({ ...tile, viewport: views[canvas.id] }) as Canvas,
      );
  return next;
}

/** A board as saved. `changed` is when each window was last closed, or each note written in: a window missing from it and from `windows` was never known to the page that saved. */
export type Shared = Saved & { changed?: Record<string, number> };

/** Whether two parts of a board match, but for the canvases' views, which are each page's own. */
function same(a: unknown, b: unknown): boolean {
  const text = (part: unknown) =>
    JSON.stringify(part, (key, value) => (key === 'viewport' ? 0 : value));
  return text(a) === text(b);
}

/** Peers may encode the same JSON object in different key orders. */
export function canonical(value: unknown) {
  return JSON.stringify(value, (name, part) => {
    if (name === 'viewport') return 0;
    if (!part || typeof part !== 'object' || Array.isArray(part)) return part;
    return Object.fromEntries(
      Object.keys(part)
        .sort()
        .map((key) => [key, part[key]]),
    );
  });
}

/** What this page and another made of `base`, as one board. A window goes only when one of them closed it. */
function joined(
  base: Saved,
  mine: Shared,
  theirs: Shared,
  equal = same,
): Saved {
  /** Mine when nothing differs, so what shows it does not start again. */
  const pick = <T>(was: T, own: T, other: T, both = own): T => {
    if (equal(own, other) || equal(other, was)) return own;
    return equal(own, was) ? other : both;
  };
  const windows: Record<string, Window> = {};
  for (const id of Object.keys({ ...theirs.windows, ...mine.windows })) {
    const [own, other, was] = [mine, theirs, base].map((at) => at.windows[id]);
    const [here, gone] = own ? [mine, theirs] : [theirs, mine];
    if (own && other) windows[id] = pick(was, own, other);
    else if ((gone.changed?.[id] ?? 0) <= (here.changed?.[id] ?? 0))
      windows[id] = own ?? other;
  }
  let moved = theirs.root;
  for (const canvas of canvases(mine.root))
    for (const placed of canvas.children) {
      const { x, y, width, height } = placed;
      const was = placedNodeOf(base.root, nodeIdOf(placed))?.placed;
      if (
        !was ||
        same([x, y, width, height], [was.x, was.y, was.width, was.height])
      )
        continue;
      moved = update(moved, canvas.id, (tile) => ({
        ...(tile as Canvas),
        children: (tile as Canvas).children.map((child) =>
          nodeIdOf(child) === nodeIdOf(placed)
            ? { ...child, x, y, width, height }
            : child,
        ),
      }));
    }
  const views = canvases(mine.root).map(({ id, viewport }) => [id, viewport]);
  return {
    windows,
    root: withViews(
      pick(base.root, mine.root, theirs.root, moved),
      Object.fromEntries(views),
    ),
    floats: pick(base.floats, mine.floats, theirs.floats),
    left: pick(base.left, mine.left, theirs.left),
    away: pick(base.away, mine.away, theirs.away),
  };
}

/** The saved record of one board, which every page with that board open writes. `now` is the board here, and `show` shows it as another page left it, or is false when it cannot. */
export class SharedBoard {
  #key: string;
  version = 0;
  /** The board as this page last saved it or took it in. */
  #base: Shared;

  constructor(
    private id: string,
    loaded: Shared,
    private now: () => Saved,
    private show: (next: Saved) => boolean,
  ) {
    this.#key = `${profile}albedo.board.v3:${id}`;
    this.#base = loaded;
  }

  /** Follows what other pages save. Returns how to stop. */
  follow(): () => void {
    const heard = ({ key }: StorageEvent) => {
      if (key !== this.#key || !this.#take()) return;
      // Written over something of this page's that it had not seen.
      if (!same(this.now(), { ...this.#base, changed: undefined })) this.save();
    };
    addEventListener('storage', heard);
    return () => removeEventListener('storage', heard);
  }

  save() {
    const current = this.snapshot();
    if (current) this.#persist(current);
  }

  snapshot(): Shared | undefined {
    return this.#take() ? this.#own() : undefined;
  }

  #persist(next: Shared) {
    localStorage.setItem(this.#key, JSON.stringify(next));
    this.#base = next;
    this.version++;
  }

  /** Merge against the last mesh revision, including edits still waiting to save here. */
  receive(base: Shared | undefined, theirs: Shared) {
    const mine = this.snapshot();
    if (!mine || Object.keys(mine.away).length) return false;
    const next = joined(
      base ?? mine,
      mine,
      theirs,
      (a, b) => canonical(a) === canonical(b),
    );
    for (const own of Object.values(mine.windows)) {
      // Drafts never leave this page's storage. A remote update cannot send or discard one.
      if (own.type === 'note' && !own.data.sent) next.windows[own.id] = own;
      const other = next.windows[own.id];
      if (own.type === 'pty' && !own.data.shared && other?.type === 'pty')
        next.windows[own.id] = {
          ...other,
          data: { ...other.data, cwd: own.data.cwd, shared: undefined },
        };
    }
    if (!this.show(next)) return false;
    this.#persist({ ...this.now(), changed: changedTimes(mine, theirs) });
    return true;
  }

  /** The board here, with a time for what was closed or written since `#base`. */
  #own(): Shared {
    const now = this.now();
    const changed = { ...this.#base.changed };
    for (const [id, was] of Object.entries(this.#base.windows)) {
      const open = now.windows[id];
      if (!open || (was.type === 'note' && !same(open, was)))
        changed[id] = Date.now();
    }
    const times = Object.entries(changed).sort(([, a], [, b]) => a - b);
    return { ...now, changed: Object.fromEntries(times.slice(-200)) };
  }

  /** Brings what is saved now into this page's board, under what changed here. */
  #take(): boolean {
    if (!localStorage.getItem(this.#key)) return true;
    const [{ changed, ...mine }, theirs] = [this.#own(), loadBoard(this.id)];
    const next = joined(this.#base, { ...mine, changed }, theirs);
    if (!same(mine, next) && !this.show(next)) return false;
    this.#base = { ...theirs, changed: changedTimes({ changed }, theirs) };
    return true;
  }
}

function changedTimes(mine: Pick<Shared, 'changed'>, theirs: Shared) {
  const times = { ...mine.changed };
  for (const [id, at] of Object.entries(theirs.changed ?? {}))
    times[id] = Math.max(at, times[id] ?? 0);
  return times;
}

export function forgetSavedBoard(id: string): void {
  localStorage.removeItem(`${profile}albedo.board.v3:${id}`);
  localStorage.removeItem(`${profile}albedo.board.v2:${id}`);
}
