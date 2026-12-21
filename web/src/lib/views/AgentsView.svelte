<script lang="ts">
  import { untrack } from 'svelte';
  import type { Session } from '../api';
  import { stateOf, watchFamily } from '../sessions/agents';
  import {
    BAR,
    CARD,
    fitView,
    hoverLineage,
    layoutTree,
    ranksOf,
    shapeOf,
    withoutInactive,
    type Placed,
  } from '../transcript/agentTree';
  import { boards } from '../board/boards.svelte';
  import { busy } from '../transcript/live.svelte';
  import LiveFace from '../LiveFace.svelte';
  import Button from '../ui/parts/Button.svelte';
  import { shortModelId } from '../ui/format';
  import { pixels, zoomFactor } from '../ui/wheel';

  // One family as a tree: active branches growing right, closed folds and
  // finished branches balanced left, with closed leaf sets folded per parent
  // into a `▸ N closed agents` deck that unfolds in place without shrinking
  // the active view. Hovering any card highlights its ancestor chain and
  // steps down gently across descendant depths.
  let {
    sessionId,
    onopen,
    onfit,
  }: {
    sessionId: string;
    onopen: (agent: Session) => void;
    onfit?: (content: { width: number; height: number }) => void;
  } = $props();

  /** The room around the tree when it is fitted. */
  const PAD = 48;
  /** Inside a card, either side. */
  const CARD_PAD = 12;
  /** How far a view may zoom, how far fitting may enlarge it, and the size the window is made for it at. */
  const SCALE = { min: 0.25, max: 2.5, fit: 1.35, home: 1.15 };

  let family = $state.raw<Session[]>([]);
  let loaded = $state(false);
  let failed = $state(false);
  let surface = $state<HTMLElement>();
  let box = $state({ width: 0, height: 0 });
  let view = $state({ x: 0, y: 0, k: 1 });
  let fitted = true;
  let drag = $state<{
    x: number;
    y: number;
    at: { x: number; y: number };
  } | null>(null);
  let expanded = $state.raw<Set<string>>(new Set());
  let hoveredId = $state<string | null>(null);

  $effect(() =>
    watchFamily(sessionId, (found) => {
      if (found) family = found;
      loaded = !!found;
      failed = !found;
    }),
  );

  // How wide a card wants to be: as wide as its name and short model or activity
  // snippet (up to a limit), measured in the fonts the card is drawn in.
  let fonts = $state(0);
  let ruler: CanvasRenderingContext2D | null = null;
  $effect(() => {
    document.fonts?.ready.then(() => fonts++);
  });

  function shortModel(model: string | null | undefined): string {
    if (!model) return 'no model yet';
    return shortModelId(model).replace(/^claude-/, '');
  }

  function snippetOf(session: Session, hideModel = false): string {
    const progress = session.current_progress?.findLast((item) =>
      item.title?.trim(),
    );
    if (progress?.title) return progress.title.trim();
    const line = session.activity?.lines.findLast((item) => item.text.trim());
    if (line?.text) return line.text.trim();
    if (session.role?.trim()) return session.role.trim();
    if (hideModel) return 'starting…';
    return shortModel(session.model);
  }

  function makeWanted() {
    fonts;
    ruler ??= document.createElement('canvas').getContext('2d');
    if (!surface || !ruler) return () => CARD.minWidth;
    const style = getComputedStyle(surface);
    const sans = style.fontFamily;
    const mono = style.getPropertyValue('--mono');
    const measure = (text: string, font: string) => {
      ruler!.font = font;
      return ruler!.measureText(text).width;
    };
    return (session: Session) => {
      const name = measure(
        session.name || 'untitled session',
        `500 12px ${sans}`,
      );
      if (session.id.startsWith('fold:')) {
        const sub = measure(shortModel(session.model), `10px ${mono}`);
        return Math.max(name, sub) + CARD_PAD * 2 + 16;
      }
      const tag = measure(shortModel(session.model), `10px ${mono}`);
      const top = name + (session.closed ? 16 : Math.max(48, tag + 14));
      const sub = session.closed
        ? 0
        : Math.min(220, measure(snippetOf(session), `11px ${sans}`));
      return Math.max(top, sub) + CARD_PAD * 2 + 8;
    };
  }

  const HIDE_KEY = 'albedo.agents.hideInactive';
  const remembered = () => {
    try {
      return localStorage.getItem(HIDE_KEY) === '1';
    } catch {
      return false;
    }
  };
  let hideInactive = $state(remembered());
  function toggleInactive() {
    hideInactive = !hideInactive;
    try {
      localStorage.setItem(HIDE_KEY, hideInactive ? '1' : '0');
    } catch {
      // Not remembered, still applied.
    }
  }
  const active = $derived(
    withoutInactive(
      family,
      sessionId,
      (session) => stateOf(session) === 'working',
    ),
  );
  const hasInactive = $derived(active.length < family.length);
  const shownFamily = $derived(hideInactive ? active : family);
  const hidden = $derived(family.length - shownFamily.length);

  // Siblings go working first, then by their latest turn; the order holds while a card is hovered.
  let settled = new Map<string, number[]>();
  const holding = $derived(hoveredId !== null);
  const ranks = $derived(
    (settled = ranksOf(family, busy, holding ? settled : undefined)),
  );
  const tree = $derived(
    layoutTree(
      shownFamily,
      sessionId,
      makeWanted(),
      expanded,
      (session) => ranks.get(session.id) ?? [],
    ),
  );
  const lineage = $derived(hoverLineage(tree.nodes, hoveredId));
  const working = $derived(
    new Set(family.filter(busy).map((session) => session.id)),
  );
  // The agents that have a window on this board.
  const shown = $derived(
    new Set(
      boards.board?.list.flatMap((node) =>
        node.type === 'session' ? [node.data.sessionId] : [],
      ) ?? [],
    ),
  );

  // The window sizes itself to hold the active/core tree (`fitBox`, ignoring unfolded closed pills) with its room around it.
  $effect(() => {
    if (tree.nodes.length) {
      onfit?.({
        width: tree.fitBox.width * SCALE.home + PAD * 2,
        height: tree.fitBox.height * SCALE.home + PAD * 2 + BAR,
      });
    }
  });

  const unscale = () =>
    surface && surface.clientWidth
      ? surface.getBoundingClientRect().width / surface.clientWidth
      : 1;

  function fit() {
    if (!tree.nodes.length || !box.width || !box.height) return;
    view = fitView(box, tree.fitBox, PAD, BAR, SCALE.min, SCALE.fit);
    fitted = true;
  }

  $effect(() => {
    tree;
    box.width;
    box.height;
    if (fitted) fit();
  });

  const AUTO_KEY = 'albedo.agents.autoFit';
  const rememberedAuto = () => {
    try {
      return localStorage.getItem(AUTO_KEY) !== '0';
    } catch {
      return true;
    }
  };
  let auto = $state(rememberedAuto());
  function toggleAuto() {
    auto = !auto;
    try {
      localStorage.setItem(AUTO_KEY, auto ? '1' : '0');
    } catch {
      // Not remembered, still applied.
    }
    if (auto) fit();
  }
  let shape = '';
  $effect(() => {
    const now = shapeOf(tree.nodes);
    if (now !== shape && shape !== '' && auto) untrack(fit);
    shape = now;
  });

  function toggleFold(node: Placed) {
    if (!node.fold) return;
    const prevX = node.x;
    const prevY = node.y;
    const parentId = node.fold.parentId;
    const next = new Set(expanded);
    if (next.has(parentId)) next.delete(parentId);
    else next.add(parentId);
    expanded = next;
    fitted = false;
    queueMicrotask(() => {
      const after = tree.nodes.find((candidate) => candidate.id === node.id);
      if (after) {
        view = {
          ...view,
          x: view.x + (prevX - after.x) * view.k,
          y: view.y + (prevY - after.y) * view.k,
        };
      }
    });
  }

  function zoomAt(factor: number, point: { x: number; y: number }) {
    const k = Math.min(SCALE.max, Math.max(SCALE.min, view.k * factor));
    const ratio = k / view.k;
    view = {
      k,
      x: point.x - (point.x - view.x) * ratio,
      y: point.y - (point.y - view.y) * ratio,
    };
    fitted = false;
  }

  const zoomBy = (factor: number) =>
    zoomAt(factor, { x: box.width / 2, y: box.height / 2 });

  $effect(() => {
    if (!surface) return;
    const element = surface;
    const wheel = (event: WheelEvent) => {
      if (event.defaultPrevented) return;
      event.preventDefault();
      const scale = unscale();
      if (event.ctrlKey || event.metaKey) {
        const rect = element.getBoundingClientRect();
        zoomAt(zoomFactor(event), {
          x: (event.clientX - rect.left) / scale,
          y: (event.clientY - rect.top) / scale,
        });
      } else {
        view = {
          ...view,
          x: view.x - pixels(event, event.deltaX) / scale,
          y: view.y - pixels(event, event.deltaY) / scale,
        };
        fitted = false;
      }
    };
    element.addEventListener('wheel', wheel, { passive: false });
    return () => element.removeEventListener('wheel', wheel);
  });

  function grab(event: PointerEvent) {
    if (event.button !== 0 || (event.target as Element).closest('button'))
      return;
    // Pointer capture alone still lets the browser extend a selection into other windows.
    event.preventDefault();
    drag = { x: event.clientX, y: event.clientY, at: { x: view.x, y: view.y } };
    (event.currentTarget as Element).setPointerCapture(event.pointerId);
  }

  function move(event: PointerEvent) {
    if (!drag) return;
    const scale = unscale();
    view = {
      ...view,
      x: drag.at.x + (event.clientX - drag.x) / scale,
      y: drag.at.y + (event.clientY - drag.y) / scale,
    };
    fitted = false;
  }
