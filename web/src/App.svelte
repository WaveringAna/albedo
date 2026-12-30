<script lang="ts">
  import { paired } from './lib/pairing/mode';
  import { onMount, tick, untrack } from 'svelte';
  import { boards } from './lib/board/boards.svelte';
  import { sendAllNotes } from './lib/sessions/notes';
  import BoardView from './lib/tiles/BoardView.svelte';
  import { focusToward, nearest, type Direction } from './lib/board/focus';
  import Marks from './lib/tiles/Marks.svelte';
  import { marks, moveToward, sideOf, type Mark } from './lib/board/moves';
  import { canvasOf, frameOf, paneTrail, type Tile } from './lib/tiles/tree';
  import { fieldChord } from './lib/tiles/chords';
  import {
    consume,
    consumeOrExpel,
    cycleWidth,
    expel,
  } from './lib/tiles/columns';
  import { ago, place, rank, sessionPlace } from './lib/ui/format';
  import {
    altSwitchesTabs,
    boardJumpKey,
    mac,
    command,
    commandsOnAlt,
    option,
    redo,
    shortcut,
    typing,
  } from './lib/ui/keys';
  import DeleteArtifact from './lib/DeleteArtifact.svelte';
  import Palette, { itemLabel, type Item } from './lib/Palette.svelte';
  import { prefs } from './lib/ui/prefs.svelte';
  import { busy } from './lib/transcript/live.svelte';
  import About from './lib/About.svelte';
  import './lib/ui/keyboard';
  import { layout } from './lib/ui/layout.svelte';
  import Phone from './lib/Phone.svelte';
  import Rail from './lib/Rail.svelte';
  import {
    appliedFilter,
    overriding,
    parseQuery,
    type SessionFilter,
  } from './lib/api/session-filter';
  import { excerpt, withTranscriptMatches } from './lib/sessions/search-match';
  import { SessionSearch } from './lib/sessions/session-search.svelte';
  import { sessions } from './lib/sessions/sessions.svelte';
  import { sessionTarget } from './lib/api/transport';
  import { serviceEnabled, watchServices } from './lib/runtime/services.svelte';
  import { mcp } from './lib/settings/mcp.svelte';
  import { settingsNav } from './lib/settings/settingsNav.svelte';
  import { slotOf, type Board } from './lib/board/board.svelte';
  import Tabs from './lib/Tabs.svelte';
  import Button from './lib/ui/parts/Button.svelte';
  import Icon from './lib/ui/foundation/Icon.svelte';
  import { lazy } from './lib/ui/lazy';
  // Opened only on request, so loaded then: zen mode, the usage pane, the
  // phone's settings and usage sheets, the new session dialog.
  const focusChat = lazy(() => import('./lib/FocusChat.svelte'));
  const settingsDialog = lazy(() => import('./lib/SettingsDialog.svelte'));
  const usageMenu = lazy(() => import('./lib/UsageMenu.svelte'));
  const viewSheet = lazy(() => import('./lib/ViewSheet.svelte'));
  const usageView = lazy(() => import('./lib/views/UsageView.svelte'));
  const statsView = lazy(() => import('./lib/views/StatsView.svelte'));
  const wrappedOverlay = lazy(() => import('./lib/WrappedOverlay.svelte'));
  const newSession = lazy(() => import('./lib/NewSession.svelte'));
  const exportDialog = lazy(
    () => import('./lib/sessions/export/ExportDialog.svelte'),
  );
  import { deleteArtifact, listArtifacts, type Artifact } from './lib/api';
  import { artifacts } from './lib/runtime/artifacts.svelte';
  import { sessionExports } from './lib/sessions/export/exports.svelte';
  import * as popouts from './lib/board/popouts.svelte';
  import {
    closeWrapped,
    offerWrapped,
    openWrapped,
    recap,
  } from './lib/usage/wrapped.svelte';
  import Toast from './lib/ui/parts/Toast.svelte';

  const RAIL_KEY = 'albedo.rail';
  // On a touch screen with little room (a tablet held upright) the sessions
  // slide over the canvas instead of sitting beside it, so they start hidden
  // there. On an opened foldable they are one of its two panes, so they start
  // shown. Neither choice is remembered for the desk.
  let desktopRailOpen = $state(localStorage.getItem(RAIL_KEY) !== 'closed');
  let compactRailOpen = $state(false);
  let splitRailOpen = $state(true);
  const railOpen = $derived(
    layout.split
      ? splitRailOpen
      : layout.compact
        ? compactRailOpen
        : desktopRailOpen,
  );

  function setRailOpen(open: boolean) {
    if (layout.split) splitRailOpen = open;
    else if (layout.compact) compactRailOpen = open;
    else {
      desktopRailOpen = open;
      localStorage.setItem(RAIL_KEY, open ? 'open' : 'closed');
    }
  }

  const railBeside = $derived(railOpen && !layout.compact);
  let paletteOpen = $state(false);
  let paletteQuery = $state('');
  let paletteFilter = $state<SessionFilter>({});
  const paletteSessions = new SessionSearch(
    () => {
      if (!paletteOpen) return {};
      const query = paletteQuery.trimStart();
      return query[0] === '>'
        ? {}
        : overriding(paletteFilter, parseQuery(query.replace(/^@/, '')).filter);
    },
    () => {
      if (!paletteOpen) return '';
      const query = paletteQuery.trimStart();
      return query[0] === '>' ? '' : parseQuery(query.replace(/^@/, '')).text;
    },
  );
  /** What the palette opens with typed: `>` from ⌘⇧P, for commands only. */
  let paletteStart = $state('');
  let settingsOpen = $state(false);
  function openSettings(section?: string) {
    if (section)
      settingsNav.request = {
        section,
        board: layout.phone ? null : (boards.board?.id ?? null),
      };
    if (layout.phone) settingsOpen = true;
    else boards.openSettings();
  }
  /** The top bar's usage menu, open while its pane is; the phone has no top bar, so it has the sheet. */
  let usageOpen = $state(false);
  let usageSheetOpen = $state(false);
  /**
   * Usage details: the whole picture in a window of its own, which tiles, docks
   * and pops out like any other, or the sheet filling the bottom of a phone.
   */
  function openUsage() {
    usageOpen = false;
    if (layout.phone) usageSheetOpen = true;
    else boards.board?.openUsage();
  }
  /** What the daemon remembers doing: a window of its own, or the phone's sheet. */
  let statsSheetOpen = $state(false);
  function openStats() {
    closeWrapped();
    if (layout.phone) statsSheetOpen = true;
    else boards.board?.openStats();
  }
  recap.openStats = openStats;
  // Once a page load, as soon as the daemon answers: this year's wrapped, if it is its season.
  let offered = false;
  $effect(() => {
    if (sessions.link !== 'online' || offered) return;
    offered = true;
    void offerWrapped();
  });
  /** The pane under the (?): the about card, or the keys. */
  let help = $state<'about' | 'keys' | null>(null);
  let newOpen = $state(false);
  let machine = $state('');
  let search = $state<HTMLInputElement>();
  /** The gallery of every artifact, in the palette: to open one, or to delete one. */
  let gallery = $state<'open' | 'delete' | null>(null);
  let shelf = $state<Artifact[]>([]);
  let deletingArtifact = $state<Artifact | null>(null);
  /** The letters of ⌥/ while picking a window by them; `arming` waits for the arrow after ⌥P. */
  let picks = $state.raw<Mark[] | null>(null);
  let arming = $state(false);
  let note = $state<string | null>(null);
  let noteTimer: ReturnType<typeof setTimeout> | undefined;
  const hint = $derived(
    picks
      ? boards.board?.presel
        ? 'a letter: move that window into the preselection · esc'
        : 'a letter: swap it with this one · ⇧ letter: join it as a tab · esc'
      : arming
        ? 'an arrow: preselect that side of this pane · esc'
        : note,
  );

  $effect(() => {
    if (sessions.link === 'online') return watchServices();
  });

  const artifactHomes = $derived.by(() => {
    const homes = serviceEnabled('artifacts') ? [''] : [];
    for (const [id, peer] of sessions.mesh.peers) {
      if (peer.services.has('artifacts')) homes.push(id);
    }
    return homes;
  });
  const artifactsEnabled = $derived(artifactHomes.length > 0);
  // The palette finds artifacts too, so the list is read whenever it opens.
  $effect(() => {
    shelf = [];
    if (!artifactsEnabled || (!paletteOpen && !gallery)) return;
    const request = new AbortController();
    for (const machine of artifactHomes) {
      listArtifacts({ signal: request.signal, machine }).then(
        (found) => {
          if (!request.signal.aborted) shelf = [...shelf, ...found];
        },
        () => {},
      );
    }
    return () => request.abort();
  });

  // The MCP store stays fresh even with Settings closed, so the gear button
  // can show the servers that need a sign-in; a reload mid-sign-in resumes.
  $effect(() => {
    const stop = mcp.watch();
    mcp.resume();
    return stop;
  });

  // With the sessions hidden, the pointer at the canvas's edge on their side
  // brings them out floating over it, at once. How near counts as the edge
  // grows with how fast the pointer is heading there, so a flick toward the
  // edge opens it early and a slow drift along the canvas only right at it.
  // It is watched from the canvas rather than a strip along the edge, so the
  // edge still pans and clicks like the rest of the canvas. Out, the card
  // stays while the pointer is on it or near it (the top bar above it
  // included, for an overshoot toward the first rows), while its filter has
  // focus, and goes soon after the pointer is clearly elsewhere or leaves
  // the page.
  const PEEK_EDGE = 20;
  const PEEK_FLICK_EDGE = 50;
  /** px of edge gained per px/ms of speed toward it */
  const PEEK_PER_SPEED = 15;
  const PEEK_NEAR = 48;
  const PEEK_LINGER_MS = 100;
  let peek = $state(false);
  let peekEl = $state<HTMLElement>();
  /** The pointer's last distance from that edge, and its speed toward it, smoothed. */
  const heading = { x: 0, t: 0, speed: 0 };
  let peekTimer: ReturnType<typeof setTimeout> | undefined;
  let pointerNear = false;
  $effect(() => {
    if (railOpen) peek = false;
  });

  function edge(event: PointerEvent) {
    if (railOpen || peek) return;
    const canvas = (event.currentTarget as HTMLElement).getBoundingClientRect();
    const x = prefs.sidebarRight
      ? canvas.right - event.clientX
      : event.clientX - canvas.left;
    const dt = event.timeStamp - heading.t;
    const toward = dt > 0 && dt < 100 ? Math.max(0, (heading.x - x) / dt) : 0;
    heading.speed = heading.speed * 0.5 + toward * 0.5;
    heading.x = x;
    heading.t = event.timeStamp;
    const reach = Math.min(
      PEEK_FLICK_EDGE,
      PEEK_EDGE + heading.speed * PEEK_PER_SPEED,
    );
    if (x <= reach && !event.buttons) peek = true;
  }

  function near(event: PointerEvent) {
    if (!peek || !peekEl) {
      pointerNear = false;
      return;
    }
    const card = peekEl.getBoundingClientRect();
    const beside = prefs.sidebarRight
      ? event.clientX >= card.left - PEEK_NEAR
      : event.clientX <= card.right + PEEK_NEAR;
    pointerNear = beside && event.clientY <= card.bottom + PEEK_NEAR;
    if (pointerNear) clearTimeout(peekTimer);
    else unpeek();
  }

  function unpeek() {
    clearTimeout(peekTimer);
    peekTimer = setTimeout(() => {
      // Typing in its filter keeps it out.
      if (!peekEl?.contains(document.activeElement)) peek = false;
    }, PEEK_LINGER_MS);
  }

  sessions.start(
    () =>
      layout.phone ||
      railOpen ||
      peek ||
      paletteOpen ||
      newOpen ||
      settingsOpen ||
      !!boards.board?.windows.settings,
  );
  onMount(() => boards.syncMesh());
  if (!paired) popouts.start();

  function focusFilter() {
    if (!railOpen) peek = true;
    tick().then(() => search?.focus());
  }

  function openTerminal(cwd?: string, sessionId?: string) {
    const id = boards.board?.selected;
    const selected = id ? boards.board?.windows[id] : undefined;
    const targetSessionId =
      sessionId ??
      (selected?.type === 'session' ? selected.data.sessionId : undefined);
    if (targetSessionId && sessions.mesh.blocked(targetSessionId))
      return say('the session owner is unavailable');
    const targetCwd =
      cwd ??
      (targetSessionId
        ? sessions.byId.get(targetSessionId)?.workspace
        : undefined);
    boards.board?.openPty({
      cwd: targetCwd,
      sessionId: targetSessionId,
      parent: selected?.id,
    });
  }

  const ARROWS: Record<Direction, string> = {
    left: '←',
    right: '→',
    up: '↑',
    down: '↓',
  };
  const TOWARD: Record<string, Direction | undefined> = {
    ArrowLeft: 'left',
    ArrowRight: 'right',
    ArrowUp: 'up',
    ArrowDown: 'down',
  };
  /** H, J, K and L with ⌥, by where the key is rather than what it types (⌥H types ˙ on a Mac). */
  const VIM: Record<string, Direction | undefined> = {
    KeyH: 'left',
    KeyJ: 'down',
    KeyK: 'up',
    KeyL: 'right',
  };
  /** The column keys that change the layout, which a held key does not repeat. */
  const COLUMN_KEYS = new Set([
    'KeyF',
    'KeyR',
    'Comma',
    'Period',
    'BracketLeft',
    'BracketRight',
  ]);
  const towardOf = (event: KeyboardEvent) =>
    TOWARD[event.key] ?? (event.altKey ? VIM[event.code] : undefined);

  /**
   * Whether a key typed in a field is a board chord, which works there too
   * (tiles/chords.ts): only in a window's text field, never a terminal's or
   * the agent's browser, which keep every key.
   */
  function boardTakes(event: KeyboardEvent): boolean {
    const target = event.target as HTMLElement | null;
    if (!target?.closest('.window-slot')) return false;
    if (target.closest('.pty-view, .browser-view')) return false;
    const text =
      target.isContentEditable ||
      target instanceof HTMLTextAreaElement ||
      (target instanceof HTMLInputElement &&
        /^(text|search|url|email|tel|password)$/.test(target.type));
    return text && fieldChord(event, mac);
  }

  /** `canvas`: only offered on a board with a canvas, which it works on. */
  const commands: (Omit<Item, 'kind' | 'key'> & {
    canvas?: boolean;
    available?: () => boolean;
  })[] = [
    {
      category: 'session',
      label: 'new',
      hint: 'S',
      run: () => (newOpen = true),
    },
    {
      category: 'terminal',
      label: 'new',
      hint: 'T',
      run: () => openTerminal(),
    },
    { category: 'board', label: 'new', hint: 'B', run: () => boards.create() },
    {
      category: 'board',
      label: 'rename',
      hint: 'F2',
      run: () => (boards.renaming = boards.active),
    },
    { category: 'board', label: 'next', hint: '⇧]', run: () => boards.step(1) },
    {
      category: 'board',
      label: 'previous',
      hint: '⇧[',
      run: () => boards.step(-1),
    },
    {
      category: 'board',
      label: 'close tab',
      hint: '⇧W',
      run: () => boards.active && boards.close(boards.active),
    },
    {
      category: 'board',
      label: 'delete',
      run: () => boards.active && boards.delete(boards.active),
    },
    {
      category: 'note',
      label: 'new',
      hint: 'N',
      run: () => boards.board?.noteAt(),
    },
    {
      category: 'note',
      label: 'send all',
      detail: 'each chat gets its own as one message',
      run: () => boards.board && sendAllNotes(boards.board),
    },
    {
      category: 'help',
      label: 'keyboard shortcuts',
      hint: '?',
      run: () => (help = 'keys'),
    },
    { category: 'help', label: 'about albedo', run: () => (help = 'about') },
    {
      category: 'canvas',
      label: 'fit all windows',
      hint: '⇧1',
      canvas: true,
      run: () => boards.board?.fit(),
    },
    {
      category: 'canvas',
      label: 'zoom to 100%',
      hint: '⇧0',
      canvas: true,
      run: () => boards.board?.zoomTo(1),
    },
    {
      category: 'window',
      label: 'zoom in',
      hint: option('+'),
      run: () => zoomSelectedWindow(1),
    },
    {
      category: 'window',
      label: 'zoom out',
      hint: option('−'),
      run: () => zoomSelectedWindow(-1),
    },
    {
      category: 'window',
      label: 'zoom to 100%',
      hint: option('0'),
      run: () => zoomSelectedWindow(0),
    },
    ...(Object.entries(ARROWS) as [Direction, string][]).flatMap(
      ([toward, arrow]) => [
        {
          category: 'pane',
          label: `move ${toward}`,
          hint: option(`⇧${arrow}`),
          detail: 'past its neighbour, into tabs or a split, out at an edge',
          run: () => moveSelected(toward),
        },
        {
          category: 'window',
          label: `swap ${toward}`,
          hint: option(`⌃${arrow}`),
          detail: 'with the window that way',
          run: () => swapWindow(toward),
        },
      ],
    ),
    {
      category: 'window',
      label: 'pick by letter',
      hint: option('/'),
      detail: 'a letter swaps it with this one, ⇧ letter joins it as a tab',
      run: () => startPick(),
    },
    {
      category: 'layout',
      label: 'preselect where the next window goes',
      hint: option('P'),
      detail: 'then an arrow: that side of this pane',
      run: () => arm(),
    },
    {
      category: 'layout',
      label: 'clear the preselection',
      hint: 'Esc',
      run: () => boards.board && (boards.board.presel = null),
    },
    {
      category: 'pane',
      label: 'focus',
      hint: option('⇧F'),
      detail: 'it fills the board for now; the rest waits behind it',
      run: () => toggleExpanded(),
    },
    {
      category: 'column',
      label: 'maximize',
      hint: option('F'),
      detail: 'the column fills the view, or goes back to its width',
      run: () => maximizeColumn(),
    },
    {
      category: 'column',
      label: 'next width',
      hint: option('R'),
      detail: 'a third, half, two thirds of the view',
      run: () => cycleColumn(1),
    },
    {
      category: 'column',
      label: 'previous width',
      hint: option('⇧R'),
      run: () => cycleColumn(-1),
    },
    {
      category: 'column',
      label: 'consume the window to the right',
      hint: option(','),
      detail: 'its top window joins the bottom of this column',
      run: () => consumeWindow(),
    },
    {
      category: 'column',
      label: 'expel the bottom window',
      hint: option('.'),
      detail: 'into a column of its own to the right',
      run: () => expelWindow(),
    },
    {
      category: 'column',
      label: 'center',
      hint: option('C'),
      detail: 'scroll it to the middle of the view',
      run: () => centerColumnKey(),
    },
    {
      category: 'column',
      label: 'center the visible columns',
      hint: option('⌃C'),
      run: () => centerVisibleKey(),
    },
    ...(['left', 'right'] as const).map((side) => ({
      category: 'column',
      label: `consume or expel ${side}`,
      hint: option(side === 'left' ? '[' : ']'),
      detail: `out to its own column ${side}, or alone, into the column ${side}`,
      run: () => consumeOrExpelWindow(side),
    })),
    {
      category: 'pane',
      label: 'unfocus',
      hint: 'Esc',
      detail: 'back to the whole board',
      run: () => boards.board?.collapse(),
    },
    {
      category: 'layout',
      label: 'make section',
      hint: option('G'),
      detail: `of what is ${command}-clicked: title bars, section headers, a canvas`,
      run: () => makeSection(),
    },
    {
      category: 'layout',
      label: 'undo',
      hint: shortcut('Z'),
      run: () => boards.board?.undo(),
    },
    {
      category: 'layout',
      label: 'redo',
      hint: redo,
      run: () => boards.board?.redo(),
    },
    { category: 'window', label: 'next', run: () => boards.board?.step(1) },
    {
      category: 'window',
      label: 'previous',
      run: () => boards.board?.step(-1),
    },
    {
      category: 'layout',
      label: 'canvas',
      detail: 'windows anywhere on a plane',
      run: () => boards.board?.setRoot('canvas'),
    },
    {
      category: 'layout',
      label: 'tiles',
      detail: 'windows side by side, filling the board',
      run: () => boards.board?.setRoot('split'),
    },
    {
      category: 'layout',
      label: 'tabs',
      detail: 'one window at a time',
      run: () => boards.board?.setRoot('tabs'),
    },
    {
      category: 'canvas',
      label: 'new beside this window',
      run: () => canvasBeside(),
    },
    {
      category: 'canvas',
      label: 'new on this canvas',
      detail: 'panned and zoomed on its own; windows drag in and out',
      canvas: true,
      run: () => boards.board?.addCanvasOn(),
    },
    {
      category: 'pane',
      label: 'close',
      hint: 'W',
      detail: 'the selected window, section or canvas, with everything in it',
      run: () => closeSelected(),
    },
    {
      category: 'pane',
      label: 'move to a new board',
      detail: 'what is picked, else the selected pane, with everything in it',
      run: () => toNewBoard(),
    },
    ...(paired
      ? []
      : [
          {
            category: 'pane',
            label: 'pop out',
            detail:
              'the selected window, section or canvas, into a browser window of its own; closing that puts it back',
            run: () => popOutSelected(),
          },
        ]),
    {
      category: 'canvas',
      label: 'toggle overview map',
      hint: 'M',
      canvas: true,
      run: () => boards.board?.toggleMap(),
    },
    {
      category: 'session',
      label: 'toggle sidebar',
      hint: '[',
      run: () => setRailOpen(!railOpen),
    },
    {
      category: 'session',
      label: 'filter',
      hint: '/',
      run: () => focusFilter(),
    },
    { category: 'session', label: 'extensions', run: openExtensions },
    {
      category: 'session',
      label: 'refresh',
      hint: 'R',
      run: () => sessions.refresh(),
    },
    {
      category: 'settings',
      label: 'open',
      hint: shortcut(','),
      run: () => openSettings(),
    },
    {
      category: 'settings',
      label: 'MCP servers',
      available: () => serviceEnabled('mcp') === true,
      detail: mcp.attention.length
        ? `${mcp.attention.length} need sign-in`
        : 'add, edit and sign in',
      run: () => openSettings('mcp'),
    },
    {
      category: 'usage',
      label: 'open',
      detail: 'what the provider calls used, and what is left of each limit',
      run: openUsage,
    },
    {
      category: 'stats',
      label: 'open',
      detail: 'what albedo and you did together, this year or all time',
      run: openStats,
    },
    {
      category: 'stats',
      label: 'replay wrapped',
      detail: `${new Date().getFullYear()}, as a story`,
      run: () => openWrapped(),
    },
    {
      category: 'theme',
      label: 'follow the system',
      run: () => (prefs.theme = 'system'),
    },
    { category: 'theme', label: 'light', run: () => (prefs.theme = 'light') },
    { category: 'theme', label: 'dark', run: () => (prefs.theme = 'dark') },
    {
      category: 'artifact',
      available: () => !!artifactsEnabled,
      label: 'open…',
      hint: 'A',
      run: () => (gallery = 'open'),
    },
    {
      category: 'artifact',
      available: () => !!artifactsEnabled,
      label: 'delete…',
      run: () => (gallery = 'delete'),
    },
  ];

  /** Opens an artifact beside the chat it came from, when that chat is on the board. */
  function openArtifact(artifact: Artifact) {
    const chat = `session:${artifact.session_id}`;
    const parent = boards.board?.windows[chat] ? chat : undefined;
    boards.board?.openArtifact(
      artifact.id,
      artifact.session_id,
      artifact.version,
      parent,
    );
  }

  async function removeArtifact(artifact: Artifact) {
    await deleteArtifact(artifact.id);
    artifacts.forget(artifact.id);
    boards.board?.remove(`artifact:${artifact.id}`, { undoable: false });
    shelf = shelf.filter((item) => item.id !== artifact.id);
  }

  function artifactItems(query: string, deleting = false): Item[] {
    return rank(
      shelf,
      query,
      (artifact) => [
        artifact.title,
        artifact.session_name ?? '',
        `artifact: ${artifact.title}`,
      ],
      true,
    ).map<Item>((artifact) => ({
      key: `artifact:${artifact.id}`,
      kind: 'artifact',
      category: 'artifact',
      available: () => !!artifactsEnabled,
      label: deleting ? `delete "${artifact.title}"` : artifact.title,
      detail: [
        sessions.mesh.label(sessionTarget(artifact.session_id).machine),
        artifact.versions > 1 ? `v${artifact.version}` : '',
        artifact.session_deleted
          ? 'from a deleted session'
          : artifact.session_name || place(artifact.workspace),
        ago(new Date(artifact.updated_at).toISOString()),
      ]
        .filter(Boolean)
        .join(' · '),
      run: () =>
        deleting ? (deletingArtifact = artifact) : openArtifact(artifact),
    }));
  }

  /** The sessions a query names, then those only their transcript matched. */
  function sessionItems(query: string): { named: Item[]; said: Item[] } {
    const { text, filter } = parseQuery(query);
    const effective = appliedFilter(
      sessions.defaults,
      overriding(paletteFilter, filter),
      text,
    );
    const shown = paletteSessions.items.filter(
      (session) => effective.archived || !session.preferences.archived,
    );
    const ranked = rank(
      shown,
      text,
      (session) => [
        session.name,
        place(session.workspace),
        session.id,
        `session: ${session.name}`,
      ],
      true,
    );
    const items = withTranscriptMatches(
      ranked,
      shown,
      text,
      paletteSessions.current,
    )
      .slice(0, 60)
      .map<Item>((session) => ({
        key: session.id,
        kind: 'session',
        category: 'session',
        label: sessions.mesh.title(session.id, session.name),
        detail: session.search_match
          ? excerpt(session.search_match, paletteSessions.text)
              .map((segment) => segment.text)
              .join('')
          : `${sessionPlace(session)} · ${busy(session) ? 'working' : ago(session.activity_at)}`,
        run: () => {
          boards.openSession(session);
          if (layout.focus && !layout.phone) layout.focusSession(session.id);
        },
      }));
    return {
      named: items.slice(0, ranked.length),
      said: items.slice(ranked.length),
    };
  }

  function commandItems(query: string): Item[] {
    const jump = boards.tabs.map((entry, index) => ({
      key: `board:${entry.id}`,
      category: 'board',
      label: `show ${entry.name}`,
      hint: index < 9 ? boardJumpKey(String(index + 1)) : undefined,
      run: () => boards.show(entry.id),
    }));
    const reopen = boards.closed.map((entry) => ({
      key: `board:${entry.id}`,
      category: 'board',
      label: `open ${entry.name}`,
      run: () => boards.show(entry.id),
    }));
    const offered = commands.filter(
      (command) =>
        (!command.canvas || boards.board?.canvas) &&
        (command.available?.() ?? true),
    );
    return rank(
      [...offered, ...jump, ...reopen],
      query,
      itemLabel,
      true,
    ).map<Item>((command) => ({
      key: `command:${itemLabel(command)}`,
      kind: 'command',
      ...command,
    }));
  }

  function openExtensions() {
    const board = boards.board;
    const parent = board?.selected;
    const session = parent && board?.sessionOf(parent);
    if (session && sessions.mesh.blocked(session))
      return say('the session owner is unavailable');
    if (session) board?.openExtensions(session, parent);
    else say('select a session first');
  }

  /** The palette's search: everything, or after `>` only commands, after `@` only sessions, as in VS Code's quick open. */
  function searchPalette(query: string): Item[] {
    const trimmed = query.trimStart();
    const [mark, rest] = [trimmed[0], trimmed.slice(1).trimStart()];
    if (mark === '>') return commandItems(rest);
    const { named, said } = sessionItems(mark === '@' ? rest : query);
    if (mark === '@') return [...named, ...said];
    const actions = commandItems(query);
    // Transcript matches come last, so Enter still runs a typed command.
    return query
      ? [...named, ...artifactItems(query).slice(0, 20), ...actions, ...said]
      : [...named, ...actions];
  }

  /** The pane a key acts on: the selected one, else the pane under the pointer, else the board's only window. */
  function targetPane(): string | null {
    const board = boards.board;
    if (!board) return null;
    if (board.selected) return board.selected;
    const hovered =
      document.querySelector<HTMLElement>('.window-slot:hover')?.dataset.id ??
      document.querySelector<HTMLElement>('.section-head[data-pane]:hover')
        ?.dataset.pane ??
      document.querySelector<HTMLElement>('.canvas-tile.nested:hover')?.dataset
        .tile;
    if (hovered) return hovered;
    return board.list.length === 1 ? board.list[0].id : null;
  }

  function targetWindowId(): string | null {
    const id = targetPane();
    return id && boards.board?.windows[id] ? id : null;
  }

  function zoomSelectedWindow(by: 1 | -1 | 0) {
    const id = targetWindowId();
    if (!id) return say('select a window first');
    if (by === 0) boards.board?.zoomWindow(id, 1);
    else boards.board?.stepWindowZoom(id, by);
  }

  /** Moves the focus to the window that way on screen, bringing it into view on its canvas. */
  function focusWindow(direction: 'left' | 'right' | 'up' | 'down') {
    const board = boards.board;
    const id = board && focusToward(board, direction);
    if (!id) return;
    board.reveal(id);
    carryTyping(id);
  }

  /** Typing goes with the selection: from a field in another window into `id`'s, or nowhere when it has none. */
  function carryTyping(id: string) {
    const focused = document.activeElement;
    if (
      !(focused instanceof HTMLElement) ||
      !focused.closest('.window-slot') ||
      slotOf(id)?.contains(focused)
    )
      return;
    const field =
      focused.isContentEditable ||
      /^(INPUT|TEXTAREA|SELECT)$/.test(focused.tagName);
    if (!(field && focusSelectedWindow())) focused.blur();
  }

  function say(text: string) {
    clearTimeout(noteTimer);
    note = text;
    noteTimer = setTimeout(() => (note = null), 1800);
  }

  /** Makes one layout change; the board refuses one that would leave a window too small to use. */
  function arrange(change: (board: Board) => unknown, nothing: string) {
    const board = boards.board;
    if (!board) return;
    const before = board.root;
    if (change(board)) return say('no room: a window would get too small');
    if (board.root === before) say(nothing);
  }

  function moveSelected(toward: Direction) {
    const board = boards.board;
    const id = targetPane();
    if (!board || !id) return;
    const window = !!board.windows[id];
    if (window && board.placeOf(id) === 'canvas')
      return say(
        `alone on a canvas: drag it, or ${option('⌃')} an arrow to swap`,
      );
    if (!window && paneTrail(board.root, id)?.at(-2)?.kind === 'canvas')
      return say('on a canvas: drag it by its header');
    arrange((board) => {
      const move = moveToward(board.root, id, sideOf[toward]);
      return (
        move &&
        board.move(id, move.target, move.where, {
          index: move.index,
          extend: move.extend,
        })
      );
    }, 'already at the edge');
  }

  /** Trades places with the window that way on screen; notes are not in the layout to trade. */
  function swapWindow(toward: Direction) {
    const board = boards.board;
    const window = board?.selected;
    if (!board || !window) return;
    if (!board.windows[window]) return say('only windows swap');
    const other = nearest(board, toward, {
      skip: (id) => board.windows[id]?.type === 'note',
      beyond: true,
    });
    if (!other) return say('no window that way');
    arrange((board) => board.swap(window, other), 'no window that way');
  }

  function startPick() {
    const board = boards.board;
    arming = false;
    picks = board && !picks ? marks(board) : null;
  }

  function arm() {
    picks = null;
    const id = targetPane();
    if (id && boards.board) {
      boards.board.select(id);
      arming = true;
    } else arming = false;
  }

  /** What a picked letter does: moves the picked window into the preselection, or swaps it with the selected one, or (with ⇧) joins the selected one to it as a tab. */
  function pick(letter: string, join: boolean) {
    const board = boards.board;
    const picked = picks?.find((mark) => mark.letter === letter)?.window;
    const window = board?.selected;
    picks = null;
    if (!board || !picked) return;
    const presel = board.presel;
    if (presel) {
      board.presel = null;
      const target = frameOf(board.root, presel.pane);
      if (target && picked !== presel.pane)
        arrange(
          (board) => board.move(picked, target.id, presel.side),
          'it is already there',
        );
      return;
    }
    if (!window || picked === window) return say('that is this window');
    if (!join && !board.windows[window]) return say('only windows swap');
    if (!join)
      return arrange((board) => board.swap(window, picked), 'nothing to swap');
    const target = frameOf(board.root, picked);
    if (!target || target === frameOf(board.root, window))
      return say('already together');
    arrange(
      (board) => board.move(window, target.id, 'tab'),
      'already together',
    );
  }

  /** A canvas's key: on the canvas it works on, or a word that there is none. */
  function onCanvas(run: (board: Board) => void) {
    const board = boards.board;
    if (board?.canvas) run(board);
    else say('no canvas on this board');
  }

  /** Fills the board with the selected pane, or puts back whatever fills it. */
  function toggleExpanded() {
    const board = boards.board;
    const id = board?.expanded ?? targetPane();
    if (!board || !id) return say('select a pane first');
    if (!board.expandable(id))
      return say('nothing else to fill the board over');
    board.toggleExpanded(id);
  }

  /**
   * A column command (tiles/columns.ts) on the column holding the target
   * pane, which it selects; `nothing` says why it changed nothing.
   */
  function onColumn(
    change: (root: Tile, id: string, viewport: number) => Tile | null,
    nothing: string,
  ) {
    const board = boards.board;
    const id = targetPane();
    if (!board || !id) return say('select a window first');
    if (paneOnCanvas(board, id)) return;
    const viewport = board.viewWidth();
    if (!viewport) return;
    board.select(id);
    arrange(
      (board) => board.arrangeColumns(change(board.root, id, viewport)),
      nothing,
    );
  }

  function cycleColumn(step: 1 | -1) {
    onColumn(
      (root, id, viewport) => cycleWidth(root, id, viewport, step),
      'no other width fits',
    );
  }

  /** Whether pane `id` sits on a canvas, where the column keys do nothing: the board's own, or one in the tiles. */
  function paneOnCanvas(board: Board, id: string): boolean {
    return board.root.kind === 'canvas' || !!canvasOf(board.root, id);
  }

  /** niri's ⌥F on the tiles; on a canvas, which has no columns, it fills the board as ⌥⇧F does. */
  function maximizeColumn() {
    const board = boards.board;
    const id = targetPane();
    if (!board || !id) return say('select a window first');
    if (paneOnCanvas(board, id)) return toggleExpanded();
    board.select(id);
    arrange((board) => board.toggleMaximized(id), 'it fills the view already');
  }

  function centerColumnKey() {
    const board = boards.board;
    const id = targetPane();
    if (!board || !id) return say('select a window first');
    if (paneOnCanvas(board, id)) return;
    board.select(id);
    if (!board.center(id)) say('the columns all fit: nothing to scroll');
  }

  function centerVisibleKey() {
    const board = boards.board;
    const id = targetPane();
    if (!board || (id ? paneOnCanvas(board, id) : board.root.kind === 'canvas'))
      return;
    if (!board.center()) say('the columns all fit: nothing to scroll');
  }

  function consumeWindow() {
    onColumn(consume, 'no column to the right');
  }

  function expelWindow() {
    onColumn(expel, 'only one window in this column');
  }

  function consumeOrExpelWindow(side: 'left' | 'right') {
    onColumn(
      (root, id, viewport) => consumeOrExpel(root, id, side, viewport),
      `no column to the ${side}`,
    );
  }

  function makeSection() {
    const problem = boards.board?.makeSection();
    if (problem) say(problem);
  }

  /** The layout keys: ⌥⇧ and ⌥⌃ with an arrow or H J K L, ⌥/ and its letters, ⌥P and its arrow, ⌥G, niri's column keys (⌥F, ⌥R, ⌥C, ⌥, ⌥. ⌥[ ⌥]), ⌥⇧F, Esc. True when the key was theirs. */
  function layoutKey(event: KeyboardEvent): boolean {
    const toward = towardOf(event);
    if (event.key === 'Escape') {
      if (picks) picks = null;
      else if (arming) arming = false;
      else if (boards.board?.picked.size) boards.board.unpick();
      else if (boards.board?.presel)
        ((boards.board.presel = null), say('preselection cleared'));
      else if (boards.board?.expanded) boards.board.collapse();
      else return false;
      return true;
    }
    if (
      picks &&
      /^Key[A-Z]$/.test(event.code) &&
      !event.altKey &&
      !event.metaKey &&
      !event.ctrlKey
    ) {
      pick(event.code.slice(3).toLowerCase(), event.shiftKey);
      return true;
    }
    if (arming && toward) {
      const board = boards.board;
      arming = false;
      if (board?.selected)
        board.presel = { pane: board.selected, side: sideOf[toward] };
      return true;
    }
    if (!event.altKey || event.metaKey) return false;
    // Held down, a column key would cycle or restack on every repeat.
    if (event.repeat && COLUMN_KEYS.has(event.code)) return true;
    if (event.code === 'Slash') startPick();
    else if (event.code === 'KeyP') arm();
    else if (event.code === 'KeyG' && !event.shiftKey && !event.ctrlKey)
      makeSection();
    else if (event.code === 'KeyF' && !event.ctrlKey)
      event.shiftKey ? toggleExpanded() : maximizeColumn();
    else if (event.code === 'KeyR' && !event.ctrlKey)
      cycleColumn(event.shiftKey ? -1 : 1);
    else if (event.code === 'KeyC' && !event.shiftKey)
      event.ctrlKey ? centerVisibleKey() : centerColumnKey();
    else if (event.shiftKey || event.ctrlKey) {
      if (toward && event.shiftKey && !event.ctrlKey) moveSelected(toward);
      else if (toward && event.ctrlKey && !event.shiftKey) swapWindow(toward);
      else return false;
    } else if (event.code === 'Comma') consumeWindow();
    else if (event.code === 'Period') expelWindow();
    else if (event.code === 'BracketLeft') consumeOrExpelWindow('left');
    else if (event.code === 'BracketRight') consumeOrExpelWindow('right');
    else return false;
    return true;
  }

  /** ⌘Z or Ctrl+Z undoes a layout change; ⇧⌘Z, Ctrl+⇧Z or Ctrl+Y redoes it. */
  function undoKey(event: KeyboardEvent): boolean {
    if (!(event.metaKey || event.ctrlKey) || event.altKey) return false;
    if (event.code === 'KeyZ')
      event.shiftKey ? boards.board?.redo() : boards.board?.undo();
    else if (event.code === 'KeyY' && event.ctrlKey) boards.board?.redo();
    else return false;
    return true;
  }

  /** Splits a new, empty canvas beside the selected pane, or beside the tabs it sits in. */
  function canvasBeside() {
    const board = boards.board;
    const id = targetPane();
    const frame = board && id ? frameOf(board.root, id) : null;
    if (board && frame) board.addCanvas(frame.id, 'right');
  }

  function popOutSelected() {
    const id = targetPane();
    if (id) popouts.popOut(id);
    else say('select a pane first');
  }

  /** Moves what is picked, else the selected pane, onto a board of its own. */
  function toNewBoard() {
    const board = boards.board;
    if (!board) return;
    const picked = [...board.picked];
    const ids = picked.length
      ? picked
      : [targetPane()].filter((id): id is string => !!id);
    if (!ids.length) return say('select a pane first');
    board.unpick();
    if (!boards.popToBoard(ids)) say('that is the whole board already');
  }

  function closeSelected() {
    const board = boards.board;
    const selected = targetPane();
    if (board && selected) board.remove(selected);
  }

  function focusSelectedWindow(): boolean {
    const id = targetWindowId();
    if (!id) return false;
    const node = slotOf(id);
    const field = node?.querySelector<HTMLElement>(
      '.editor, textarea, input[type="search"], input[type="text"]',
    );
    if (!field) return false;
    field.focus();
    return true;
  }

  // Alt+1–9 (Ctrl+1–9 on Firefox for Linux, which keeps Alt for its own tabs) shows that board,
  // even from a text field, where Alt would type a digit or a US Mac's ¡™£¢∞§¶•ª. A field keeps
  // other layouts' Alt characters (⌥8 is { and ⌥2 is “ on a German Mac); Ctrl types none, so it
  // always jumps. A terminal keeps the keys for its shell.
  function boardKey(event: KeyboardEvent) {
    if (deletingArtifact) return;
    // The commands palette: Alt+Shift+P on Firefox, which keeps Ctrl+Shift+P for itself.
    if (
      commandsOnAlt &&
      event.altKey &&
      event.shiftKey &&
      !event.ctrlKey &&
      !event.metaKey &&
      event.code === 'KeyP'
    ) {
      event.preventDefault();
      event.stopPropagation();
      settingsOpen = false;
      newOpen = false;
      help = null;
      paletteStart = '>';
      paletteOpen = !paletteOpen;
      return;
    }
    if (event.metaKey || event.ctrlKey) {
      const k = event.key.toLowerCase();
      if (
        !event.shiftKey &&
        !event.altKey &&
        (k === 'k' || event.code === 'KeyK')
      ) {
        event.preventDefault();
        event.stopPropagation();
        settingsOpen = false;
        newOpen = false;
        help = null;
        paletteStart = '';
        paletteOpen = !paletteOpen;
        return;
      }
      if (
        !commandsOnAlt &&
        event.shiftKey &&
        !event.altKey &&
        (k === 'p' || event.code === 'KeyP')
      ) {
        event.preventDefault();
        event.stopPropagation();
        settingsOpen = false;
        newOpen = false;
        help = null;
        paletteStart = '>';
        paletteOpen = !paletteOpen;
        return;
      }
      if (!event.shiftKey && !event.altKey && event.key === ',') {
        event.preventDefault();
        event.stopPropagation();
        newOpen = false;
        paletteOpen = false;
        openSettings();
        return;
      }
    }
    const held = altSwitchesTabs
      ? event.ctrlKey && !event.altKey
      : event.altKey && !event.ctrlKey;
    if (
      !held ||
      event.metaKey ||
      event.shiftKey ||
      !/^(Digit|Numpad)[1-9]$/.test(event.code)
    )
      return;
    // A terminal and the agent's browser keep the keys inside them, the page
    // owning the digits a board jump would take.
    if ((event.target as Element | null)?.closest('.pty-view, .browser-view'))
      return;
    if (event.altKey && typing(event) && !/^[1-9¡™£¢∞§¶•ª]$/.test(event.key))
      return;
    event.preventDefault();
    event.stopPropagation();
    const tab = boards.tabs[Number(event.code.at(-1)) - 1];
    if (tab) boards.show(tab.id);
  }

  function keydown(event: KeyboardEvent) {
    if (settingsOpen) return;
    if (paletteOpen || gallery || newOpen || layout.focus) return;
    // A key the field acted on is its own.
    if (typing(event) && (event.defaultPrevented || !boardTakes(event))) return;
    if (layoutKey(event) || undoKey(event)) return event.preventDefault();
    if (event.metaKey || event.ctrlKey) return;
    if (event.altKey) {
      const toward = towardOf(event);
      if (toward) focusWindow(toward);
      else if (
        event.code === 'Equal' ||
        event.code === 'NumpadAdd' ||
        event.key === '+' ||
        event.key === '='
      )
        zoomSelectedWindow(1);
      else if (
        event.code === 'Minus' ||
        event.code === 'NumpadSubtract' ||
        event.key === '-' ||
        event.key === '_'
      )
        zoomSelectedWindow(-1);
      else if (
        event.code === 'Digit0' ||
        event.code === 'Numpad0' ||
        event.key === '0'
      )
        zoomSelectedWindow(0);
      else return;
      return event.preventDefault();
    }
    if (event.key === '[') setRailOpen(!railOpen);
    else if (event.key === '{') boards.step(-1);
    else if (event.key === '}') boards.step(1);
    else if (event.key === 'F2') boards.renaming = boards.active;
    else if (event.key === '!' && event.code === 'Digit1')
      onCanvas((board) => board.fit());
    else if (event.key === ')' && event.code === 'Digit0')
      onCanvas((board) => board.zoomTo(1));
    else if (event.key === 's' || event.key === 'c' || event.key === 'N')
      newOpen = true;
    else if (event.key === 't' || event.key === 'T') openTerminal();
    else if (event.key === 'b') boards.create();
    else if (event.key === 'w') closeSelected();
    else if (event.key === 'W') boards.active && boards.close(boards.active);
    else if (event.key === 'a' && artifactsEnabled) gallery = 'open';
    else if (event.key === 'r') sessions.refresh();
    else if (event.key === '?') help = help === 'keys' ? null : 'keys';
    else if (event.key === 'm') onCanvas((board) => board.toggleMap());
    else if (event.key === 'n') boards.board?.noteAt();
    else if (event.key === '+' || event.key === '=')
      onCanvas((board) => board.stepZoom(1));
    else if (event.key === '-' || event.key === '_')
      onCanvas((board) => board.stepZoom(-1));
    else if (event.key === '/') focusFilter();
    else if (
      event.key === 'Enter' &&
      (event.target === document.body ||
        (event.target as Element | null)?.closest('.svelte-flow'))
    ) {
      if (!focusSelectedWindow()) return;
    } else return;
    event.preventDefault();
  }

  const linkLabel = {
    connecting: 'connecting',
    online: 'connected',
    offline: 'daemon unreachable',
    unauthorized: 'signed out: open the link albedo web printed',
  };
