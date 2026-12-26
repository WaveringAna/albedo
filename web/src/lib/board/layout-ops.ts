import type { Viewport } from '@xyflow/svelte';
import { uuidv7 } from '../api/client';
import { windowTitle } from '../tiles/title';
import {
  addTab,
  canvasOf,
  childrenOf,
  extendBeside,
  find,
  frameOf,
  leaf,
  normalize,
  paneTrail,
  pathTo,
  place,
  raised,
  rearrange,
  remove as removeWindow,
  shape,
  split,
  splitBeside,
  tileOut,
  trail,
  update,
  valid,
  windows as windowsIn,
  type Canvas,
  type Placed,
  type Rect,
  type Side,
  type Squeezed,
  type Tile,
} from '../tiles/tree';
import { command } from '../ui/keys';
import {
  findFloatSpot,
  freeSpotOnCanvas,
  halving,
  paneRect,
  screenToCanvas,
  shownFrames,
  slotOf,
  tileElement,
} from './geometry';
import { withViews } from './storage';
import {
  CANVAS,
  canvases,
  GAP,
  GRAB,
  GROUP_EDGE,
  holderOf,
  isNotePlaced,
  nodeIdOf,
  NOTE,
  placedBox,
  SIZE,
  sizeOf,
  sizesItself,
  type Away,
  type Float,
  type Given,
  type Layout,
  type Left,
  type MoveOptions,
  type Spot,
  type Window,
} from './types';

/**
 * Where a new window goes: into the container of the window it came from
 * (or the selected one, or the last). On a canvas, at a free spot beside
 * it; in tabs, as a tab. In the tiles it splits the preselected tile, or
 * the tile of the window it came from, or else the biggest, along its
 * longer side, where both halves keep LEAST; with no such room anywhere it
 * joins the selected window (or the biggest tile) as a tab. `add` is what
 * goes there, window `id`'s leaf unless a pane coming back brings its own.
 */
export function placeNewWindow(options: {
  root: Tile;
  id: string;
  width: number;
  height: number | undefined;
  windows: Record<string, Window>;
  selected: string | null;
  presel: { pane: string; side: Side } | null;
  shownOf: (canvas: string) => Viewport;
  near?: string;
  add?: Tile;
}): Tile {
  const {
    root,
    id,
    width,
    height,
    windows,
    selected,
    presel,
    shownOf,
    near,
    add = leaf(id),
  } = options;
  const shown = shownFrames(root);
  const rectOf = (tile: Tile) =>
    shown.find((frame) => frame.tile === tile)?.rect;
  const beside =
    presel && presel.pane !== id ? frameOf(root, presel.pane) : null;
  if (presel && beside && halving(beside, rectOf(beside), presel.side))
    return splitBeside(root, beside.id, add, presel.side);
  const anchor =
    [near, selected].find(
      (candidate) =>
        candidate && candidate !== id && paneTrail(root, candidate),
    ) ??
    windowsIn(root)
      .filter((window) => window !== id)
      .at(-1);
  const path = anchor ? paneTrail(root, anchor) : null;
  // A selected canvas takes the new window itself.
  const container =
    path?.at(-1)?.kind === 'canvas'
      ? path.at(-1)
      : path && path.length > 1
        ? path[path.length - 2]
        : path
          ? null
          : root;
  if (container?.kind === 'canvas')
    return place(
      root,
      container.id,
      add,
      freeSpotOnCanvas(
        container,
        id,
        width,
        height,
        windows,
        shownOf(container.id),
        selected,
        anchor,
      ),
    );
  if (container?.kind === 'tabs') return addTab(root, container.id, add);
  if (!path) return update(root, root.id, () => add);
  const own = anchor === near || !shown.length ? path[path.length - 1] : null;
  const ownSide = own && halving(own, rectOf(own));
  if (own && ownSide) return splitBeside(root, own.id, add, ownSide);
  const biggest = [...shown].sort(
    (a, b) => b.rect.width * b.rect.height - a.rect.width * a.rect.height,
  );
  const roomy = biggest.find((frame) => halving(frame.tile, frame.rect));
  if (roomy)
    return splitBeside(
      root,
      roomy.tile.id,
      add,
      halving(roomy.tile, roomy.rect)!,
    );
  const selectedTile =
    selected && !canvasOf(root, selected) ? frameOf(root, selected) : null;
  return addTab(root, (selectedTile ?? biggest[0].tile).id, add);
}