</script>

<div
  class="tree nowheel holds-wheel zooms-itself"
  class:moving={drag !== null}
  bind:this={surface}
  bind:clientWidth={box.width}
  bind:clientHeight={box.height}
  role="presentation"
  onpointerdown={grab}
  onpointermove={move}
  onpointerup={() => (drag = null)}
  onpointercancel={() => (drag = null)}
>
  {#if tree.nodes.length}
    <div
      class="stage"
      class:has-hover={hoveredId !== null}
      style:width="{tree.width}px"
      style:height="{tree.height}px"
      style:transform="translate({view.x}px, {view.y}px) scale({view.k})"
    >
      <svg width={tree.width} height={tree.height} aria-hidden="true">
        {#each tree.links as link (link.id)}
          {@const hop = lineage.downEdgeHop.get(link.id)}
          <path
            d={link.d}
            class:hop-up={lineage.upEdges.has(link.id)}
            class:hop-down-1={hop === 1}
            class:hop-down-2={hop === 2}
            class:hop-down-3={hop === 3}
          />
        {/each}
      </svg>
      {#each tree.nodes as node (node.id)}
        {@const { session, x, y, width, height, compact, fold, isLead } = node}
        {@const nodeHop = lineage.downNodeHop.get(node.id)}
        <button
          class="agent"
          class:working={!fold && working.has(session.id)}
          class:closed={!fold && session.closed}
          class:compact
          class:fold-card={!!fold}
          class:open-hub={!!fold?.expanded}
          class:shown={!fold && shown.has(session.id)}
          class:node-hovered={hoveredId === node.id}
          class:node-ancestor={lineage.ancestors.has(node.id)}
          class:node-down-1={nodeHop === 1}
          class:node-down-2={nodeHop === 2}
          class:node-down-3={nodeHop === 3}
          style:left="{x}px"
          style:top="{y}px"
          style:width="{width}px"
          style:height="{height}px"
          title={fold
            ? `${fold.count} closed agents`
            : `${session.name || 'untitled session'} · ${session.model ?? 'no model yet'}`}
          onmouseenter={() => (hoveredId = node.id)}
          onmouseleave={() => {
            if (hoveredId === node.id) hoveredId = null;
          }}
          onclick={() => (fold ? toggleFold(node) : onopen(session))}
        >
          {#if fold}
            <span class="name fold-name">{session.name}</span>
            <span class="fold-sub">{shortModel(fold.model)}</span>
          {:else if compact}
            <span class="name">{session.name || 'untitled session'}</span>
            {#if !node.parentId?.startsWith('fold:')}<span class="meta-tag">
                {stateOf(session)}
              </span>{/if}
          {:else}
            {@const topShowsModel = !isLead && working.has(session.id)}
            <span class="top-row">
              <span class="name">{session.name || 'untitled session'}</span>
              {#if isLead && working.has(session.id)}
                <span class="face-inline"><LiveFace {session} /></span>
              {:else}
                <span class="meta-tag">
                  {topShowsModel ? shortModel(session.model) : stateOf(session)}
                </span>
              {/if}
            </span>
            <span class="activity-snip">
              {snippetOf(session, topShowsModel)}
            </span>
          {/if}
        </button>
      {/each}
    </div>
    <div class="controls">
      {#if hasInactive || hideInactive}
        <Button
          variant="ghost"
          size="sm"
          pressed={hideInactive}
          title={hideInactive
            ? 'show every agent again'
            : 'hide the agents that are not working'}
          onclick={toggleInactive}
        >
          {hideInactive
            ? `show inactive${hidden ? ` (${hidden})` : ''}`
            : 'hide inactive'}
        </Button>
      {/if}
      <Button
        variant="ghost"
        size="sm"
        icon="minus"
        label="Zoom out"
        title="zoom out"
        onclick={() => zoomBy(1 / 1.25)}
      />
      <Button
        variant="ghost"
        size="sm"
        icon="plus"
        label="Zoom in"
        title="zoom in"
        onclick={() => zoomBy(1.25)}
      />
      <Button
        variant="ghost"
        size="sm"
        pressed={auto}
        title={auto
          ? 'stop fitting the tree again as agents come and go'
          : 'fit the tree again whenever agents come or go'}
        onclick={toggleAuto}
      >
        auto-fit
      </Button>
      <Button
        variant="ghost"
        size="sm"
        aria-label="Fit the tree"
        title="fit the tree"
        onclick={fit}
      >
        fit
      </Button>
    </div>
  {:else}
    <p class="quiet" class:error={failed}>
      {#if loaded}
        no agents here <span aria-hidden="true">(・_・ )</span>
      {:else if failed}
        <span aria-hidden="true">(｡•︿•｡)</span> couldn't read the agents
      {:else}
        reading the agents… <span aria-hidden="true">(・ω・)ﾉ</span>
      {/if}
    </p>
  {/if}
</div>

<style>
  .tree {
    position: relative;
    flex: 1;
    min-height: 0;
    overflow: hidden;
    background: var(--well);
    cursor: grab;
    touch-action: none;
    user-select: none;
  }
  .tree.moving {
    cursor: grabbing;
  }
  .stage {
    position: absolute;
    top: 0;
    left: 0;
    transform-origin: 0 0;
  }
  svg {
    position: absolute;
    inset: 0;
    pointer-events: none;
    overflow: visible;
  }
  path {
    fill: none;
    stroke: var(--muted);
    stroke-width: 1.3;
    stroke-linecap: round;
    stroke-linejoin: round;
    opacity: 0.22;
    transition:
      opacity var(--dur-base) ease,
      stroke var(--dur-base) ease,
      stroke-width var(--dur-base) ease;
  }
  .stage.has-hover path {
    opacity: 0.14;
  }
  .stage.has-hover path.hop-up {
    stroke: var(--accent);
    stroke-width: 1.75;
    opacity: 0.9;
  }
  .stage.has-hover path.hop-down-1 {
    stroke: var(--accent);
    stroke-width: 1.55;
    opacity: 0.62;
  }
  .stage.has-hover path.hop-down-2 {
    stroke: var(--accent);
    stroke-width: 1.4;
    opacity: 0.42;
  }
  .stage.has-hover path.hop-down-3 {
    stroke: var(--accent);
    stroke-width: 1.35;
    opacity: 0.3;
  }
  .agent {
    position: absolute;
    display: grid;
    align-content: center;
    gap: 2px;
    padding: 0 12px;
    color: var(--text);
    font: inherit;
    text-align: start;
    background: var(--raised);
    border: 0;
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
    cursor: pointer;
    transition:
      opacity var(--dur-base) ease,
      background-color var(--dur-quick) ease,
      box-shadow var(--dur-quick) ease;
  }
  .agent:hover {
    background-image: linear-gradient(var(--hover), var(--hover));
  }
  .stage.has-hover .agent {
    opacity: 0.45;
  }
  .stage.has-hover .agent.node-ancestor {
    opacity: 1;
  }
  .stage.has-hover .agent.node-down-1 {
    opacity: 0.95;
  }
  .stage.has-hover .agent.node-down-2 {
    opacity: 0.85;
  }
  .stage.has-hover .agent.node-down-3 {
    opacity: 0.76;
  }
  .stage.has-hover .agent.node-hovered {
    opacity: 1;
    background-image: linear-gradient(var(--hover), var(--hover));
    box-shadow:
      inset 0 0 0 1.5px var(--accent),
      var(--float);
  }
  .agent.shown {
    box-shadow:
      0 0 0 2px var(--focus),
      var(--rise);
  }
  /* Opaque dimmed surface for closed pills so lines never bleed through. */
  .agent.closed {
    color: var(--muted);
    background: var(--field);
    box-shadow: none;
  }
  .agent.compact {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-4);
    border-radius: var(--r-md);
    padding: 0 10px;
  }
  .agent.fold-card {
    background: var(--raised);
    box-shadow:
      var(--rise),
      3px 3px 0 color-mix(in oklab, var(--raised) 60%, var(--field)),
      6px 6px 0 var(--field);
    align-content: center;
  }
  .agent.fold-card.open-hub {
    background: var(--accent-soft);
    box-shadow: none;
  }
  .top-row {
    display: flex;
    align-items: baseline;
    justify-content: space-between;
    gap: var(--space-3);
    min-width: 0;
  }
  /* The card lines stay at their base size: cards are measured and laid out in
     px (agentTree.ts), and the tree's own zoom is what makes them bigger. */
  .name {
    overflow: hidden;
    font-size: var(--type-sm);
    font-weight: var(--weight-medium);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .fold-name {
    color: var(--accent);
  }
  .fold-sub {
    overflow: hidden;
    color: var(--muted);
    font-family: var(--mono);
    font-size: var(--type-2xs);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .face-inline {
    flex-shrink: 0;
    color: var(--accent);
    font-size: var(--type-xs);
    white-space: nowrap;
  }
  .meta-tag {
    flex-shrink: 0;
    color: var(--muted);
    font-family: var(--mono);
    font-size: var(--type-2xs);
    white-space: nowrap;
  }
  .activity-snip {
    overflow: hidden;
    color: var(--muted);
    font-size: var(--type-xs);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .node-hovered .activity-snip {
    color: var(--text);
  }
  /* The tree's own view controls: a small raised tray of quiet buttons. */
  .controls {
    position: absolute;
    right: var(--space-5);
    bottom: var(--space-5);
    display: flex;
    gap: var(--space-1);
    padding: var(--space-2);
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
  }
  .quiet {
    margin: var(--space-7);
    color: var(--muted);
  }
  .quiet.error {
    color: var(--danger);
  }
</style>
