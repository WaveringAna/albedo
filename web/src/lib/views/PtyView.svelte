<script lang="ts">
  import { onMount, tick, untrack } from 'svelte';
  import { Terminal } from '@xterm/xterm';
  import { FitAddon } from '@xterm/addon-fit';
  import { WebLinksAddon } from '@xterm/addon-web-links';
  import { WebglAddon } from '@xterm/addon-webgl';
  import '@xterm/xterm/css/xterm.css';
  import { windowBoard } from '../board/boards.svelte';
  import { PtyClient, type TerminalReady } from '../runtime/terminals.svelte';
  import { TerminalEcho } from '../runtime/terminal-echo';
  import { prefs } from '../ui/prefs.svelte';
  import { fontStack } from '../ui/foundation/fonts';
  import { option } from '../ui/keys';
  import {
    MINIMUM_CONTRAST,
    terminalColors,
    toHex,
  } from '../runtime/terminal-theme';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';

  let {
    terminalId,
    cwd = '',
    sessionId = '',
    windowId,
    onready,
    onexit,
  }: {
    terminalId: string;
    cwd?: string;
    sessionId?: string;
    /** The board window it is drawn in, whose zoom it undoes. */
    windowId?: string;
    onready?: (ready: TerminalReady) => void;
    onexit?: (code: number) => void;
  } = $props();

  const FONT_SIZE = 13;
  // The system's monospace, not the app's Paper Mono: prompts draw powerline,
  // nerd-font and braille glyphs that Paper Mono lacks.
  const TERMINAL_FONTS =
    'ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace';
  /** How long the terminal waits for its font before opening without it. */
  const FONT_WAIT = 1000;
  const fontFamily = $derived(
    fontStack(prefs.fonts.code, TERMINAL_FONTS) ?? TERMINAL_FONTS,
  );
  /** How long the zoom holds still before the text is drawn at it. */
  const SETTLE = 150;

  // A zoomed canvas is a stretched bitmap, so the terminal is drawn at the
  // zoom it is shown at, in a box that many times larger scaled back down.
  // Mid-pinch the old bitmap stretches; once the zoom holds still the font
  // follows, and the glyph atlas is drawn again once per gesture.
  const getBoard = windowBoard();
  const zoom = $derived((windowId && getBoard()?.zoomOf(windowId)) || 1);
  let drawn = $state(untrack(() => zoom));
  $effect(() => {
    const next = zoom;
    const timer = setTimeout(() => (drawn = next), SETTLE);
    return () => clearTimeout(timer);
  });

  let container = $state<HTMLElement>();

  // A bitmap at a fraction of a pixel is sampled between pixels and its text
  // blurs, and a canvas's pan and zoom put windows anywhere. Once a gesture
  // settles, the screen is nudged onto the pixel grid; a whole pixel more or
  // less is still on it, so the nudge stays under one.
  let nudge = $state({ x: 0, y: 0 });
  function snap() {
    const bitmap = container?.querySelector('canvas');
    if (!bitmap) return;
    const { left, top } = bitmap.getBoundingClientRect();
    const ratio = devicePixelRatio;
    const along = (from: number, at: number) => {
      const off = from * zoom * ratio + Math.round(at * ratio) - at * ratio;
      return (off - Math.round(off)) / ratio / zoom;
    };
    nudge = { x: along(nudge.x, left), y: along(nudge.y, top) };
  }
  $effect(() => {
    void drawn;
    void getBoard()?.viewport;
    let timer = setTimeout(snap, SETTLE);
    const later = () => {
      clearTimeout(timer);
      timer = setTimeout(snap, SETTLE);
    };
    const settles = ['pointerup', 'keyup', 'wheel', 'resize'];
    for (const type of settles)
      addEventListener(type, later, { passive: true });
    return () => {
      clearTimeout(timer);
      for (const type of settles) removeEventListener(type, later);
    };
  });

  let term: Terminal | null = null;
  let fitAddon: FitAddon | null = null;
  let client: PtyClient | null = null;
  let echo: TerminalEcho | undefined;

  function localEcho(terminal: Terminal) {
    const screen = terminal.element?.querySelector('.xterm-screen');
    if (!screen) return;
    const layer = document.createElement('div');
    layer.className = 'pty-echo';
    layer.setAttribute('aria-hidden', 'true');
    const preview = new TerminalEcho(terminal, (change) => {
      if (!change) {
        if (!layer.parentNode) return;
        layer.remove();
        layer.replaceChildren();
        return;
      }
      const { column, row, text, width } = change;
      const { fontSize, fontFamily } = terminal.options;
      const style = layer.style;
      style.left = `${(column * 100) / terminal.cols}%`;
      style.top = `${(row * 100) / terminal.rows}%`;
      style.width = `${(width * 100) / terminal.cols}%`;
      style.height = `${100 / terminal.rows}%`;
      style.font = `${fontSize}px ${fontFamily}`;
      style.gridTemplateColumns = `repeat(${width}, minmax(0, 1fr))`;
      style.setProperty('--caret', `${(text.length * 100) / width}%`);
      layer.replaceChildren(
        ...Array.from(text, (char) => {
          const cell = document.createElement('span');
          cell.textContent = char;
          return cell;
        }),
      );
      if (!layer.parentNode) screen.append(layer);
    });
    terminal.textarea?.addEventListener('blur', preview.reset);
    return preview;
  }

  let cols = $state(80);
  let rows = $state(24);
  let running = $state(true);
  let exitCode = $state<number | null>(null);
  let shell = $state('sh');
  let currentCwd = $state(untrack(() => cwd));
  let error = $state<string | null>(null);

  // The client's colours are color-mix() expressions; a probe's computed colour
  // painted on a 1×1 canvas gives the hex the contrast maths needs.
  function resolveColors(names: string[]): string[] {
    const context = document
      .createElement('canvas')
      .getContext('2d', { willReadFrequently: true });
    if (!container || !context) return [];
    const probe = container.appendChild(document.createElement('span'));
    const colors = names.map((name) => {
      probe.style.color = `var(${name})`;
      context.fillStyle = getComputedStyle(probe).color;
      context.fillRect(0, 0, 1, 1);
      const [r, g, b] = context.getImageData(0, 0, 1, 1).data;
      return toHex([r, g, b]);
    });
    probe.remove();
    return colors;
  }

  function resolveTheme() {
    const [background, foreground, accent, added, danger] = resolveColors([
      '--well',
      '--text',
      '--accent',
      '--success',
      '--danger',
    ]);
    if (!background) return undefined;
    return terminalColors({
      mode: prefs.resolved,
      background,
      foreground,
      accent,
      added,
      danger,
    });
  }

  function applyTheme() {
    if (!term || !container) return;
    const theme = resolveTheme();
    if (theme) term.options.theme = theme;
  }

  /** Loads the faces the terminal draws with, so xterm measures its cell with them and not a fallback. */
  function loadFonts(): Promise<unknown> {
    return document.fonts
      .load(`${FONT_SIZE * drawn}px ${fontFamily}`)
      .catch(() => undefined);
  }

  /** Measures the cell again with the faces loaded now; xterm measures only when the family changes. */
  function remeasure() {
    if (!term) return;
    term.options.fontFamily = `${fontFamily}, monospace`;
    term.options.fontFamily = fontFamily;
    fitTerminal();
  }

  function fitTerminal() {
    if (!fitAddon || !term || !container) return;
    try {
      fitAddon.fit();
      if (term.cols !== cols || term.rows !== rows) {
        cols = term.cols;
        rows = term.rows;
        client?.resize(cols, rows);
      }
    } catch {}
  }

  // A WebGL context the browser takes back (Chrome keeps sixteen per page and
  // drops the oldest) leaves the terminal on the DOM renderer, as does a
  // browser without WebGL2.
  function drawWithWebgl(terminal: Terminal) {
    try {
      const webgl = new WebglAddon();
      webgl.onContextLoss(() => webgl.dispose());
      terminal.loadAddon(webgl);
    } catch {}
  }

  export function restart() {
    if (!client) return;
    exitCode = null;
    running = true;
    echo?.reset();
    term?.reset();
    client.restart(cols, rows);
    fitTerminal();
  }

  // The connection failed, not the shell: attach to the same one again.
  function reconnect() {
    client?.reconnect();
  }

  export function clear() {
    echo?.reset();
    term?.clear();
  }

  export function interrupt() {
    echo?.reset();
    client?.signal('SIGINT');
  }

  onMount(() => {
    if (!container) return;

    client = new PtyClient(terminalId, { cwd, sessionId, cols: 80, rows: 24 });

    const terminal = new Terminal({
      cursorBlink: prefs.blinkCursor,
      cursorStyle: 'bar',
      cursorWidth: 2,
      fontFamily,
      fontSize: FONT_SIZE * drawn,
      lineHeight: 1.35,
      allowTransparency: true,
      drawBoldTextInBrightColors: true,
      minimumContrastRatio: MINIMUM_CONTRAST,
      scrollback: 10000,
    });
    term = terminal;

    const fit = new FitAddon();
    fitAddon = fit;
    terminal.loadAddon(fit);
    terminal.loadAddon(new WebLinksAddon());

    // Opened once its font has loaded (or FONT_WAIT has passed), so the
    // first cell measure is the font's own and nothing reflows after.
    const host = container;
    let gone = false;
    const opened = Promise.race([
      loadFonts(),
      new Promise((done) => setTimeout(done, FONT_WAIT)),
    ]).then(() => {
      if (gone) return false;
      terminal.open(host);
      drawWithWebgl(terminal);
      echo = localEcho(terminal);
      applyTheme();
      return true;
    });

    // The shell gets every key, Esc and Tab too, so the app's keys need one
    // way out: ⌥Esc leaves the focus to the board, the window still selected.
    terminal.attachCustomKeyEventHandler((event) => {
      if (event.key !== 'Escape' || !event.altKey) return true;
      if (event.type === 'keydown') terminal.blur();
      return false;
    });

    // Replayed history still holds the shell's old queries (reedline's CSI 6n
    // before every prompt); answering them again hands the shell stale cursor
    // positions, and it draws its prompt over the output.
    let replaying = false;

    terminal.onData((data) => {
      if (replaying) return;
      client?.sendInput(data);
      if (client?.connected && document.activeElement === terminal.textarea)
        echo?.input(data);
    });

    terminal.onBinary((data) => {
      echo?.reset();
      if (!replaying)
        client?.sendInput(
          new Uint8Array(data.split('').map((c) => c.charCodeAt(0))),
        );
    });

    client.onOutput((chunk, replay, parsed) => {
      if (!replay) return terminal.write(chunk, parsed);
      // A reconnect replays everything again; on top of what is shown it would repeat.
      echo?.reset();
      terminal.reset();
      replaying = true;
      terminal.write(chunk, () => (replaying = false));
    });

    client.onExit((code) => {
      echo?.reset();
      running = false;
      exitCode = code;
      onexit?.(code);
    });

    // After the first fit, so the shell starts at the size it is shown at.
    void opened.then((open) => {
      if (!open) return;
      requestAnimationFrame(() => {
        fitTerminal();
        client?.connect();
        terminal.focus();
      });
    });
    // A face that loads later (a bold one, or one another view asked for)
    // can change the cell: measure again.
    document.fonts.addEventListener('loadingdone', remeasure);

    const observer = new ResizeObserver(() => {
      requestAnimationFrame(fitTerminal);
    });
    observer.observe(container);

    return () => {
      gone = true;
      document.fonts.removeEventListener('loadingdone', remeasure);
      observer.disconnect();
      client?.dispose();
      echo?.reset();
      echo = undefined;
      terminal.dispose();
      term = null;
      fitAddon = null;
      client = null;
    };
  });

  // Follow client state reactively
  $effect(() => {
    if (!client) return;
    if (client.ready) {
      currentCwd = client.ready.cwd;
      shell = client.ready.shell;
      running = client.ready.state === 'running';
      if (client.ready.exit_code !== null) exitCode = client.ready.exit_code;
      onready?.(client.ready);
    }
    if (!client.connected || client.error) echo?.reset();
    error = client.error;
  });

  $effect(() => {
    const size = FONT_SIZE * drawn;
    if (!term || term.options.fontSize === size) return;
    term.options.fontSize = size;
    fitTerminal();
  });

  // A family added through the picker lands in sources once its faces are
  // registered, already loaded, so no 'loadingdone' follows: measure then too.
  $effect(() => {
    const family = fontFamily;
    void prefs.fonts.sources;
    if (!term) return;
    term.options.fontFamily = family;
    void loadFonts().then(remeasure);
  });

  // Follow theme changes
  $effect(() => {
    prefs.resolved;
    JSON.stringify(prefs.palettes[prefs.resolved]);
    // After the client's own variables have changed, which applyTheme reads.
    const frame = requestAnimationFrame(applyTheme);
    return () => cancelAnimationFrame(frame);
  });