/** Writes where Svelte Flow has dragged or sized a canvas's children. */
export function arrangeCanvasNodes(
  root: Tile,
  windows: Record<string, Window>,
  canvas: string,
  nodes: {
    id: string;
    position: { x: number; y: number };
    width?: number;
    height?: number;
  }[],
): Tile {
  const tile = find(root, canvas);
  if (tile?.kind !== 'canvas') return root;
  const byId = new Map(nodes.map((node) => [node.id, node]));
  let changed = false;
  const children = tile.children.map((placed) => {
    const node = byId.get(nodeIdOf(placed));
    if (!node) return placed;
    const width = node.width ?? placed.width;
    const height =
      placed.tile.kind === 'leaf' &&
      sizesItself(windows[placed.tile.window]?.type)
        ? undefined
        : (node.height ?? placed.height);
    if (
      node.position.x === placed.x &&
      node.position.y === placed.y &&
      width === placed.width &&
      height === placed.height
    )
      return placed;
    changed = true;
    return {
      ...placed,
      x: node.position.x,
      y: node.position.y,
      width,
      height,
    };
  });
  return changed ? update(root, canvas, () => ({ ...tile, children })) : root;
}

/**
 * Extracts window or tile `ids` from `root` and `windows`, returning the
 * taken `Given` bundle plus the removed tile ids and window ids.
 */
export function extractGiven(
  boardRoot: Tile,
  boardWindows: Record<string, Window>,
  views: Record<string, Viewport>,
  shownOf: (canvas: string) => Viewport,
  ids: string | string[],
): { given: Given; tiles: Tile[]; moving: string[] } | null {
  const root = withViews(boardRoot, views);
  const paths = (Array.isArray(ids) ? ids : [ids])
    .map((id) =>
      boardWindows[id] ? (pathTo(root, id) ?? []) : trail(root, id),
    )
    .filter((path) => path.length);
  const tiles = paths
    .map((path) => path.at(-1)!)
    .filter(
      (tile, _, all) =>
        !all.some((other) => other !== tile && trail(other, tile.id).length),
    );
  if (!tiles.length) return null;
  let rest = boardRoot;
  for (const tile of tiles)
    if (find(rest, tile.id)) rest = update(rest, tile.id, () => null);
  if (
    !windowsIn(rest).length &&
    canvases(rest).every((canvas) => canvas.id === boardRoot.id)
  )
    return null;
  const kept = new Set(tiles.map((tile) => tile.id));
  const keepOnly = (tile: Tile): Tile | null => {
    if (kept.has(tile.id)) return tile;
    if (tile.kind === 'leaf') return null;
    if (tile.kind === 'canvas') {
      const children = tile.children.flatMap((placed): Placed[] => {
        const next = normalize(keepOnly(placed.tile));
        if (!next) return [];
        if (next === placed.tile) return [placed];
        const shown = tileElement(next.id)?.getBoundingClientRect();
        const box = shown && screenToCanvas(tile.id, shownOf(tile.id), shown);
        const own =
          next.kind === 'leaf' && sizesItself(boardWindows[next.window]?.type);
        return [
          box
            ? {
                ...placed,
                tile: next,
                ...box,
                height: own ? undefined : box.height,
              }
            : { ...placed, tile: next },
        ];
      });
      if (!children.length) return null;
      if (
        children.length === tile.children.length &&
        children.every((placed, at) => placed === tile.children[at])
      )
        return tile;
      return { ...tile, id: uuidv7(), name: undefined, children };
    }
    if (tile.kind === 'tabs') {
      const children = tile.children.flatMap((child) => {
        const next = keepOnly(child);
        return next ? [next] : [];
      });
      if (!children.length) return null;
      if (
        children.length === tile.children.length &&
        children.every((child, at) => child === tile.children[at])
      )
        return tile;
      return { ...tile, id: uuidv7(), name: undefined, children };
    }
    const children = tile.children.map(keepOnly);
    if (children.every((child) => !child)) return null;
    if (children.every((child, at) => child === tile.children[at])) return tile;
    return {
      ...tile,
      id: uuidv7(),
      name: undefined,
      children: children.filter((child): child is Tile => child !== null),
      sizes: tile.sizes.filter((_, at) => children[at] !== null),
    };
  };
  const trailPaths = tiles.map((tile) => trail(root, tile.id));
  let shared = root;
  for (
    let at = 0;
    trailPaths.every((path) => path[at] && path[at] === trailPaths[0][at]);
    at++
  )
    shared = trailPaths[0][at];
  const taken = normalize(keepOnly(shared));
  if (!taken) return null;
  const moving = windowsIn(taken);
  const windows = Object.fromEntries(
    moving.map((window) => [window, boardWindows[window]]),
  );
  const name =
    taken.kind === 'leaf'
      ? windowTitle(windows[taken.window])
      : (taken.name ?? '');
  return {
    given: {
      name,
      root: taken.kind === 'leaf' ? taken : { ...taken, name: undefined },
      windows,
    },
    tiles,
    moving,
  };
}

