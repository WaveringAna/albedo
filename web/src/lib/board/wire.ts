import { sessionKey, sessionTarget } from '../api/transport';
import {
  childrenOf,
  valid,
  VIEW,
  windows as windowsIn,
  type Tile,
} from '../tiles/tree';
import type { Shared } from './storage';
import { cleaned, type Window } from './types';

export const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;

function check(ok: unknown): asserts ok {
  if (!ok) throw new Error('Invalid shared board');
}

type Key = (key: string) => string;

/** Also covers the parent in chip:session:<key>:<chip> and already closed windows. */
function reference(id: string, key: Key) {
  if (/^(settings|usage|stats|note:[\w-]+)$/.test(id)) return id;
  const parts = id.split(':');
  const at = parts[0] === 'chip' ? 2 : 1;
  check(
    /^(session|agents|extensions|review|trace|browser|display|terminal|command|artifact|pty)$/.test(
      parts[at - 1],
    ),
  );
  parts[at] = key(parts[at]);
  return parts.join(':');
}

function mappedWindow(window: Window, key: Key): Window {
  const { type, data, id } = window;
  const zoom = data.zoom;
  const mapped = reference(id, key);
  if (type === 'settings' || type === 'stats' || type === 'usage') {
    check(id === type);
    return { id, type, data: { zoom } };
  }
  if (type === 'note') {
    check(
      id.startsWith('note:') &&
        data.sent === true &&
        typeof data.text === 'string',
    );
    const { target, text, alone } = data;
    return {
      id,
      type,
      data: {
        zoom,
        text,
        sent: true,
        alone,
        target: target && { ...target, window: reference(target.window, key) },
      },
    };
  }
  const parent = data.parent && reference(data.parent, key);
  if (type === 'pty') {
    const terminalId = key(data.terminalId);
    const terminal = sessionTarget(terminalId);
    check(uuid.test(terminal.id) && mapped === `pty:${terminalId}`);
    const sessionId =
      data.sessionId === undefined ? undefined : key(data.sessionId);
    if (sessionId) check(sessionTarget(sessionId).machine === terminal.machine);
    return {
      id: mapped,
      type,
      data: {
        terminalId,
        shared: true,
        sessionId,
        title: data.title,
        parent,
        zoom,
      },
    };
  }
  const sessionId = key(data.sessionId);
  const common = { sessionId, parent, zoom };
  if (type === 'artifact') {
    const artifact = key(data.artifact);
    check(sessionTarget(artifact).machine === sessionTarget(sessionId).machine);
    check(mapped === `artifact:${artifact}`);
    return {
      id: mapped,
      type,
      data: { ...common, artifact, latest: data.latest, version: data.version },
    };
  }
  if (type === 'chip') {
    check(parent && mapped === `chip:${parent}:${data.chip}`);
    return { id: mapped, type, data: { ...common, parent, chip: data.chip } };
  }
  const [kind, target] = mapped.split(':');
  check(type === kind && target === sessionId);
  switch (type) {
    case 'session':
    case 'agents':
    case 'extensions':
      return { id: mapped, type, data: common };
    case 'terminal':
      return { id: mapped, type, data: { ...common, job: data.job } };
    case 'command':
      return {
        id: mapped,
        type,
        data: { ...common, commandId: data.commandId },
      };
    case 'trace':
      return {
        id: mapped,
        type,
        data: { ...common, from: data.from, earlier: data.earlier },
      };
    case 'browser':
      return {
        id: mapped,
        type,
        data: {
          ...common,
          targetId: data.targetId,
          browserId: data.browserId,
          locked: data.locked,
        },
      };
    case 'review':
      return {
        id: mapped,
        type,
        data: {
          ...common,
          turnId: data.turnId,
          from: data.from,
          scope: data.scope,
          jump: data.jump,
        },
      };
    case 'display':
      return {
        id: mapped,
        type,
        data: {
          ...common,
          entryId: data.entryId,
          index: data.index,
          title: data.title,
        },
      };
  }
}

/** Popout pages are local. Wait for their panes to return before publishing or merging. */
function translate(
  layout: Shared,
  key: Key,
  sending: boolean,
  local?: Tile,
): Shared {
  check(!Object.keys(layout.away ?? {}).length);
  const tabs = new Map<string, string>();
  function remember(tile: Tile) {
    if (tile.kind === 'tabs') tabs.set(tile.id, tile.active);
    childrenOf(tile).forEach(remember);
  }
  if (local) remember(local);
  const drafts = new Set<string>();
  const windows: Shared['windows'] = {};
  for (const [id, window] of Object.entries(layout.windows)) {
    check(window.id === id);
    if (sending && window.type === 'note' && !window.data.sent) {
      drafts.add(id);
      continue;
    }
    const mapped = cleaned(mappedWindow(window, key));
    check(!windows[mapped.id]);
    windows[mapped.id] = mapped;
  }
  const ref = (id: string) => reference(id, key);
  function tree(tile: Tile, depth = 0): Tile {
    check(
      depth < 100 &&
        typeof tile.id === 'string' &&
        !(tile.id in Object.prototype),
    );
    if (tile.kind === 'leaf') return { ...tile, window: ref(tile.window) };
    if (tile.kind === 'canvas') {
      const children = tile.children
        .filter(({ tile }) => tile.kind !== 'leaf' || !drafts.has(tile.window))
        .map((placed) => ({ ...placed, tile: tree(placed.tile, depth + 1) }));
      return { ...tile, children, viewport: VIEW };
    }
    const children = tile.children.map((child) => tree(child, depth + 1));
    if (tile.kind === 'tabs') {
      const chosen = children.find((child) => child.id === tabs.get(tile.id));
      return { ...tile, children, active: chosen?.id ?? children[0]?.id ?? '' };
    }
    check(tile.kind === 'split' && tile.sizes.length === children.length);
    check(tile.sizes.every(Number.isFinite));
    return { ...tile, children };
  }
  const root = tree(layout.root);
  const floats = layout.floats
    .filter(({ tile }) => !drafts.has(tile.window))
    .map((float) => {
      check(float.tile.kind === 'leaf');
      return {
        ...float,
        tile: { ...float.tile, window: ref(float.tile.window) },
      };
    });
  const placed = [...windowsIn(root), ...floats.map(({ tile }) => tile.window)];
  check(valid(root) && placed.length === Object.keys(windows).length);
  check(
    new Set(placed).size === placed.length && placed.every((id) => windows[id]),
  );
  const left = layout.left && {
    canvas: tree(layout.left.canvas),
    tiled: tree(layout.left.tiled),
  };
  check(!left || left.canvas.kind === 'canvas');
  const changed: Record<string, number> = {};
  for (const [id, time] of Object.entries(layout.changed ?? {})) {
    check(Number.isFinite(time));
    if (!drafts.has(id)) changed[ref(id)] = time;
  }
  return {
    windows,
    root,
    floats,
    left: left as Shared['left'],
    away: {},
    changed,
  };
}

export function publish(layout: Shared, self: string) {
  return translate(
    layout,
    (key) => {
      const { machine, id } = sessionTarget(key);
      return sessionKey(machine || self, id);
    },
    true,
  );
}

export function restore(layout: Shared, self: string, local?: Tile) {
  return translate(
    layout,
    (key) => {
      const { machine, id } = sessionTarget(key);
      check(machine);
      return machine === self ? id : key;
    },
    false,
    local,
  );
}
