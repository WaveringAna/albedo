<script lang="ts">
  import { untrack } from 'svelte';
  import { devicePixelRatio } from 'svelte/reactivity/window';
  import { frameUrl, type ArtifactDetail } from '../api';
  import { apiHome, sessionTarget } from '../api/transport';
  import {
    FRAME_SANDBOX,
    FRAME_SHELL,
    frameHost,
    frameRoot,
  } from '../artifact-frame';
  import { paired } from '../pairing/mode';
  import { mesh } from '../pairing/mesh.svelte';
  import { artifacts, PageHost, pageHosts } from '../runtime/artifacts.svelte';
  import { prefs } from '../ui/prefs.svelte';
  import { tying } from '../runtime/tie.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';

  // One version of an artifact's page, live: the body of an artifact window
  // on the canvas and of the artifact that opens inside a chat on a phone.
  // The page runs sandboxed in a frame of its own (extensions/artifacts/README.md);
  // this answers its bridge, holds what the loop guard holds, and shows what
  // broke in it. `version` pins one version; null follows the newest, which
  // `latest` says is at least that. `windowId` is the canvas window it
  // fills, which notes tie into. `fill` is off the canvas at full size: the
  // full-screen chat's panel.
  let {
    windowId,
    artifactId,
    sessionId,
    standalone,
    zoom = 1,
    latest = 0,
    version = null,
    reloads = 0,
    inline = false,
    fill = false,
    onfailures,
  }: {
    windowId?: string;
    artifactId: string;
    sessionId?: string;
    standalone?: ArtifactDetail;
    zoom?: number;
    latest?: number;
    version?: number | null;
    /** Counts the reader's reloads; each one loads the page again. */
    reloads?: number;
    inline?: boolean;
    fill?: boolean;
    onfailures?: (failures: string[]) => void;
  } = $props();

  /** How far, as a share, the page's zoom may lag the canvas's mid-zoom. */
  const DRIFT = 0.1;
  /** How long the canvas holds still before the page takes its zoom exactly. */
  const SETTLE = 40;

  let frame = $state<HTMLIFrameElement>();
  let loaded = $state(false);
  let asked = $state(false);

  const target = $derived(sessionTarget(artifactId));
  const shell = $derived(paired || !!target.machine);
  // A saved board can open before the browser discovers its peers.
  const available = $derived(
    sessionId !== undefined &&
      target.machine === sessionTarget(sessionId).machine &&
      (!target.machine || mesh.peers.has(target.machine)),
  );
  const detail = $derived(
    standalone ?? (available ? artifacts.get(artifactId) : undefined),
  );
  const source = $derived(detail && { id: target.id, key: detail.key });
  const problem = $derived(
    available ? artifacts.problem(artifactId) : 'machine unavailable',
  );
  const shown = $derived(version ?? detail?.version ?? null);
  const entry = $derived(
    detail?.history.find((item) => item.version === shown)?.entry ??
      detail?.entry ??
      'index.html',
  );
  const url = $derived(source && shown ? frameUrl(source, shown, entry) : null);
  // A followed link replaces the entry only until the next version or reload.
  let page = $derived.by(() => {
    artifactId;
    reloads;
    return url;
  });
  const root = $derived(source ? frameRoot(source) : null);
  /**
   * What answers the frame now mounted. It serves only the document this
   * view loaded there, which carries a one-use token in its address, and
   * stops when another document takes its place (artifact-frame.ts).
   */
  let mounted: ReturnType<typeof frameHost> | null = null;

  /** Loads the static document into a frame made for a new page or reload. */
  function loadShell(node: HTMLIFrameElement) {
    if (!root || !page) return;
    const bytes = crypto.getRandomValues(new Uint8Array(16));
    const token = Array.from(bytes, (byte) =>
      byte.toString(16).padStart(2, '0'),
    ).join('');
    const host = frameHost(target.machine, root, page, token, {
      onstart: started,
      onopen: (path) => (page = path),
    });
    mounted = host;
    node.src = `${FRAME_SHELL}#${token}`;
    // The frame is gone: its reads stop.
    return () => {
      host.stop();
      if (mounted === host) mounted = null;
    };
  }
  // The page's messages go to the session that made it, while it lives.
  const session = $derived(
    detail && !detail.session_deleted ? detail.session_id : null,
  );

  const host = new PageHost(
    () => frame,
    () => ({
      title: detail?.title ?? 'artifact',
      version: shown ?? 1,
      session,
      theme: prefs.resolved,
    }),
  );

  $effect(() => {
    if (!available) return;
    artifacts.want(artifactId, latest);
    if (target.machine) {
      // A restored board can ask before the peer authenticates.
      return apiHome(target.machine).onApiReconnect(() =>
        artifacts.want(artifactId, latest),
      );
    }
  });

  $effect(() => {
    onfailures?.(host.failures);
  });

  $effect(() => {
    if (!windowId) return;
    pageHosts.set(windowId, host);
    return () => {
      if (pageHosts.get(windowId) === host) pageHosts.delete(windowId);
    };
  });

  $effect(() => {
    const receive = (event: MessageEvent) => {
      if (frame && event.source === frame.contentWindow)
        mounted?.receive(event);
      host.receive(event);
    };
    window.addEventListener('message', receive);
    return () => {
      window.removeEventListener('message', receive);
      mounted?.stop();
    };
  });

  // The page follows the client's colours: when the theme or palette changes,
  // after the client's own variables have.
  $effect(() => {
    prefs.resolved;
    JSON.stringify(prefs.palettes[prefs.resolved]);
    JSON.stringify(prefs.fonts);
    const frameId = requestAnimationFrame(() =>
      host.notify('ui/notifications/host-context-changed', host.context()),
    );
    return () => cancelAnimationFrame(frameId);
  });

  // A new version, or a reload, is a new page to wait for.
  $effect(() => {
    page;
    reloads;
    loaded = false;
    asked = false;
  });

  $effect(() => {
    if (available && reloads) artifacts.read(artifactId);
  });

  function started() {
    loaded = true;
    host.reset();
  }

  /** Asks the agent to look at what failed, with the page's own words. */
  async function askToFix() {
    if (!session || !detail || !shown) return;
    asked = true;
    const list = host.failures.map((failure) => `- ${failure}`).join('\n');
    await host
      .say(
        `The page failed:\n${list}\n\nartifacts.errors("${target.id}") has the details.`,
      )
      .catch(() => (asked = false));
  }

  // Too small to use, the canvas is being moved, or a note's tie is drawn
  // over it: the page lets the pointer through, so the drag carries on over
  // it (the tie asks the page what it is over instead).
  // Give dense screens more room without making tiny pages interactive:
  // 60% at 1x, 45% at 2x, 40% at 3x, approaching a 30% floor.
  // Clamp the ratio so browser zoom below 100% never raises the old cutoff.
  const readable = $derived(
    0.3 + 0.3 / Math.max(1, devicePixelRatio.current ?? 1),
  );
  const resting = $derived(
    (zoom < readable && !inline && !fill) || !!tying.note,
  );
  const height = $derived(
    inline && host.height
      ? Math.min(Math.max(host.height, 160), window.innerHeight * 0.7)
      : null,
  );

  // On the canvas the page is zoomed, not scaled: the frame takes the
  // canvas's zoom as CSS zoom, which draws the page at that resolution, and
  // undoes the canvas's scale, so no scaled picture of it reaches the
  // screen. Chrome draws a scaled frame from another process blurry while
  // it scrolls. Each zoom change draws the page again, so mid-zoom the
  // frame catches up only once it is a tenth off, and settles on the
  // canvas's zoom once that holds still; until then the page is scaled.
  let drawn = $state(untrack(() => zoom));
  let across = $state(0);
  let down = $state(0);
  $effect(() => {
    const next = zoom;
    if (Math.abs(next / untrack(() => drawn) - 1) > DRIFT) drawn = next;
    const timer = setTimeout(() => (drawn = next), SETTLE);
    return () => clearTimeout(timer);
  });