</script>

<div class="pty-view holds-wheel">
  <div class="terminal-container">
    <div
      class="screen"
      class:settled={drawn === zoom}
      bind:this={container}
      style:--zoom={drawn}
      style:transform={drawn === 1 && !nudge.x && !nudge.y
        ? undefined
        : `translate(${nudge.x}px, ${nudge.y}px) scale(${1 / drawn})`}
    ></div>
  </div>

  {#if error}
    <div class="banner error-banner" role="alert">
      <Icon name="circle-alert" />
      <span class="body">{error}</span>
      <Button variant="primary" size="sm" onclick={reconnect}>retry</Button>
    </div>
  {/if}

  {#if !running && exitCode !== null}
    <div class="banner exit-banner" role="status">
      <Icon name="info" />
      <span class="body">process exited (code {exitCode})</span>
      <Button variant="primary" size="sm" onclick={restart}>
        restart shell
      </Button>
    </div>
  {/if}

  <footer class="terminal-bar">
    <span class="dims">{cols} × {rows}</span>
    <div class="actions">
      <span class="leave">{option('esc')} leave</span>
      <Button
        variant="ghost"
        size="sm"
        class="mono"
        title="Send Ctrl+C to running process"
        onclick={interrupt}
      >
        ^C
      </Button>
      <Button
        variant="ghost"
        size="sm"
        title="Clear terminal screen"
        onclick={clear}
      >
        clear
      </Button>
      <Button
        variant="ghost"
        size="sm"
        icon="refresh-cw"
        title="Restart shell session"
        onclick={restart}
      >
        restart
      </Button>
    </div>
  </footer>
</div>

<style>
  .pty-view {
    position: relative;
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
    width: 100%;
    height: 100%;
    background: var(--well);
    overflow: hidden;
    border-radius: 0 0 var(--r-xl) var(--r-xl);
  }

  .terminal-container {
    position: relative;
    flex: 1;
    min-height: 0;
    width: 100%;
    overflow: hidden;
  }

  .screen {
    position: absolute;
    top: 0;
    left: 0;
    width: calc(100% * var(--zoom));
    height: calc(100% * var(--zoom));
    transform-origin: 0 0;
  }

  /* Window zoom and its undoing multiply to a hair off 1 at most zooms, and a
     smoothed bitmap blurs at that; at rest each pixel is copied instead. */
  .screen.settled :global(canvas) {
    image-rendering: pixelated;
  }

  .terminal-container :global(.xterm) {
    position: absolute;
    inset: 0;
    padding: calc(8px * var(--zoom)) calc(12px * var(--zoom));
  }

  .pty-view :global(.xterm .xterm-viewport) {
    background-color: transparent !important;
    scrollbar-width: thin;
    overscroll-behavior: contain;
  }

  .pty-view :global(.xterm .xterm-screen) {
    /* crisp text rendering */
    -webkit-font-smoothing: subpixel-antialiased;
  }

  /* The overlay shares xterm's cell grid and never enters selection or scrollback. */
  .pty-view :global(.pty-echo) {
    position: absolute;
    z-index: 8;
    display: grid;
    place-items: center;
    white-space: pre;
    pointer-events: none;
    user-select: none;
    color: var(--text);
    background: var(--well);
    box-shadow: 2px 0 var(--well);
    -webkit-font-smoothing: antialiased;
    text-decoration: underline dotted var(--muted);
    text-underline-offset: 2px;
  }

  .pty-view :global(.pty-echo)::after {
    content: '';
    position: absolute;
    left: var(--caret);
    width: 2px;
    height: 100%;
    background: var(--accent);
  }

  /* What happened to the shell, floating over its screen as the artifact's toast. */
  .banner {
    position: absolute;
    top: var(--space-5);
    right: var(--space-5);
    z-index: 20;
    display: flex;
    align-items: center;
    gap: var(--space-5);
    max-width: calc(100% - 2 * var(--space-5));
    padding: var(--space-5);
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
    animation: banner-in var(--dur-base) var(--ease-out);
  }

  .banner > :global(.icon) {
    color: var(--muted);
  }

  .error-banner > :global(.icon) {
    color: var(--danger);
  }

  .banner .body {
    flex: 1;
    min-width: 0;
  }

  .terminal-bar {
    display: flex;
    flex: none;
    align-items: center;
    justify-content: space-between;
    height: var(--h-md);
    padding: 0 var(--space-6);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: var(--surface);
    border-top: 1px solid var(--line);
    user-select: none;
  }

  .dims {
    font-variant-numeric: tabular-nums;
  }

  .actions {
    display: flex;
    align-items: center;
    gap: var(--space-1);
  }

  .actions > :global(.btn:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }

  .actions :global(.mono) {
    font-family: var(--mono);
  }

  .leave {
    margin-right: var(--space-4);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
  }

  @keyframes banner-in {
    from {
      opacity: 0;
      transform: translateY(-4px);
    }
  }

  @media (prefers-reduced-motion: reduce) {
    .banner {
      animation-name: fade-in;
    }
  }

  @keyframes fade-in {
    from {
      opacity: 0;
    }
  }
</style>
