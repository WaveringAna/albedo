<script lang="ts">
  import { uuidv7 } from './api';
  import { sessionKey, sessionTarget } from './api/transport';
  import SessionChat from './pairing/SessionChat.svelte';
  import type { Panel } from './chat/panel';
  import LiveFace from './LiveFace.svelte';
  import { homePath, place } from './ui/format';
  import { headline } from './runtime/jobs.svelte';
  import { shortcut, typing } from './ui/keys';
  import { layout } from './ui/layout.svelte';
  import { busy } from './transcript/live.svelte';
  import { prefs } from './ui/prefs.svelte';
  import { sessions } from './sessions/sessions.svelte';
  import { deleteTerminal } from './runtime/terminals.svelte';
  import ArtifactTab from './ArtifactTab.svelte';
  import ArtifactView from './views/ArtifactView.svelte';
  import BrowserView from './views/BrowserView.svelte';
  import DisplayView from './views/DisplayView.svelte';
  import PtyView from './views/PtyView.svelte';
  import DiffClient from './views/DiffClient.svelte';
  import TerminalView from './views/TerminalView.svelte';
  import ShellCommandView from './views/ShellCommandView.svelte';
  import Button from './ui/parts/Button.svelte';
  import Icon from './ui/foundation/Icon.svelte';
  import type { IconName } from './ui/foundation/icons';

  // A session opened full-screen from the rail: zen mode. The chat is the one
  // thing fully lit; the header and the composer's chips rest dim until
  // reached for. What the work makes (a page, a turn's changes, a job's
  // output, a shell) lands on a desk beside it (right of the chat unless
  // `prefs.deskLeft`), kept as quiet tabs for the sitting. Escape only hides: the desk, then the chat; a tab goes by its ×.
  let { sessionId, docked = false }: { sessionId: string; docked?: boolean } =
    $props();

  /** What each kind of desk tab shows beside its name; a shell, a command and anything else read as a terminal. */
  const glyphs: Partial<Record<Panel['kind'], IconName>> = {
    artifact: 'trace-artifact',
    display: 'eye',
    review: 'git-compare',
    browser: 'globe',
    job: 'activity',
  };
  const blocked = $derived(sessions.mesh.blocked(sessionId));
  const copy = $derived(sessions.mesh.copies.get(sessionId));
  const session = $derived(blocked ? undefined : sessions.byId.get(sessionId));

  const SHARE_KEY = 'albedo.focus.desk';
  const SHARE = { least: 0.28, most: 0.68, start: 0.5 };
  const TABS = 6;
  let share = $state(Number(localStorage.getItem(SHARE_KEY)) || SHARE.start);
  let tabs = $state<Panel[]>([]);
  let current = $state<string | null>(null);
  let shown = $state(true);
  let shell = $state<string | null>(null);
  let commands = $state<Record<string, string>>({});
  let root = $state<HTMLElement>();
  let body = $state<HTMLElement>();
  let dragging = $state(false);
  const panel = $derived(tabs.find((tab) => keyOf(tab) === current) ?? null);
  const right = $derived(!prefs.deskLeft);

  $effect(() => () => sessions.clearReading(sessionId));
  $effect(() => {
    const id = shell;
    return () => {
      if (id) deleteTerminal(id);
    };
  });

  function keyOf(tab: Panel): string {
    if (tab.kind === 'artifact') return `artifact:${tab.id}`;
    if (tab.kind === 'display') return `display:${tab.entryId}:${tab.index}`;
    if (tab.kind === 'job') return `job:${tab.job}`;
    if (tab.kind === 'command') return `command:${tab.commandId}`;
    if (tab.kind === 'review') return 'review';
    if (tab.kind === 'browser') return 'browser';
    return 'terminal';
  }

  /** Puts a tab on the desk (or brings its tab forward, refreshed) and shows it. */
  function open(next: Panel) {
    const key = keyOf(next);
    if (next.kind === 'terminal')
      shell ??= sessionKey(sessionTarget(sessionId).machine, uuidv7());
    const at = tabs.findIndex((tab) => keyOf(tab) === key);
    if (at >= 0) tabs[at] = next;
    else {
      tabs.push(next);
      // The oldest tab gives way, never the shell.
      if (tabs.length > TABS)
        tabs.splice(
          tabs.findIndex((tab) => tab.kind !== 'terminal'),
          1,
        );
    }
    current = key;
    shown = true;
  }

  function close(tab: Panel) {
    const key = keyOf(tab);
    if (tab.kind === 'terminal') shell = null;
    const at = tabs.findIndex((other) => keyOf(other) === key);
    tabs.splice(at, 1);
    const next = tabs[Math.min(at, tabs.length - 1)];
    if (current === key) current = next ? keyOf(next) : null;
  }

  function label(tab: Panel): string {
    if (tab.kind === 'artifact') return tab.title;
    if (tab.kind === 'display') return tab.title;
    if (tab.kind === 'job') return commands[tab.job] || 'job output';
    if (tab.kind === 'command')
      return commands[tab.commandId] || 'shell command';
    if (tab.kind === 'review') return 'changes';
    if (tab.kind === 'browser') return 'browser';
    return session ? place(session.workspace) : 'shell';
  }

  function grab(event: PointerEvent) {
    if (event.button !== 0 || !body) return;
    const handle = event.currentTarget as HTMLElement;
    handle.setPointerCapture(event.pointerId);
    dragging = true;
    const box = body.getBoundingClientRect();
    const move = (moved: PointerEvent) =>
      (share = clamp(
        (right ? box.right - moved.clientX : moved.clientX - box.left) /
          box.width,
      ));
    const done = () => {
      dragging = false;
      localStorage.setItem(SHARE_KEY, String(share));
      handle.removeEventListener('pointermove', move);
      handle.removeEventListener('pointerup', done);
      handle.removeEventListener('pointercancel', done);
    };
    handle.addEventListener('pointermove', move);
    handle.addEventListener('pointerup', done);
    handle.addEventListener('pointercancel', done);
  }

  function nudge(event: KeyboardEvent) {
    if (event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return;
    event.preventDefault();
    // The arrow pointing away from the desk widens it.
    const wider = (event.key === 'ArrowRight') !== right;
    share = clamp(share + (wider ? 0.04 : -0.04));
    localStorage.setItem(SHARE_KEY, String(share));
  }

  function clamp(value: number) {
    return Math.min(SHARE.most, Math.max(SHARE.least, value));
  }

  function keydown(event: KeyboardEvent) {
    if ((event.metaKey || event.ctrlKey) && event.key === '\\') {
      event.preventDefault();
      if (tabs.length) shown = !shown;
      return;
    }
    // A field, an open menu and a pane over the chat keep their Escape.
    if (
      event.key !== 'Escape' ||
      event.defaultPrevented ||
      event.metaKey ||
      event.ctrlKey ||
      event.altKey ||
      typing(event)
    )
      return;
    if (root?.querySelector('.menu.open, [role="dialog"]')) return;
    event.preventDefault();
    if (panel && shown) shown = false;
    else layout.unfocus();
  }
</script>

<svelte:window onkeydown={keydown} />

{#snippet glyph(kind: Panel['kind'])}
  <Icon name={glyphs[kind] ?? 'terminal'} size={14} />
{/snippet}

<div
  class="focus"
  class:dragging
  class:right
  class:docked
  bind:this={root}
  role={docked ? 'region' : 'dialog'}
  aria-modal={docked ? undefined : 'true'}
  aria-label={session?.name || 'session'}
>
  <header>
    <Button
      variant="ghost"
      icon="chevron-left"
      label="back to the board"
      title="back to the board (Esc)"
      onclick={() => layout.unfocus()}
    />
    <h1>{sessions.mesh.title(sessionId, copy?.name ?? session?.name)}</h1>
    {#if session}<span class="where" title={homePath(session.workspace)}>
        {place(session.workspace)}
      </span>{/if}
    <span class="spacer"></span>
    {#if session && busy(session)}<span class="face" aria-label="working">
        <LiveFace {session} />
      </span>{/if}
    {#if !blocked && tabs.length}
      <Button
        variant="ghost"
        class="desk-toggle"
        icon={right ? 'panel-right' : 'panel-left'}
        pressed={shown}
        label={shown ? 'hide the desk' : 'show the desk'}
        title="{shown ? 'hide' : 'show'} the desk ({shortcut('\\')})"
        onclick={() => (shown = !shown)}
      >
        <span class="count">{tabs.length}</span>
      </Button>
    {/if}
  </header>

  <div class="body" bind:this={body} style:--share={share}>
    {#if panel && !blocked}
      <aside
        class="desk"
        class:hidden={!shown}
        class:slim={prefs.compactBars}
        aria-label="desk"
      >
        <div class="tabs" role="tablist" aria-label="on the desk">
          {#each tabs as tab (keyOf(tab))}
            {@const key = keyOf(tab)}
            <span class="tab" class:active={key === current}>
              <button
                role="tab"
                aria-selected={key === current}
                title={label(tab)}
                onclick={() => (current = key)}
              >
                {@render glyph(tab.kind)}
                <span class="name" class:mono={tab.kind === 'job'}>
                  {label(tab)}
                </span>
              </button>
              {#if tab.kind === 'artifact' && key === current}
                <ArtifactTab artifact={tab} />
              {/if}
              <button
                class="drop"
                aria-label="close {label(tab)}"
                title="close"
                onclick={() => close(tab)}
              >
                <Icon name="x" size={12} />
              </button>
            </span>
          {/each}
        </div>
        <div class="view">
          {#if panel.kind === 'artifact'}
            {#key panel.id}<ArtifactView
                artifactId={panel.id}
                {sessionId}
                latest={panel.version}
                fill
              />{/key}
          {:else if panel.kind === 'display'}
            {#key `${panel.entryId}:${panel.index}`}<DisplayView
                {sessionId}
                entryId={panel.entryId}
                index={panel.index}
                title={panel.title}
                description={panel.description}
                detail={panel.detail}
                toolbar
              />{/key}
          {:else if panel.kind === 'job'}
            {@const job = panel.job}
            {#key job}<TerminalView
                {sessionId}
                jobId={job}
                onjob={(found) =>
                  (commands[job] = headline(found.command, found.kind))}
              />{/key}
          {:else if panel.kind === 'command'}
            {@const id = panel.commandId}
            {#key id}<ShellCommandView
                {sessionId}
                commandId={id}
                oncommand={(found) => (commands[id] = headline(found.command))}
              />{/key}
          {:else if panel.kind === 'browser'}
            {@const browser = panel}
            <div class="browser">
              <BrowserView
                {sessionId}
                browserId={browser.browserId ?? null}
                targetId={browser.targetId ?? null}
                locked={browser.locked ?? false}
                onbrowser={(browserId) => open({ ...browser, browserId })}
                onlock={(locked) => open({ ...browser, locked })}
              />
            </div>
          {:else if panel.kind === 'review'}
            {@const review = panel}
            <div class="review">
              <DiffClient
                {sessionId}
                workspace={session?.workspace ?? ''}
                turn={{ turnId: review.turnId, from: review.from }}
                scope={review.scope}
                onscope={(scope) => open({ ...review, scope })}
                jump={review.jump}
                keyOf={(path, change) => `focus:${sessionId}#${path}#${change}`}
              />
            </div>
          {/if}
          {#if shell}
            <div class="shell" class:hidden={panel.kind !== 'terminal'}>
              <PtyView
                terminalId={shell}
                cwd={session?.workspace ?? ''}
                {sessionId}
              />
            </div>
          {/if}
        </div>
      </aside>
      {#if shown}
        <!-- svelte-ignore a11y_no_noninteractive_tabindex, a11y_no_noninteractive_element_interactions (a focusable separator is the ARIA window splitter) -->
        <div
          class="splitter"
          role="separator"
          aria-orientation="vertical"
          aria-label="resize the desk"
          aria-valuemin={SHARE.least * 100}
          aria-valuemax={SHARE.most * 100}
          aria-valuenow={Math.round(share * 100)}
          tabindex="0"
          onpointerdown={grab}
          onkeydown={nudge}
          ondblclick={() => (
            (share = SHARE.start),
            localStorage.setItem(SHARE_KEY, String(share))
          )}
        ></div>
      {/if}
    {/if}
    <main>
      {#if blocked || session}
        {#key sessionId}
          <SessionChat
            {sessionId}
            {session}
            windowId="focus:{sessionId}"
            inline
            full
            onopen={open}
            onusage={(next, items) =>
              sessions.recordReading(sessionId, next, items)}
          />
        {/key}
      {:else}
        <p class="gone">
          <span aria-hidden="true">(・_・;)</span> this session is no longer on the
          daemon
        </p>
      {/if}
    </main>
  </div>
</div>

<style>
  /* One quiet surface for the whole window. */
  .focus {
    position: fixed;
    inset: 0;
    z-index: var(--z-zen);
    display: flex;
    flex-direction: column;
    background: var(--surface);
    animation: fade-in var(--dur-slow) var(--ease-out);
  }
  /* Docked: the chat fills the canvas's pane of an opened foldable, beside
     the sessions, instead of the whole screen. */
  .focus.docked {
    position: absolute;
    z-index: var(--z-docked-chat);
  }
  .focus.dragging {
    cursor: col-resize;
    user-select: none;
  }
  .focus.dragging :global(iframe) {
    pointer-events: none;
  }
  @keyframes fade-in {
    from {
      opacity: 0;
    }
  }
  /* The header rests dim and comes up when the pointer or focus reaches it. */
  .focus > header {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-4);
    height: 46px;
    padding: 0 var(--space-5) 0 var(--space-4);
    opacity: 0.5;
    transition: opacity var(--dur-slow) ease;
  }
  /* No pointer rests on a touch screen, so there the header stays lit. */
  @media (hover: none) {
    .focus > header {
      opacity: 1;
    }
  }
  .focus > header:hover,
  .focus > header:focus-within,
  .focus > header:has(:global([aria-haspopup][aria-expanded='true'])) {
    opacity: 1;
    transition-duration: var(--dur-quick);
  }
  /* The desk's toggle carries the count of its tabs. */
  header > :global(.desk-toggle) {
    --px: var(--space-3);
  }
  .count {
    font-variant-numeric: tabular-nums;
  }
  h1 {
    min-width: 0;
    margin: 0;
    overflow: hidden;
    color: var(--text);
    font-size: calc(var(--type-lg) * var(--ui-scale));
    font-weight: var(--weight-strong);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .where {
    flex: none;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .spacer {
    flex: 1;
  }
  .face {
    display: flex;
    flex: none;
    margin-right: 4px;
    color: var(--muted);
  }
  .body {
    display: flex;
    flex: 1;
    min-height: 0;
  }
  /* On the right, the desk comes after the chat. */
  .right .body {
    flex-direction: row-reverse;
  }
  /* The desk: a sheet set into the surface, inset from the window's edges. */
  .desk {
    display: flex;
    flex: none;
    flex-direction: column;
    width: calc(var(--share) * 100%);
    min-width: 320px;
    margin: 0 0 var(--space-5) var(--space-5);
    overflow: hidden;
    background: var(--well);
    border-radius: var(--r-xl);
    box-shadow: 0 0 0 1px var(--line);
    animation: desk-in var(--dur-slow) var(--ease-out);
  }
  /* Hidden, not gone: the shell and the open page live on under it. */
  .desk.hidden {
    display: none;
  }
  .right .desk {
    margin: 0 var(--space-5) var(--space-5) 0;
    --from: 12px;
  }
  @keyframes desk-in {
    from {
      opacity: 0;
      transform: translateX(var(--from, -12px));
    }
  }
  .tabs {
    display: flex;
    flex: none;
    gap: 2px;
    padding: 6px 6px 0;
    overflow-x: auto;
    scrollbar-width: none;
  }
  .tab {
    position: relative;
    display: flex;
    flex: 0 1 auto;
    align-items: center;
    min-width: 0;
    max-width: 220px;
    color: var(--muted);
    border-radius: var(--r-md) var(--r-md) 0 0;
    transition:
      color var(--dur-quick) ease,
      background-color var(--dur-quick) ease;
  }
  .tab:hover {
    color: var(--text);
  }
  .tab.active {
    color: var(--text);
    background: var(--title-bar);
  }
  .tab > button[role='tab'] {
    display: flex;
    align-items: center;
    gap: 7px;
    min-width: 0;
    height: 32px;
    padding: 0 4px 0 11px;
    color: inherit;
    font: inherit;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    background: none;
    border: 0;
    border-radius: inherit;
    cursor: pointer;
  }
  .tab > button[role='tab']:focus-visible,
  .drop:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  .tab :global(.icon) {
    color: var(--faint);
  }
  .name {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .name.mono {
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .drop {
    display: grid;
    flex: none;
    place-items: center;
    width: 20px;
    height: 20px;
    margin-right: 6px;
    padding: 0;
    color: var(--faint);
    background: none;
    border: 0;
    border-radius: var(--r-xs);
    cursor: pointer;
    opacity: 0;
    transition: opacity var(--dur-quick) ease;
  }
  .tab:hover .drop,
  .tab.active .drop,
  .drop:focus-visible {
    opacity: 1;
  }
  .drop:hover {
    color: var(--text);
    background: var(--hover);
  }
  .slim .tabs {
    padding: 2px 4px 0;
  }
  .slim .tab {
    border-radius: var(--r-sm) var(--r-sm) 0 0;
  }
  .slim .tab > button[role='tab'] {
    height: 22px;
    padding: 0 3px 0 9px;
  }
  .slim .drop {
    width: 18px;
    height: 18px;
    margin-right: 3px;
  }
  .view {
    position: relative;
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
    background: var(--title-bar);
  }
  .review,
  .browser {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
  }
  .shell {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
  }
  .shell.hidden {
    display: none;
  }
  /* The gap between desk and chat is the handle; a hairline of the accent
     shows it while pointed at or moving. */
  .splitter {
    position: relative;
    flex: none;
    width: 12px;
    margin-bottom: var(--space-5);
    cursor: col-resize;
    touch-action: none;
  }
  .splitter::after {
    position: absolute;
    inset: 0;
    width: 4px;
    height: 24px;
    margin: auto;
    background: var(--accent);
    border-radius: 2px;
    opacity: 0;
    content: '';
    transition: opacity var(--dur-quick) ease;
  }
  .splitter:hover::after,
  .dragging .splitter::after {
    opacity: 1;
  }
  .splitter:focus-visible {
    outline: none;
  }
  .splitter:focus-visible::after {
    background: var(--focus);
    opacity: 1;
  }
  main {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-width: 360px;
    min-height: 0;
  }
  /* Beside the desk the chat keeps a little more air at the window's edge. */
  .desk ~ main {
    padding-right: 8px;
  }
  .right .desk ~ main {
    padding: 0 0 0 8px;
  }
  .gone {
    margin: 20px;
    color: var(--muted);
  }
  @media (prefers-reduced-motion: reduce) {
    .focus,
    .desk {
      animation: none;
    }
  }
</style>