export function spotOfPane(root: Tile, id: string): Spot | null {
  const path = paneTrail(root, id);
  const own = path?.at(-1);
  const holder = path?.at(-2);
  if (!own || !holder) return null;
  if (holder.kind === 'canvas') {
    const {
      tile: _,
      z: __,
      ...at
    } = holder.children.find((placed) => placed.tile === own)!;
    return { canvas: holder.id, at };
  }
  const siblings = childrenOf(holder);
  const index = siblings.indexOf(own);
  const before = siblings[index - 1];
  const after = siblings[index + 1];
  const near = before ?? after;
  if (holder.kind === 'tabs')
    return {
      beside: near ? [holder.id, near.id] : [holder.id],
      where: 'tab',
      index,
    };
  if (!near) return null;
  const row = holder.kind === 'split' && holder.axis === 'row';
  return {
    beside: [near.id],
    where: before ? (row ? 'right' : 'bottom') : row ? 'left' : 'top',
  };
}

/** Where a pane coming back goes: into the layout it left while nothing else has moved since, else its spot, else as new. */
export function putBackAway(options: {
  root: Tile;
  windows: Record<string, Window>;
  tile: Tile;
  gone: Away;
  squeeze: (next: Tile) => Squeezed | null;
  placeNew: (
    root: Tile,
    id: string,
    width: number,
    height: number | undefined,
    near?: string,
    add?: Tile,
  ) => Tile;
}): Tile {
  const { root, windows, tile, gone, squeeze, placeNew } = options;
  const { spot, root: prevRoot } = gone;
  const type = tile.kind === 'leaf' ? windows[tile.window]?.type : undefined;
  if (
    prevRoot &&
    shape(update(prevRoot, gone.tile.id, () => null)) === shape(root)
  )
    return update(prevRoot, gone.tile.id, () => tile);
  if (spot && 'canvas' in spot) {
    const canvas = find(root, spot.canvas);
    const { at } = spot;
    const height = at.height ?? sizeOf(type).height;
    const clear = (box: Rect) =>
      at.x >= box.x + box.width ||
      at.x + at.width <= box.x ||
      at.y >= box.y + box.height ||
      at.y + height <= box.y;
    if (
      canvas?.kind === 'canvas' &&
      canvas.children.every(
        (placed) =>
          isNotePlaced(placed, windows) || clear(placedBox(placed, windows)),
      )
    )
      return place(root, canvas.id, tile, at);
  } else if (spot) {
    const target = spot.beside.find((beside) => find(root, beside));
    const next =
      target &&
      (spot.where === 'tab'
        ? addTab(root, target, tile, spot.index)
        : splitBeside(root, target, tile, spot.where));
    if (next && valid(next) && find(next, tile.id) && !squeeze(next))
      return next;
  }
  if (tile.kind === 'leaf')
    return placeNew(
      root,
      tile.window,
      spot && 'canvas' in spot ? spot.at.width : sizeOf(type).width,
      undefined,
    );
  const size = spot && 'canvas' in spot ? spot.at : CANVAS;
  return placeNew(root, tile.id, size.width, size.height, undefined, tile);
}