</script>

<svelte:window
  onkeydowncapture={boardKey}
  onkeydown={keydown}
  onpointerdowncapture={() => ((picks = null), (arming = false))}
  onpointermove={near}
  onmouseout={(event) =>
    peek && !event.relatedTarget && ((pointerNear = false), unpeek())}
/>

{#if layout.phone}
  <Phone
    onsettings={() => openSettings()}
    onusage={() => (usageSheetOpen = true)}
    onnew={() => (newOpen = true)}
    usageOpen={usageSheetOpen}
  />
{:else}
  <div
    class="shell"
    class:rail-closed={!railBeside}
    class:right={prefs.sidebarRight}
    class:split={layout.split}
  >
    <header class="topbar">
      <div class="start">
        <Button
          variant="ghost"
          icon={prefs.sidebarRight ? 'panel-right' : 'panel-left'}
          label={railOpen ? 'Hide sessions' : 'Show sessions'}
          title="{railOpen ? 'Hide' : 'Show'} sessions ([)"
          aria-keyshortcuts="["
          onclick={() => setRailOpen(!railOpen)}
        >
          <kbd class="bracket">[</kbd>
        </Button>
        <span class="brand">
          <span class="spark" aria-hidden="true">✦</span>
          <span class="brand-ink">albedo</span>
        </span>
      </div>
      <Tabs />
      {#if sessions.link !== 'online'}
        <span class="link" role="status">{linkLabel[sessions.link]}</span>
      {/if}
      <div class="end">
        <Button
          variant="ghost"
          icon="bar-chart"
          label="usage and limits"
          data-usage-toggle
          aria-expanded={usageOpen}
          aria-haspopup="dialog"
          title="Usage and limits"
          onclick={() => (usageOpen = !usageOpen)}
        />
        <button class="command" onclick={() => (paletteOpen = true)}>
          <Icon name="search" />
          <span>search</span>
          <kbd>{shortcut('K')}</kbd>
        </button>
        <Button
          variant="ghost"
          icon="circle-help"
          label="about albedo"
          data-about-toggle
          aria-expanded={help === 'about'}
          title="about albedo"
          onclick={() => (help = help === 'about' ? null : 'about')}
        />
        <span class="settings">
          <Button
            variant="ghost"
            icon="settings"
            class={boards.board?.windows.settings ? 'on' : ''}
            label={mcp.attention.length
              ? `Settings · ${mcp.attention.length} MCP server${mcp.attention.length === 1 ? '' : 's'} need you to sign in`
              : 'Settings'}
            data-settings-toggle
            pressed={boards.board?.selected === 'settings'}
            title={mcp.attention.length
              ? `Settings · ${mcp.attention.length} MCP server${mcp.attention.length === 1 ? '' : 's'} need you to sign in`
              : `Settings (${shortcut(',')})`}
            onclick={() => openSettings()}
          />
          {#if mcp.attention.length}
            <span class="attention" aria-hidden="true"></span>
          {/if}
        </span>
      </div>
    </header>

    {#if railBeside}<Rail
        bind:search
        onnew={() => (newOpen = true)}
        onopen={(session) => layout.split && layout.focusSession(session.id)}
      />{/if}

    <main onpointermovecapture={edge}>
      {#if railOpen && layout.compact}
        <button
          class="scrim"
          tabindex="-1"
          aria-label="Hide sessions"
          onclick={() => setRailOpen(false)}
        ></button>
        <div class="drawer">
          <Rail
            bind:search
            onnew={() => (setRailOpen(false), (newOpen = true))}
            onopen={() => setRailOpen(false)}
          />
        </div>
      {/if}
      {#if peek}
        <div
          class="peek"
          bind:this={peekEl}
          onfocusout={(event) =>
            !pointerNear &&
            !peekEl?.contains(event.relatedTarget as Node) &&
            unpeek()}
        >
          <Rail
            bind:search
            onnew={() => (newOpen = true)}
            onopen={(session) => {
              peek = false;
              if (layout.split) layout.focusSession(session.id);
            }}
          />
        </div>
      {/if}
      {#if layout.focus && layout.split}
        {#key layout.focus}{#await focusChat() then FocusChat}<FocusChat
              sessionId={layout.focus}
              docked
            />{/await}{/key}
      {/if}
      {#if boards.board}
        {#key boards.board}
          <BoardView
            board={boards.board}
            onstepboard={(by) => boards.step(by)}
            onpalette={() => (paletteOpen = true)}
            onnew={() => (newOpen = true)}
          />
          <Marks board={boards.board} picks={picks ?? []} {hint} />
        {/key}
      {/if}
    </main>
    {#if usageOpen}
      {#await usageMenu() then UsageMenu}<UsageMenu
          onclose={() => (usageOpen = false)}
          onwindow={openUsage}
        />{/await}
    {/if}
  </div>
{/if}

{#if layout.focus && !layout.phone && !layout.split}
  {#key layout.focus}{#await focusChat() then FocusChat}<FocusChat
        sessionId={layout.focus}
      />{/await}{/key}
{/if}

{#if settingsOpen}
  {#await settingsDialog() then SettingsDialog}<SettingsDialog
      onclose={() => (settingsOpen = false)}
    />{/await}
{/if}

{#if usageSheetOpen}
  {#await Promise.all( [viewSheet(), usageView()] ) then [ViewSheet, UsageView]}<ViewSheet
      title="usage & limits"
      onclose={() => (usageSheetOpen = false)}
    >
      <UsageView />
    </ViewSheet>{/await}
{/if}

{#if statsSheetOpen}
  {#await Promise.all( [viewSheet(), statsView()] ) then [ViewSheet, StatsView]}<ViewSheet
      title="stats"
      onclose={() => (statsSheetOpen = false)}
    >
      <StatsView
        onwrapped={(year) => ((statsSheetOpen = false), openWrapped(year))}
      />
    </ViewSheet>{/await}
{/if}

{#if recap.wrapped}
  {#await wrappedOverlay() then WrappedOverlay}<WrappedOverlay
      year={recap.wrapped.year}
      state={recap.wrapped.state}
      onclose={closeWrapped}
      onstats={openStats}
    />{/await}
{/if}

{#if recap.ready !== null && !sessionExports.told}
  {@const year = recap.ready}
  <Toast
    icon="sparkles"
    title="your {year} wrapped is ready ✧"
    desc="a little look back at the year, whenever you like"
    action={{ label: 'open', run: () => openWrapped(year) }}
    ondismiss={() => (recap.ready = null)}
  />
{/if}

{#if sessionExports.shown}
  {@const flow = sessionExports.shown}
  {#await exportDialog() then ExportDialog}<ExportDialog
      {flow}
      title={sessions.mesh.title(
        flow.sessionId,
        sessions.byId.get(flow.sessionId)?.name,
      )}
      onclose={sessionExports.close}
    />{/await}
{:else if sessionExports.told}
  {@const flow = sessionExports.told}
  {@const ready = flow.step === 'review'}
  <Toast
    icon={ready ? 'circle-check' : 'triangle-alert'}
    tone={ready ? 'success' : 'danger'}
    title={ready ? 'The redacted copy is ready' : 'The export stopped'}
    desc={sessions.mesh.title(
      flow.sessionId,
      sessions.byId.get(flow.sessionId)?.name,
    )}
    action={{
      label: ready ? 'review' : 'open',
      run: () => sessionExports.open(flow.sessionId),
    }}
    ondismiss={() => (sessionExports.told = null)}
  />
{/if}

{#if newOpen}
  {#await newSession() then NewSession}
    {#key machine}
      <NewSession
        {machine}
        onmachine={(id) => (machine = id)}
        onclose={() => (newOpen = false)}
      />
    {/key}
  {/await}
{/if}

{#if help}
  <About
    bind:view={() => help ?? 'about', (view) => (help = view)}
    onclose={() => (help = null)}
  />
{/if}

{#if paletteOpen}
  <Palette
    placeholder="open a session or run a command…"
    search={searchPalette}
    start={paletteStart}
    filterDefaults={sessions.defaults}
    searching={paletteSessions.loading &&
      !paletteQuery.trimStart().startsWith('>')}
    onquery={(query, filter) => (
      (paletteQuery = query),
      (paletteFilter = filter)
    )}
    onclose={() => (
      (paletteOpen = false),
      (paletteStart = ''),
      (paletteQuery = ''),
      (paletteFilter = {})
    )}
  />
{/if}

{#if gallery}
  {#key gallery}
    <Palette
      placeholder={gallery === 'open'
        ? 'open an artifact…'
        : 'find an artifact to delete…'}
      closeOnChoose={gallery !== 'delete'}
      search={(query) => artifactItems(query, gallery === 'delete')}
      onclose={() => (gallery = null)}
    />
  {/key}
{/if}

{#if deletingArtifact}
  <DeleteArtifact
    artifact={deletingArtifact}
    remove={removeArtifact}
    refresh={async () => {
      if (!deletingArtifact) return;
      const { machine } = sessionTarget(deletingArtifact.id);
      const found = await listArtifacts({ machine });
      shelf = [
        ...shelf.filter((item) => sessionTarget(item.id).machine !== machine),
        ...found,
      ];
    }}
    onclose={() => (deletingArtifact = null)}
  />
{/if}

<style>
  .shell {
    display: grid;
    grid-template-rows: 44px 1fr;
    grid-template-columns: 264px 1fr;
    height: 100%;
  }
  .shell.rail-closed {
    grid-template-columns: 1fr;
  }
  .topbar {
    display: grid;
    grid-column: 1 / -1;
    grid-template-columns: 264px 1fr auto auto;
    grid-template-areas: 'start tabs link end';
    align-items: stretch;
    background: var(--rail);
  }
  /* Give installed WebKit the painted bar to sample for the status bar. */
  @media (display-mode: standalone) {
    .topbar {
      position: sticky;
      top: 0;
    }
  }
  .rail-closed .topbar {
    grid-template-columns: auto 1fr auto auto;
  }
  .topbar > :global(.tabs) {
    grid-area: tabs;
  }
  .link {
    grid-area: link;
  }
  .end {
    grid-area: end;
  }
  /* Mirrored: the sessions on the right, with their toggle and the brand
     above them, and search and settings on the left. */
  .shell.right {
    grid-template-columns: 1fr 264px;
  }
  .shell.right.rail-closed {
    grid-template-columns: 1fr;
  }
  .shell.right > :global(aside) {
    grid-area: 2 / 2;
  }
  .shell.right > main {
    grid-area: 2 / 1;
  }
  /* An opened foldable: the sessions take one half and the canvas, or the
     chat docked over it, the other, split where the fold is when the browser
     says so. */
  .shell.split {
    --pane: 50%;
    grid-template-columns: var(--pane) 1fr;
  }
  .split .topbar {
    grid-template-columns: var(--pane) 1fr auto auto;
  }
  .shell.right.split {
    grid-template-columns: 1fr var(--pane);
  }
  .right.split .topbar {
    grid-template-columns: auto 1fr auto var(--pane);
  }
  .shell.split.rail-closed,
  .shell.right.split.rail-closed {
    grid-template-columns: 1fr;
  }
  .split.rail-closed .topbar {
    grid-template-columns: auto 1fr auto auto;
  }
  @media (horizontal-viewport-segments: 2) {
    .shell.split {
      --pane: env(viewport-segment-width 0 0, 50%);
    }
    .shell.right.split {
      --pane: env(viewport-segment-width 1 0, 50%);
    }
  }
  .right .topbar {
    grid-template-columns: auto 1fr auto 264px;
    grid-template-areas: 'end tabs link start';
  }
  .right.rail-closed .topbar {
    grid-template-columns: auto 1fr auto auto;
  }
  .right .start {
    flex-direction: row-reverse;
    padding: 0 var(--space-4) 0 var(--space-6);
  }
  .right .end {
    padding: 0 var(--space-3) 0 var(--space-5);
  }
  .start {
    display: flex;
    grid-area: start;
    align-items: center;
    gap: var(--space-3);
    padding: 0 var(--space-6) 0 var(--space-4);
  }
  /* lift the bracket glyph, whose ink sits low in the em box */
  .start :global(kbd.bracket) {
    padding-bottom: 0.36em;
  }
  .brand {
    font-size: calc(var(--type-lg) * var(--ui-scale));
    font-weight: var(--weight-strong);
    letter-spacing: -0.02em;
    white-space: nowrap;
  }
  .spark {
    color: var(--brand-from);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  /* Search opens the palette, so it is drawn as the field it becomes. */
  .command {
    display: inline-flex;
    align-items: center;
    gap: var(--space-4);
    width: 220px;
    height: var(--h-md);
    padding: 0 var(--space-3) 0 10px;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-md) * var(--ui-scale));
    background: var(--raised);
    border: 0;
    border-radius: var(--r-md);
    box-shadow: inset 0 0 0 1px var(--edge);
    cursor: pointer;
    transition: box-shadow var(--dur-quick) ease;
  }
  /* Its ink sits as far from the icons beside it as they sit from each other. */
  .end > .command {
    margin-inline: var(--space-4);
  }
  .command:hover {
    box-shadow: inset 0 0 0 1px var(--muted);
  }
  .command:focus-visible {
    outline: var(--ring);
    outline-offset: 1px;
  }
  .command kbd {
    margin-inline-start: auto;
  }
  @media (max-width: 900px) {
    .command {
      width: auto;
    }
  }
  /* On a touch screen the bar is sized for a finger, and with no keyboard or
     trackpad (keyboard.ts) the keys go. A phone on its side keeps the bar
     short, since it has little height to give. */
  @media (pointer: coarse) and (min-height: 500px) {
    .shell {
      grid-template-rows: 52px 1fr;
    }
  }
  :global(html[data-touch]) .topbar kbd {
    display: none;
  }
  .settings {
    position: relative;
    display: flex;
  }
  .attention {
    position: absolute;
    top: 3px;
    right: 3px;
    width: 7px;
    height: 7px;
    border-radius: var(--r-full);
    background: var(--danger);
    pointer-events: none;
  }
  /* The last icon's ink as far from the window's edge as the first one's. */
  .end {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    padding: 0 var(--space-5) 0 var(--space-3);
  }
  /* Settings open on the board, selected or not. */
  .settings > :global(.on) {
    color: var(--text);
    background: var(--pressed);
  }
  .link {
    align-self: center;
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  main {
    position: relative;
    min-width: 0;
    min-height: 0;
    overflow: hidden;
  }
  /* The hidden sessions, out over the canvas while the pointer is at its edge. */
  .peek {
    position: absolute;
    top: 8px;
    bottom: 8px;
    left: 8px;
    z-index: var(--z-peek);
    display: flex;
    width: 264px;
    overflow: hidden;
    border-radius: var(--r-xl);
    box-shadow: var(--overlay);
  }
  .peek > :global(aside) {
    flex: 1;
    min-width: 0;
  }
  .right .peek {
    right: 8px;
    left: auto;
  }
  /* The sessions over the canvas on a touch screen with little room: from
     the edge, full height. */
  .drawer {
    position: absolute;
    top: 0;
    bottom: 0;
    left: 0;
    z-index: var(--z-peek);
    display: flex;
    width: min(320px, 85%);
    box-shadow: var(--overlay);
    animation: slide-in var(--dur-slow) var(--ease-drawer);
  }
  .drawer > :global(aside) {
    flex: 1;
    min-width: 0;
  }
  .right .drawer {
    right: 0;
    left: auto;
    animation-name: slide-in-right;
  }
  .scrim {
    position: absolute;
    inset: 0;
    z-index: var(--z-peek);
    padding: 0;
    background: var(--scrim);
    border: 0;
    backdrop-filter: blur(2px);
    animation: fade-in var(--dur-slow) ease;
  }
  @media (prefers-reduced-motion: reduce) {
    .drawer,
    .scrim {
      animation: none;
    }
  }
  @keyframes slide-in {
    from {
      transform: translateX(-100%);
    }
  }
  @keyframes slide-in-right {
    from {
      transform: translateX(100%);
    }
  }
  @keyframes fade-in {
    from {
      opacity: 0;
    }
  }
</style>