</script>

<div class="artifact" class:inline>
  {#if page}
    <div class="page" bind:clientWidth={across} bind:clientHeight={down}>
      {#key `${artifactId}#${page}#${reloads}`}
        <iframe
          bind:this={frame}
          src={shell ? undefined : page}
          {@attach shell ? loadShell : undefined}
          title={detail?.title}
          sandbox={FRAME_SANDBOX}
          allow="fullscreen; clipboard-write"
          referrerpolicy="no-referrer"
          class:resting
          class:loaded
          class:zoomed={!inline}
          style:width={inline ? null : `${across}px`}
          style:height={inline ? (height ? `${height}px` : null) : `${down}px`}
          style:zoom={inline ? null : drawn}
          style:transform={inline ? null : `scale(${1 / drawn})`}
          onload={shell ? undefined : started}
        ></iframe>
      {/key}
    </div>
    {#if !loaded}<p class="state">
        <span aria-hidden="true">(・ω・)ﾉ</span> opening the page…
      </p>{/if}
  {:else if problem}
    <p class="state"><span aria-hidden="true">(・_・;)</span> {problem}</p>
  {:else}
    <p class="state">
      <span aria-hidden="true">(・ω・)ﾉ</span> opening the page…
    </p>
  {/if}

  {#if host.failures.length}
    <aside class="failures" aria-live="polite">
      <Icon name="circle-alert" />
      <span class="what" title={host.failures.join('\n')}>
        {host.failures.at(-1)}{#if host.failures.length > 1}<span class="more">
            and {host.failures.length - 1} more
          </span>{/if}
      </span>
      {#if session}<Button size="sm" onclick={askToFix} disabled={asked}>
          {asked ? 'asked' : 'ask albedo to fix it'}
        </Button>{/if}
    </aside>
  {/if}

  {#if host.held.length}
    <aside class="held" aria-live="polite">
      <Icon name="message-square" />
      <span class="what" title={host.held.join('\n\n')}>
        this page wants to send {host.held.length === 1
          ? 'a message'
          : `${host.held.length} messages`} by itself
      </span>
      <Button variant="ghost" size="sm" onclick={() => host.discard()}>
        discard
      </Button>
      <Button variant="primary" size="sm" onclick={() => host.release()}>
        send {host.held.length === 1 ? 'it' : 'them'}
      </Button>
    </aside>
  {/if}
</div>

<style>
  .artifact {
    position: relative;
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
    background: var(--well);
  }
  iframe {
    flex: 1;
    width: 100%;
    min-height: 0;
    border: 0;
    background: var(--surface);
    opacity: 0;
    transition: opacity var(--dur-base) ease;
  }
  iframe.loaded {
    opacity: 1;
  }
  .page {
    position: relative;
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
  }
  .inline .page {
    flex: none;
  }
  .inline iframe {
    flex: none;
    height: 320px;
  }
  iframe.zoomed {
    position: absolute;
    top: 0;
    left: 0;
    flex: none;
    transform-origin: 0 0;
  }
  iframe.resting,
  :global(.canvas:is(.hand, .panning, .carrying, .alt, .resizing)) iframe,
  :global(.svelte-flow:has(.svelte-flow__node.dragging)) iframe {
    /* D3 listens in the parent window: an iframe must not swallow a resize's
       mousemove or mouseup, even when it belongs to a different window. */
    pointer-events: none;
  }
  .state {
    position: absolute;
    inset: 0;
    display: grid;
    place-content: center;
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    pointer-events: none;
  }
  /* What the page did that needs a word, as an alert along the window's foot. */
  aside {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-5);
    margin: var(--space-4);
    padding: var(--space-3) var(--space-5);
    min-height: 44px;
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: var(--field);
    border-radius: var(--r-lg);
  }
  aside > :global(.icon) {
    color: var(--muted);
  }
  aside.failures {
    background: var(--danger-soft);
  }
  aside.failures > :global(.icon) {
    color: var(--danger);
  }
  .what {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .more {
    color: var(--muted);
  }
  aside > :global(.btn[data-variant='ghost']) {
    margin-inline-end: calc(-1 * var(--space-2));
  }
</style>