/**
 * The canvas this board left for the layout it has now, as it was, when
 * nothing has moved since but windows opened or closed: closed ones are left
 * out, opened ones placed as new. Null when there is none to go back to.
 */
export function cameBackToCanvas(
  root: Tile,
  floats: Float[],
  windows: Record<string, Window>,
  left: Left | null,
  placeNew: (
    nextRoot: Tile,
    id: string,
    width: number,
    height: number | undefined,
  ) => Tile,
): { canvas: Canvas; opened: string[] } | null {
  if (!left) return null;
  const now = new Set([
    ...windowsIn(root),
    ...floats.map((float) => float.tile.window),
  ]);
  const was = new Set(windowsIn(left.tiled));
  const without = (tree: Tile, keep: Set<string>) =>
    windowsIn(tree).reduce(
      (tile, window) => (keep.has(window) ? tile : removeWindow(tile, window)),
      tree,
    );
  if (shape(without(left.tiled, now)) !== shape(without(root, was)))
    return null;
  let next: Tile = without(left.canvas, now);
  const opened = [...now].filter(
    (window) => !pathTo(next, window) && windows[window]?.type !== 'note',
  );
  for (const window of opened)
    next = placeNew(next, window, SIZE.width, undefined);
  return next.kind === 'canvas' ? { canvas: next, opened } : null;
}

export function ungroupOnCanvas(
  root: Tile,
  windows: Record<string, Window>,
  at: { canvas: Canvas; placed: Placed },
  shown: Viewport,
): Tile | null {
  if (!paneRect(at.canvas.id)) return null;
  const parts = childrenOf(at.placed.tile).map((part, index): Placed => {
    const rect = tileElement(part.id)?.getBoundingClientRect();
    const box = (rect && screenToCanvas(at.canvas.id, shown, rect)) ?? {
      x: at.placed.x + index * 40,
      y: at.placed.y + index * 40,
      width: SIZE.width,
      height: at.placed.height,
    };
    const sized =
      part.kind === 'leaf' && sizesItself(windows[part.window]?.type);
    return {
      tile: part,
      ...box,
      height: sized ? undefined : box.height,
      z: 0,
    };
  });
  const children = at.canvas.children.flatMap((placed) =>
    placed === at.placed ? parts : [placed],
  );
  return update(root, at.canvas.id, () => ({
    ...at.canvas,
    children: raised(children, (placed) => parts.includes(placed)),
  }));
}

/** Gathers tiles into a named split where the first of them is, in the order they are laid out. */
export function gatherIntoSection(
  root: Tile,
  tiles: Tile[],
): { root: Tile; sectionId: string } {
  const [first, ...rest] = tiles;
  const shown = tileElement(first.id)?.getBoundingClientRect();
  const order = (tile: Tile): Tile[] =>
    tiles.includes(tile) ? [tile] : childrenOf(tile).flatMap(order);
  const section = {
    ...split(
      shown && shown.height > shown.width ? 'column' : 'row',
      order(root),
    ),
    name: 'section',
  };
  let next = root;
  for (const tile of rest) next = update(next, tile.id, () => null);
  return {
    root: update(next, first.id, () => section),
    sectionId: section.id,
  };
}

