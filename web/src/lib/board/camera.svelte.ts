import { getViewportForBounds, type Viewport } from '@xyflow/svelte';
import {
  canvasOf,
  find,
  VIEW,
  type Canvas,
  type Placed,
  type Tile,
} from '../tiles/tree';
import { paneRect, revealOnViewport, revealTogetherViewport } from './geometry';
import { withViews } from './storage';
import {
  canvases,
  clamp,
  holderOf,
  placedBox,
  stepped,
  ZOOM,
  type Flow,
  type Window,
} from './types';

/**
 * Each canvas's viewport and live Svelte Flow handle for one board.
 * A canvas on a canvas is drawn at its own view inside the one around it,
 * so its windows show at both zooms (`shownOf`).
 */
export class BoardCamera {
  #views = $state.raw<Record<string, Viewport>>({});
  #flows = new Map<string, Flow>();
  #whenShown = new Map<string, (flow: Flow) => void>();
  #root: () => Tile;
  #expanded: () => string | null;

  constructor(root: () => Tile, expanded: () => string | null) {
    this.#root = root;
    this.#expanded = expanded;
  }

  /** Reactive snapshot of canvas viewports applied to `tile`. */
  stamp(tile: Tile): Tile {
    return withViews(tile, this.#views);
  }

  /** Reactive snapshot of current viewport overrides. */
  snapshot(): Record<string, Viewport> {
    return this.#views;
  }

  /** Drops stored viewport overrides for canvases entering the board fresh. */
  dropCanvases(tile: Tile) {
    const inside = new Set(canvases(tile).map((canvas) => canvas.id));
    this.#views = Object.fromEntries(
      Object.entries(this.#views).filter(([canvas]) => !inside.has(canvas)),
    );
  }

  /** A canvas calls this when it comes on screen; anything asked of it while hidden runs then. */
  attach(canvas: string, flow: Flow) {
    this.#flows.set(canvas, flow);
    const pending = this.#whenShown.get(canvas);
    this.#whenShown.delete(canvas);
    if (pending) requestAnimationFrame(() => pending(flow));
  }

  detach(canvas: string, flow: Flow) {
    if (this.#flows.get(canvas) === flow) this.#flows.delete(canvas);
  }

  hasFlow(canvas: string): boolean {
    return this.#flows.has(canvas);
  }

  screenToFlow(
    canvas: string,
    point: { x: number; y: number },
  ): { x: number; y: number } | null {
    return this.#flows.get(canvas)?.screenToFlowPosition(point) ?? null;
  }

  viewOf(canvas: string): Viewport {
    const tile = this.#views[canvas] ? null : find(this.#root(), canvas);
    return (
      this.#views[canvas] ?? (tile?.kind === 'canvas' ? tile.viewport : VIEW)
    );
  }

  /**
   * How much the canvas around `canvas` scales it on screen: the zoom it is
   * shown at there, 1 for one in the tiles or filling the board. Its pane is
   * drawn this much bigger and scaled back down (Canvas.svelte), so the flow
   * inside it works in screen pixels as a canvas in the tiles does.
   */
  scaleOf(canvas: string): number {
    const outer =
      this.#expanded() === canvas ? null : canvasOf(this.#root(), canvas);
    return outer ? this.shownOf(outer.id).zoom : 1;
  }

  /** A canvas's view as its flow has it, in the screen pixels of its pane: its own, scaled by the canvas around it. */
  shownOf(canvas: string): Viewport {
    const scale = this.scaleOf(canvas);
    const own = this.viewOf(canvas);
    return scale === 1
      ? own
      : { x: own.x * scale, y: own.y * scale, zoom: own.zoom * scale };
  }

  /** A view as a canvas's flow has it, as that canvas's own. */
  #own(canvas: string, { x, y, zoom }: Viewport): Viewport {
    const scale = this.scaleOf(canvas);
    return { x: x / scale, y: y / scale, zoom: zoom / scale };
  }

  /** The flow moved a canvas's view itself (a drag on empty canvas, the minimap); `viewport` is as the flow has it. */
  moved(canvas: string, viewport: Viewport) {
    const own = this.#own(canvas, viewport);
    const was = this.viewOf(canvas);
    if (
      Math.abs(own.x - was.x) +
        Math.abs(own.y - was.y) +
        Math.abs(own.zoom - was.zoom) <
      1e-6
    )
      return;
    this.#views = { ...this.#views, [canvas]: own };
    this.#follow(canvas);
  }

  /** The canvases on `canvas` keep their own views as it moves: each flow is told the view it now draws. */
  #follow(canvas: string) {
    const tile = find(this.#root(), canvas);
    for (const inner of tile ? canvases(tile) : [])
      if (inner !== tile)
        this.#flows.get(inner.id)?.setViewport(this.shownOf(inner.id));
  }

  /** Moves a canvas's view now, without animation (wheel and pinch); `viewport` is as its flow has it (`shownOf`). */
  setView(viewport: Viewport, canvas: string | undefined) {
    if (!canvas) return;
    const scale = this.scaleOf(canvas);
    const own = this.#own(canvas, viewport);
    const zoom = clamp(own.zoom, ZOOM);
    this.#views = { ...this.#views, [canvas]: { ...own, zoom } };
    this.#flows.get(canvas)?.setViewport({ ...viewport, zoom: zoom * scale });
    this.#follow(canvas);
  }

  glide(canvas: string, viewport: Viewport, duration: number) {
    this.#views = { ...this.#views, [canvas]: this.#own(canvas, viewport) };
    this.#flows.get(canvas)?.setViewport(viewport, { duration });
    this.#follow(canvas);
  }

  /** Zooms by a factor around a point on a canvas's pane, which stays under the pointer. */
  zoomAt(
    factor: number,
    point: { x: number; y: number },
    canvas: string | undefined,
  ) {
    if (!canvas) return;
    const { x, y, zoom } = this.shownOf(canvas);
    const scale = this.scaleOf(canvas);
    const next = clamp((zoom / scale) * factor, ZOOM) * scale;
    const by = next / zoom;
    this.setView(
      {
        x: point.x - (point.x - x) * by,
        y: point.y - (point.y - y) * by,
        zoom: next,
      },
      canvas,
    );
  }

  /** Glides a canvas's view to show every window on it, no closer than 100%. */
  fit(canvas: string | undefined) {
    const flow = canvas ? this.#flows.get(canvas) : undefined;
    const pane = paneRect(canvas);
    const nodes = flow?.getNodes() ?? [];
    if (!canvas || !flow || !pane || !nodes.length) return;
    const scale = this.scaleOf(canvas);
    // Not flow.fitView: that stays queued until its glide ends, and one cut short fits again on every change after.
    this.glide(
      canvas,
      getViewportForBounds(
        flow.getNodesBounds(nodes),
        pane.width,
        pane.height,
        ZOOM.min * scale,
        scale,
        // A bare number is whole pixels in this version of the library.
        '6%',
      ),
      260,
    );
  }

  zoomTo(zoom: number, canvas: string | undefined) {
    const pane = paneRect(canvas);
    if (pane)
      this.zoomAt(
        zoom / this.viewOf(canvas!).zoom,
        { x: pane.width / 2, y: pane.height / 2 },
        canvas,
      );
  }

  /** Zooms in or out by 5 points, landing on a multiple of 5. */
  stepZoom(by: 1 | -1, canvas: string | undefined) {
    if (!canvas) return;
    this.zoomTo(
      stepped(Math.round(this.viewOf(canvas).zoom * 100), by, 5) / 100,
      canvas,
    );
  }

  /**
   * Glides a canvas's view to centre a point on screen, at a zoom: 300 ms from
   * the middle of the pane, up to 500 ms from a corner.
   */
  centreOn(
    screen: { x: number; y: number },
    zoom: number,
    canvas: string | undefined,
  ) {
    const pane = paneRect(canvas);
    const flow = canvas ? this.#flows.get(canvas) : undefined;
    if (!flow || !pane) return;
    const away = Math.hypot(
      screen.x - (pane.left + pane.width / 2),
      screen.y - (pane.top + pane.height / 2),
    );
    const far = Math.min(1, away / (Math.hypot(pane.width, pane.height) / 2));
    const point = flow.screenToFlowPosition(screen);
    flow.setCenter(point.x, point.y, {
      zoom: zoom * this.scaleOf(canvas!),
      duration: 300 + 200 * far,
    });
  }

  revealOn(canvas: Canvas, placed: Placed, windows: Record<string, Window>) {
    const pane = paneRect(canvas.id);
    if (!pane || !this.#flows.has(canvas.id)) return;
    const next = revealOnViewport(
      placedBox(placed, windows),
      pane,
      this.shownOf(canvas.id),
    );
    if (next) this.glide(canvas.id, next, 240);
  }

  /**
   * Shows several windows on one canvas whole: by panning when they fit at
   * this zoom, else by zooming out as far as still reads; returns false when
   * the caller should fall back to revealing the last window alone.
   */
  revealTogether(ids: string[], windows: Record<string, Window>): boolean {
    const root = this.#root();
    const held = ids.map((id) => holderOf(root, id));
    const canvas = held.at(-1)?.canvas;
    const pane = paneRect(canvas?.id);
    if (
      !canvas ||
      !pane ||
      !this.#flows.has(canvas.id) ||
      held.some((at) => at?.canvas !== canvas)
    )
      return false;
    const next = revealTogetherViewport(
      held.map((at) => placedBox(at!.placed, windows)),
      pane,
      this.shownOf(canvas.id),
    );
    if (next === 'fallback') return false;
    if (next) this.glide(canvas.id, next, 300);
    return true;
  }

  /** Runs now when the canvas is on screen, else when it comes on screen; a window in no canvas needs none. */
  withFlow(canvas: string | undefined, run: (flow: Flow | null) => void) {
    const flow = canvas ? this.#flows.get(canvas) : undefined;
    if (flow || !canvas) run(flow ?? null);
    else this.#whenShown.set(canvas, run);
  }
}