/** Makes panes on a canvas a named group laid out by where they are on screen, placed where they are; null when the canvas is not on screen. */
export function groupOnCanvas(
  root: Tile,
  canvas: string,
  shown: Viewport,
  picked: Tile[],
): { root: Tile; sectionId: string } | null {
  const boxOf = (tile: Tile) => {
    const rect = tileElement(tile.id)?.getBoundingClientRect();
    return rect && screenToCanvas(canvas, shown, rect);
  };
  const parts = picked.flatMap((tile, z): Placed[] => {
    const box = boxOf(tile);
    return box ? [{ tile, ...box, z }] : [];
  });
  if (parts.length < picked.length) return null;
  const section = { ...tileOut(parts)!, name: 'section' };
  // As big as the windows are, side by side or stacked as they are tiled, not as far apart as they sat.
  const size = (tile: Tile): { width: number; height: number } => {
    const part =
      parts.find((candidate) => candidate.tile === tile) ??
      (tile.kind === 'leaf' || tile.kind === 'canvas' ? boxOf(tile) : null);
    if (part) return { width: part.width, height: part.height! };
    const sizes = childrenOf(tile).map(size);
    const sum = (key: 'width' | 'height') =>
      sizes.reduce((total, item) => total + item[key], 0);
    const most = (key: 'width' | 'height') =>
      Math.max(...sizes.map((item) => item[key]));
    return tile.kind === 'split' && tile.axis === 'row'
      ? { width: sum('width'), height: most('height') }
      : { width: most('width'), height: sum('height') };
  };
  const { width, height } = size(section);
  let next = root;
  for (const tile of picked) next = update(next, tile.id, () => null);
  return {
    root: place(next, canvas, section, {
      x: Math.min(...parts.map((part) => part.x)) - GROUP_EDGE.width / 2,
      y: Math.min(...parts.map((part) => part.y)) - GROUP_EDGE.top,
      width: width + GROUP_EDGE.width,
      height: height + GROUP_EDGE.height,
    }),
    sectionId: section.id,
  };
}

/** Takes `inner` off `outer`, its children kept their size and put where they show; off screen, where its corner was. */
export function spillInnerCanvas(
  root: Tile,
  inner: Canvas,
  outer: Canvas,
  innerView: Viewport,
  innerShown: Viewport,
  outerShown: Viewport,
): Tile {
  const corner = outer.children.find((placed) => placed.tile === inner) ?? {
    x: 0,
    y: 0,
  };
  const pane = paneRect(inner.id);
  const children = inner.children.map((placed): Placed => {
    const at =
      pane &&
      screenToCanvas(outer.id, outerShown, {
        left: pane.left + innerShown.x + placed.x * innerShown.zoom,
        top: pane.top + innerShown.y + placed.y * innerShown.zoom,
      });
    return {
      ...placed,
      ...(at
        ? { x: at.x, y: at.y }
        : {
            x: corner.x + innerView.x + placed.x * innerView.zoom,
            y: corner.y + innerView.y + placed.y * innerView.zoom,
          }),
    };
  });
  return update(root, outer.id, (tile) =>
    tile.kind === 'canvas'
      ? {
          ...tile,
          children: raised(
            [
              ...tile.children.filter((placed) => placed.tile !== inner),
              ...children,
            ],
            (placed) => children.includes(placed),
          ),
        }
      : tile,
  );
}

/** Notes and chips on a canvas take their own height; a tile of windows placed on one needs one. */
export function settleCanvases(
  root: Tile,
  windows: Record<string, Window>,
): Tile {
  let next = root;
  for (const canvas of canvases(root)) {
    const children = canvas.children.map((placed) => {
      const own =
        placed.tile.kind === 'leaf' &&
        sizesItself(windows[placed.tile.window]?.type);
      return {
        ...placed,
        height: own ? undefined : placed.height || SIZE.height,
      };
    });
    next = update(next, canvas.id, (tile) => ({ ...tile, children }) as Canvas);
  }
  return next;
}

/**
 * A whole canvas child split to take a window beside it grows by that
 * window rather than halving: the two keep their sizes, the one dropped on
 * stays where it was, and a window becoming a group makes room for the
 * group's header and edge. A window moved within its own group (`home`,
 * its windows before the move) has its room there already.
 */
export function makeRoomOnCanvas(options: {
  root: Tile;
  windows: Record<string, Window>;
  onto: Tile;
  window: string;
  side: Side;
  from: Placed | null;
  shown: DOMRect | undefined;
  home: string[];
  shownOf: (canvas: string) => Viewport;
}): Tile {
  const { root, windows, onto, window, side, from, shown, home, shownOf } =
    options;
  const { canvas, placed } = holderOf(root, window) ?? {};
  if (
    !canvas ||
    !placed ||
    placed.tile.kind === 'leaf' ||
    !childrenOf(placed.tile).includes(onto)
  )
    return root;
  if (windowsIn(onto).every((other) => home.includes(other))) return root;
  const zoom = shownOf(canvas.id).zoom;
  const width =
    from?.width ??
    (shown ? shown.width / zoom : sizeOf(windows[window]?.type).width);
  const height = from?.height ?? (shown ? shown.height / zoom : 0);
  const held =
    onto.kind === 'leaf'
      ? (slotOf(onto.window)?.getBoundingClientRect().height ?? 0) / zoom
      : 0;
  const fresh =
    onto.kind === 'leaf' ? GROUP_EDGE : { width: 0, height: 0, top: 0 };
  const across = side === 'left' || side === 'right';
  const grown = {
    ...placed,
    x: placed.x - (side === 'left' ? width : 0) - fresh.width / 2,
    y: placed.y - (side === 'top' ? height : 0) - fresh.top,
    width: placed.width + (across ? width : 0) + fresh.width,
    height: (placed.height ?? held) + (across ? 0 : height) + fresh.height,
  };
  return update(root, canvas.id, () => ({
    ...canvas,
    children: canvas.children.map((child) =>
      child === placed ? grown : child,
    ),
  }));
}

/**
 * Computes the layout update for `makeSection`, returning either an error
 * message or the resulting root and section id.
 */
export function buildSectionFromPicked(options: {
  root: Tile;
  windows: Record<string, Window>;
  picked: Set<string>;
  shownOf: (canvas: string) => Viewport;
}): { error: string } | { root: Tile; sectionId: string } {
  const { root, windows, picked, shownOf } = options;
  const paths = [...picked]
    .map((id) => (windows[id] ? (pathTo(root, id) ?? []) : trail(root, id)))
    .filter((path) => path.length);
  // What lies inside another pick goes with it.
  const tiles = paths
    .map((path) => path.at(-1)!)
    .filter(
      (tile, _, allTiles) =>
        !allTiles.some(
          (other) => other !== tile && trail(other, tile.id).length,
        ),
    );
  if (tiles.length < 2 && paths.length > 1)
    return {
      error:
        'one of those holds the other: pick a section or what is in it, not both',
    };
  if (tiles.length < 2)
    return {
      error: `pick two or more: ${command}-click title bars, section headers or a canvas`,
    };
  const homes = new Set(
    tiles.map((tile) => canvasOf(root, tile.id)?.id ?? null),
  );
  if (homes.size > 1)
    return {
      error: homes.has(null)
        ? 'some of those are on a canvas and some in the tiles'
        : 'those are on different canvases',
    };
  let shared: Tile | null = null;
  for (
    let at = 0;
    paths.every((path) => path[at] && path[at] === paths[0][at]);
    at++
  )
    shared = paths[0][at];
  const covered = (tile: Tile): boolean =>
    tiles.includes(tile) ||
    ((tile.kind === 'split' || tile.kind === 'tabs') &&
      tile.children.every(covered));
  const [canvas] = homes;
  if (
    shared &&
    (shared.kind === 'split' || shared.kind === 'tabs') &&
    covered(shared)
  ) {
    const sectionId = shared.id;
    return {
      sectionId,
      root: update(root, sectionId, (tile) => ({
        ...tile,
        name: tile.name ?? 'section',
      })),
    };
  }
  if (canvas && shared?.kind === 'canvas') {
    const grouped = groupOnCanvas(root, canvas, shownOf(canvas), tiles);
    return grouped ?? { error: 'show that canvas first' };
  }
  const gathered = gatherIntoSection(root, tiles);
  return {
    sectionId: gathered.sectionId,
    root: settleCanvases(gathered.root, windows),
  };
}

/**
 * Reconciles an undo/redo step's saved layout against the windows open `now`.
 * One the layout does not know opened by itself since, and stays where it is.
 */
export function reconcileStepLayout(
  layout: Layout,
  now: { root: Tile; floats: Float[]; windows: Record<string, Window> },
  placeNew: (
    root: Tile,
    id: string,
    width: number,
    height: number | undefined,
  ) => Tile,
): { root: Tile; floats: Float[] } {
  const { windows } = now;
  let root = layout.root;
  for (const window of windowsIn(root))
    if (!windows[window]) root = removeWindow(root, window);
  const floats = layout.floats.filter((float) => windows[float.tile.window]);
  const shown = new Set([
    ...windowsIn(root),
    ...floats.map((float) => float.tile.window),
  ]);
  for (const window of Object.values(windows)) {
    if (shown.has(window.id)) continue;
    const float = now.floats.find(({ tile }) => tile.window === window.id);
    const at = holderOf(now.root, window.id);
    if (float) floats.push(float);
    else if (
      at?.placed.tile.kind === 'leaf' &&
      find(root, at.canvas.id)?.kind === 'canvas'
    ) {
      const { tile, z: _, ...rect } = at.placed;
      root = place(root, at.canvas.id, tile, rect);
    } else if (window.type === 'note')
      floats.push({
        tile: leaf(window.id),
        ...findFloatSpot(),
        width: NOTE.width,
        z: floats.length + 1,
      });
    else root = placeNew(root, window.id, SIZE.width, undefined);
  }
  return { root: settleCanvases(root, windows), floats };
}

/** Raises the tile along every canvas ancestor in `path`. */
export function raiseAlongPath(root: Tile, path: Tile[] | null): Tile {
  let next = root;
  path?.forEach((tile, at) => {
    if (tile.kind !== 'canvas' || at === path.length - 1) return;
    const lifted = path[at + 1].id;
    next = update(next, tile.id, (canvas) => {
      if (canvas.kind !== 'canvas') return canvas;
      const children = raised(
        canvas.children,
        (child) => child.tile.id === lifted,
      );
      return children === canvas.children ? canvas : { ...canvas, children };
    });
  });
  return next;
}

/** Computes the rearranged root and floated notes for `Board.setRoot`. */
export function rearrangeBoardRoot(options: {
  root: Tile;
  floats: Float[];
  windows: Record<string, Window>;
  left: Left | null;
  kind: 'canvas' | 'split' | 'tabs';
  stamp: (tile: Tile) => Tile;
  viewOf: (canvas: string) => Viewport;
  placeNew: (
    nextRoot: Tile,
    id: string,
    width: number,
    height: number | undefined,
  ) => Tile;
}): {
  root: Tile;
  floats: Float[];
  floatedNotes: string[];
  left: Left | null;
  opened: string | undefined;
} {
  const { root, floats, windows, left, kind, stamp, viewOf, placeNew } =
    options;
  const rects = new Map<string, Rect>();
  for (const window of windowsIn(root)) {
    const rect = slotOf(window)?.getBoundingClientRect();
    if (rect?.width)
      rects.set(window, {
        x: rect.left,
        y: rect.top,
        width: rect.width,
        height: rect.height,
      });
  }
  const minX = Math.min(...[...rects.values()].map((rect) => rect.x));
  const minY = Math.min(...[...rects.values()].map((rect) => rect.y));
  for (const [window, rect] of rects)
    rects.set(window, {
      ...rect,
      x: Math.round(rect.x - minX),
      y: Math.round(rect.y - minY),
    });
  const leaving =
    root.kind === 'canvas' && kind !== 'canvas'
      ? (stamp(root) as Canvas)
      : null;
  const back =
    kind === 'canvas'
      ? cameBackToCanvas(root, floats, windows, left, placeNew)
      : null;
  let nextRoot = back?.canvas ?? rearrange(root, kind, rects);
  const floatedNotes: string[] = [];
  for (const note of windowsIn(nextRoot).filter(
    (window) => windows[window]?.type === 'note' && !canvasOf(nextRoot, window),
  )) {
    floatedNotes.push(note);
    nextRoot = removeWindow(nextRoot, note);
  }
  let nextFloats = floats;
  if (nextRoot.kind === 'canvas') {
    const { x, y, zoom } = viewOf(nextRoot.id);
    for (const float of floats)
      if (!pathTo(nextRoot, float.tile.window))
        nextRoot = place(nextRoot, nextRoot.id, float.tile, {
          x: (float.x - x) / zoom,
          y: (float.y - y) / zoom,
          width: float.width,
        });
    nextFloats = [];
  }
  const settled = settleCanvases(nextRoot, windows);
  return {
    root: settled,
    floats: nextFloats,
    floatedNotes,
    left: leaving && { canvas: leaving, tiled: settled },
    opened: back?.opened.at(-1),
  };
}

/** Computes the next root for moving a window onto a tile or canvas target. */
export function computeWindowMove(options: {
  root: Tile;
  windows: Record<string, Window>;
  window: string;
  target: string;
  where: Side | 'tab';
  move: MoveOptions;
  selected: string | null;
  shownOf: (canvas: string) => Viewport;
}): Tile | null {
  const { root, windows, window, target, where, move, selected, shownOf } =
    options;
  const { at, index, extend } = move;
  const own = pathTo(root, window)?.at(-1);
  if (own?.id === target) return null;
  const holder = holderOf(root, window);
  const from =
    holder && holder.placed.tile.kind === 'leaf' ? holder.placed : null;
  const home = windowsIn(holder?.placed.tile ?? leaf(window));
  const shown = slotOf(window)?.getBoundingClientRect();
  let next = removeWindow(root, window);
  const onto = find(next, target);
  if (extend && where !== 'tab')
    next = extendBeside(
      root,
      next,
      target,
      (extend === 'reorder' && own) || leaf(window),
      where,
      extend,
    );
  else if (!onto) return null;
  else if (onto.kind === 'canvas' && where === 'tab') {
    const width = Math.round(
      from?.width ?? shown?.width ?? sizeOf(windows[window].type).width,
    );
    const height =
      from?.height ?? (shown ? Math.round(shown.height) : undefined);
    const point =
      at &&
      screenToCanvas(onto.id, shownOf(onto.id), { left: at.x, top: at.y });
    const spot = point
      ? { x: point.x - GRAB.x, y: point.y - GRAB.y, width, height }
      : freeSpotOnCanvas(
          onto,
          window,
          width,
          height,
          windows,
          shownOf(onto.id),
          selected,
        );
    next = place(next, onto.id, leaf(window), spot);
  } else if (where === 'tab') next = addTab(next, onto.id, leaf(window), index);
  else
    next = makeRoomOnCanvas({
      root: splitBeside(next, onto.id, leaf(window), where),
      windows,
      onto,
      window,
      side: where,
      from,
      shown,
      home,
      shownOf,
    });
  if (next === root || !valid(next) || !pathTo(next, window)) return null;
  return next;
}

/** Computes the next root for moving a whole tile onto `target`. */
export function computeTileMove(
  root: Tile,
  id: string,
  target: string,
  where: Side | 'tab',
  index?: number,
  extend?: MoveOptions['extend'],
): Tile | null {
  const tile = find(root, id);
  if (!tile || find(tile, target)) return null;
  const rest = update(root, id, () => null);
  const next =
    where === 'tab'
      ? addTab(rest, target, tile, index)
      : extend === undefined
        ? splitBeside(rest, target, tile, where)
        : extendBeside(root, rest, target, tile, where, extend);
  if (
    next === root ||
    !valid(next) ||
    windowsIn(tile).some((window) => !pathTo(next, window))
  )
    return null;
  return next;
}
