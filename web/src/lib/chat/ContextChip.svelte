<script lang="ts">
  import { sessionTarget } from '../api/transport';
  import { sessions } from '../sessions/sessions.svelte';
  import { untrack } from 'svelte';
  import { SvelteMap } from 'svelte/reactivity';
  import {
    ApiError,
    compactSession,
    configureSession,
    getContextSummary,
    listCompactionExtensions,
    reloadSession,
    type Session,
  } from '../api';
  import type { components } from '../api.gen';
  import {
    cachedNow,
    cacheExpiryAt,
    computeSegments,
    contextTokens,
    costBasis,
    formatCharge,
    formatCountdown,
    isCacheWarm,
    nextFade,
    share,
    shortCount,
    sizeParts,
    stale,
    type ContextSummary,
    type HistoryEntry,
    type SegmentKey,
    type Usage,
  } from '../transcript/context';
  import { busy } from '../transcript/live.svelte';
  import { dismissal, fit, keepFocus } from '../ui/popover';
  import Menu from '../Menu.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
  import InputGroup from '../ui/parts/InputGroup.svelte';
  import { shownModelFor } from '../sessions/model-choice-state.svelte';
  import { sessionLiveOutput } from './live-output.svelte';
  import {
    sessionLiveOutputChoices,
    uiSettingsFor,
    type LiveOutput,
  } from '../settings/ui-settings.svelte';

  // Per-session compaction queue shared across docked and undocked context chips,
  // so changes made while the session is busy apply as soon as the turn finishes.
  type SessionCompactionQueue = {
    etag?: string;
    strategy?: string;
    notes?: boolean;
    window?: number | null;
    compact: boolean;
    inflight: boolean;
    lastState: 'idle' | 'compacted' | 'unchanged' | 'failed';
    error: string;
    timer?: ReturnType<typeof setTimeout>;
  };
  const queues = new SvelteMap<string, SessionCompactionQueue>();

  function queueFor(sessionId: string): SessionCompactionQueue {
    let q = queues.get(sessionId);
    if (!q) {
      q = { compact: false, inflight: false, lastState: 'idle', error: '' };
      queues.set(sessionId, q);
    }
    return q;
  }

  function patchQueue(
    sessionId: string,
    patch: Partial<SessionCompactionQueue>,
  ) {
    queues.set(sessionId, { ...queueFor(sessionId), ...patch });
  }

  // The session's context fill in its own pill: a multi-segment ring and the
  // share of the window the context fills. Clicking opens the context meter
  // and compaction controls; on the canvas the chip can be torn off into a
  // compact window of its own.
  let {
    session,
    usage = null,
    entries = [],
    down = false,
    inline = false,
  }: {
    session: Session;
    usage?: Usage | null;
    entries?: HistoryEntry[];
    /** Opens the popover below the chip (window title bar, phone top bar) rather than above it. */
    down?: boolean;
    /** In the undocked context window's body: renders the interactive context meter directly. */
    inline?: boolean;
  } = $props();

  const DEFAULT_STRATEGIES = [
    'rolling',
    'coding-lcm',
    'persistent-agent',
    'snapcompact',
  ];

  let open = $state(false);
  let hoveredSeg = $state<SegmentKey | null>(null);
  let picker = $state<HTMLElement>();

  const sessionId = $derived(session.id);
  const shown = $derived(!inline && open);
  const shownModel = $derived(shownModelFor(session));
  const working = $derived(busy(session));
  const queue = $derived<SessionCompactionQueue>(
    queues.get(sessionId) ?? {
      compact: false,
      inflight: false,
      lastState: 'idle',
      error: '',
    },
  );

  // Context fill, prepared sections summary, and cache fade.
  let windowInfo = $state<{
    etag?: string;
    read: ContextSummary['window'];
  } | null>(null);
  let summary = $state<ContextSummary | null>(null);
  let strategies = $state<string[]>([]);
  let chosenStrategy = $state<string | null>(null);
  let strategyETag = $state<string>();
  let savedNotes = $state<boolean | null>(null);
  let strategyOpen = $state(false);
  let strategyHost = $state<HTMLElement>();
  let windowDraft = $state('');
  let editingWindow = $state(false);
  let windowDraftETag: string | undefined;
  let now = $state(Date.now());
  let liveOpen = $state(false);
  let liveHost = $state<HTMLElement>();

  let prevSessionId = untrack(() => session.id);
  $effect(() => {
    const sid = sessionId;
    if (sid === prevSessionId) return;
    prevSessionId = sid;
    untrack(() => {
      open = false;
      hoveredSeg = null;
      strategyOpen = false;
      liveOpen = false;
      chosenStrategy = null;
      savedNotes = null;
      strategyETag = undefined;
      strategies = [];
      summary = null;
      windowInfo = null;
      contextKey = null;
      editingWindow = false;
      windowDraft = '';
    });
  });

  // Fetch the prepared context and its window once per (session, model,
  // configuration) once a turn has run (`usage?.model`), rather than on every
  // tool step (`observed_at`), because `/sessions/{id}/context` renders the
  // history section on the daemon.
  let contextKey: string | null = null;
  function refreshContext(signal?: AbortSignal) {
    const etag = session.configuration_etag;
    const id = session.id;
    const key = `${id}:${usage?.model ?? shownModel ?? ''}:${etag}`;
    getContextSummary(id, signal)
      .then((read) => {
        if (signal?.aborted || session.id !== id) return;
        summary = read;
        contextKey = key;
        windowInfo = { etag, read: read.window };
        if (!editingWindow && queue.window === undefined) {
          windowDraft =
            read.window.source === 'session' && read.window.context_window
              ? shortCount(read.window.context_window)
              : '';
        }
      })
      .catch(() => {});
  }

  const usedModel = $derived(usage?.model);
  const config = $derived(session.configuration_etag);
  $effect(() => {
    if (!usedModel && !shown && !inline) return;
    void working;
    const key = `${sessionId}:${usedModel ?? shownModel ?? ''}:${config}`;
    if (contextKey === key && untrack(() => summary?.state) === 'ready') return;
    const controller = new AbortController();
    untrack(() => refreshContext(controller.signal));
    return () => controller.abort();
  });

  $effect(() => {
    const sid = sessionId;
    if (!shown && !inline) return;
    const controller = new AbortController();
    const observed = session.configuration_etag;
    listCompactionExtensions(sid, controller.signal)
      .then((items) => {
        if (controller.signal.aborted || !items.length) return;
        strategyETag = observed;
        strategies = items
          .filter((c) => c.extension?.plugins.includes('compaction'))
          .map((c) => c.id);
        const notes = items.find((c) => c.id === 'notes');
        savedNotes = notes?.effective_enabled ?? null;
        const enabled = items.find(
          (c) => strategies.includes(c.id) && c.effective_enabled,
        );
        if (enabled && !chosenStrategy) chosenStrategy = enabled.id;
      })
      .catch(() => {});
    return () => controller.abort();
  });

  $effect(() => {
    const sid = sessionId;
    const isBusy = working;
    const current = queues.get(sid);
    if (isBusy || !current || current.inflight) return;
    if (
      current.window === undefined &&
      current.strategy === undefined &&
      current.notes === undefined &&
      !current.compact
    )
      return;
    untrack(() => {
      void flushQueue(sid);
    });
  });

  async function flushQueue(sid: string) {
    const current = queueFor(sid);
    if (current.inflight) return;
    let etag = current.etag ?? '';
    const nextWindow = current.window;
    const nextStrategy = current.strategy;
    const nextNotes = current.notes;
    const shouldCompact = current.compact;
    if (
      nextWindow === undefined &&
      nextStrategy === undefined &&
      nextNotes === undefined &&
      !shouldCompact
    )
      return;

    clearTimeout(current.timer);
    patchQueue(sid, { inflight: true, error: '', lastState: 'idle' });

    try {
      if (nextWindow !== undefined) {
        const saved = await configureSession(
          sid,
          { context_window: nextWindow },
          etag,
        );
        sessions.applyConfiguration(saved);
        // The strategy menu can already be open. Advance only the revision
        // our own window edit replaced, not an unrelated stale observation.
        if (sid === session.id && strategyETag === etag)
          strategyETag = saved.etag;
        etag = saved.etag;
        patchQueue(sid, { etag, window: undefined });
      }
      const extensions: Record<string, boolean> = {};
      if (nextNotes !== undefined) extensions.notes = nextNotes;
      if (!shouldCompact && nextStrategy !== undefined)
        extensions[nextStrategy] = true;
      if (Object.keys(extensions).length) {
        const saved = await configureSession(
          sid,
          { selection: { extensions } },
          etag,
        );
        sessions.applyConfiguration(saved);
        if (sid === session.id && windowInfo?.etag === etag)
          windowInfo = { ...windowInfo, etag: saved.etag };
        const reloaded = await reloadSession(sid, 'session');
        if (reloaded.session?.state === 'failed') {
          throw new Error(
            reloaded.session.failure?.detail ??
              'failed to reload session extensions',
          );
        }
        if (sid === session.id && nextNotes !== undefined)
          savedNotes = nextNotes;
        patchQueue(sid, {
          notes: undefined,
          ...(!shouldCompact ? { strategy: undefined } : {}),
        });
      }
      if (shouldCompact) {
        const targetStrategy =
          nextStrategy ??
          (sid === session.id
            ? (chosenStrategy ?? effectiveStrategy ?? undefined)
            : undefined);
        const res = await compactSession(sid, targetStrategy);
        if (res.effective_strategy && sid === session.id)
          chosenStrategy = res.effective_strategy;
        const finishState =
          res.state === 'compacted'
            ? 'compacted'
            : res.state === 'unchanged'
              ? 'unchanged'
              : 'failed';
        const errorMsg =
          res.state === 'failed'
            ? (res.failure?.detail ?? 'compaction failed')
            : '';
        const timer = setTimeout(
          () => patchQueue(sid, { lastState: 'idle' }),
          2400,
        );
        patchQueue(sid, {
          strategy: undefined,
          compact: false,
          inflight: false,
          lastState: finishState,
          error: errorMsg,
          timer,
        });
      } else {
        patchQueue(sid, { inflight: false });
      }
      if (sid === session.id) {
        refreshContext();
      }
    } catch (error) {
      if (error instanceof ApiError && error.code === 'session_busy') {
        // Stay queued for the next idle transition.
        patchQueue(sid, { inflight: false });
        return;
      }
      const message = (error as Error).message ?? String(error);
      const timer = setTimeout(
        () => patchQueue(sid, { lastState: 'idle' }),
        2400,
      );
      patchQueue(sid, {
        window: undefined,
        strategy: undefined,
        notes: undefined,
        compact: false,
        inflight: false,
        lastState: shouldCompact ? 'failed' : 'idle',
        error: message,
        timer,
      });
      if (
        sid === session.id &&
        !(error instanceof ApiError && error.status === 412)
      ) {
        refreshContext();
      }
    }
  }

  // The session's own live output choice, read again whenever its
  // configuration changes elsewhere (another client, /live-output).
  const live = $derived(sessionLiveOutput.get(sessionId));
  const uiSettings = $derived(uiSettingsFor(sessionTarget(sessionId).machine));
  const liveChoices = $derived(sessionLiveOutputChoices(uiSettings.liveOutput));
  const liveChoice = $derived(
    liveChoices.find((choice) => choice.value === (live?.choice ?? null)) ??
      liveChoices[0],
  );
  $effect(() => {
    const sid = sessionId;
    const etag = session.configuration_etag;
    if (!shown && !inline) return;
    if (untrack(() => sessionLiveOutput.get(sid)?.etag) === etag) return;
    const controller = new AbortController();
    void sessionLiveOutput.read(sid, controller.signal);
    return () => controller.abort();
  });

  function pickLiveOutput(value: LiveOutput | null) {
    liveOpen = false;
    void sessionLiveOutput.choose(sessionId, value);
  }

  $effect(() => {
    if (!usage) return;
    const at = nextFade(usage, now);
    if (at === null) return;
    const timer = setTimeout(
      () => (now = Date.now()),
      Math.min(at - Date.now() + 50, 2 ** 31 - 1),
    );
    return () => clearTimeout(timer);
  });

  // While the popover or undocked context window is shown and the cache is counting down, tick every second.
  $effect(() => {
    if ((!shown && !inline) || !usage) return;
    const expiry = cacheExpiryAt(usage);
    if (expiry === null || expiry <= now) return;
    const interval = setInterval(() => (now = Date.now()), 1000);
    return () => clearInterval(interval);
  });

  const unknown = $derived(usage !== null && stale(usage, shownModel));
  const tokens = $derived(usage && !unknown ? contextTokens(usage) : null);
  const size = $derived.by(() => {
    if (queue.window !== undefined) {
      return queue.window ?? windowInfo?.read.model_context_tokens ?? null;
    }
    return windowInfo?.read.effective_context_tokens ?? null;
  });
  const percent = $derived(
    tokens !== null && size ? share(tokens, size) : null,
  );
  // When no call measured the context, as after a compaction, the counts are a
  // strategy's size and say how much of them is estimated. Otherwise the
  // summary's size describes the request prepared next.
  const sizeNote = $derived.by(() => {
    const own = usage && !unknown ? (usage.size ?? null) : null;
    const prepared =
      summary?.state === 'ready' ? (summary.compaction.size ?? null) : null;
    const size = own ?? prepared;
    if (!size) return null;
    return {
      label: own ? 'sized' : 'prepared',
      tokens: size.tokens,
      parts: sizeParts(size),
      estimated: size.estimated !== null,
    };
  });
  const cached = $derived(usage && !unknown ? cachedNow(usage, now) : null);
  const warm = $derived(usage && !unknown ? isCacheWarm(usage, now) : false);
  const expiryAt = $derived(usage && !unknown ? cacheExpiryAt(usage) : null);

  const ttlBadgeText = $derived.by(() => {
    if (!usage || unknown) return null;
    // The bar beside the badge shows the cache share, and the tint shows that
    // the cache is warm. The badge shows only how long the cache lasts. The dot
    // and the number then leave room for the amount at any ui scale.
    if (warm) {
      if (expiryAt !== null && expiryAt > now) {
        return `● ${formatCountdown(expiryAt, now)}`;
      }
      if (cached !== null && cached > 0) {
        return `● ${shortCount(cached)}`;
      }
      return '● warm';
    }
    if (usage.cache_fade.length > 0 || usage.cached_prompt_tokens !== null) {
      return 'expired';
    }
    return null;
  });

  // The dot and the tint already show that the cache is warm. This title gives
  // the full meaning of the badge.
  const ttlBadgeTitle = $derived(
    warm ? 'cache warm: how long the provider holds it' : 'cache expired',
  );

  // Where the active strategy compacts, as its own trigger decides it.
  const compactAtTokens = $derived(summary?.compaction?.trigger_tokens ?? null);
  const compactPct = $derived(
    compactAtTokens !== null && size
      ? Math.max(0, Math.min(100, (compactAtTokens / size) * 100))
      : null,
  );
  const untilCompactTokens = $derived(
    tokens !== null && compactAtTokens !== null
      ? Math.max(0, compactAtTokens - tokens)
      : null,
  );

  const segments = $derived(
    tokens !== null && tokens > 0
      ? computeSegments(tokens, summary, entries)
      : [],
  );
  const activeSeg = $derived(
    hoveredSeg ? (segments.find((s) => s.key === hoveredSeg) ?? null) : null,
  );

  const strategyPending = $derived(
    queue.inflight ||
      !strategyETag ||
      strategyETag !== session.configuration_etag,
  );
  const strategyOptions = $derived(
    strategies.length ? strategies : DEFAULT_STRATEGIES,
  );
  const effectiveStrategy = $derived.by(() => {
    const ext = (session as Partial<components['schemas']['Session']>)
      .effective_selection?.extensions;
    if (!ext) return null;
    return strategyOptions.find((id) => ext[id]) ?? null;
  });
  const activeStrategy = $derived(
    queue.strategy ??
      chosenStrategy ??
      effectiveStrategy ??
      summary?.compaction?.strategy ??
      'rolling',
  );
  const notesEnabled = $derived(queue.notes ?? savedNotes ?? false);
  const customWindow = $derived(
    queue.window !== undefined
      ? queue.window !== null
      : windowInfo?.read.source === 'session' &&
          windowInfo.read.context_window !== null,
  );
  const defaultPlaceholder = $derived(
    windowInfo?.read.model_context_tokens
      ? shortCount(windowInfo.read.model_context_tokens)
      : size
        ? shortCount(size)
        : 'default',
  );
  const isCompacting = $derived(
    (queue.inflight && queue.compact) || session.status?.phase === 'compacting',
  );
  const stubView = $derived.by(() => {
    if (isCompacting) {
      const progress = session.status?.compaction;
      let sub = 'compacting';
      if (progress) {
        if (
          progress.total !== null &&
          (progress.stage === 'summarizing' || progress.total > 1)
        )
          sub = `${progress.completed}/${progress.total}`;
        else if (progress.completed > 0) sub = `${progress.completed} done`;
        else if (progress.stage === 'pre_compact_hook' && progress.asking)
          sub = progress.hook ? `asking · ${progress.hook}` : 'asking';
        else if (progress.stage === 'pre_compact_hook')
          sub = progress.hook ? `pre-hook · ${progress.hook}` : 'pre-hooks';
        else if (progress.stage === 'post_compact_hook')
          sub = progress.hook ? `post-hook · ${progress.hook}` : 'post-hooks';
        else if ((progress.active ?? 0) > 0) sub = `${progress.active} active`;
        else sub = progress.stage;
      }
      return { state: 'compacting', top: '(>_<)', sub };
    }
    if (queue.compact)
      return { state: 'queued', top: '( · ω · )', sub: 'queued' };
    if (queue.lastState === 'compacted')
      return { state: 'compacted', top: '✓', sub: 'compacted' };
    if (queue.lastState === 'unchanged')
      return { state: 'unchanged', top: '—', sub: 'unchanged' };
    if (queue.lastState === 'failed')
      return { state: 'failed', top: '!', sub: 'failed' };
    return { state: 'idle', top: '✂', sub: 'compact' };
  });

  // The total cost of every call that the session made, and the statement that
  // it belongs to. The figure for one call stays in the ledger and is never
  // shown. The total is not a measurement of this model, so it can show when the
  // model has no measurement.
  const charge = $derived(
    usage?.spent == null ? null : formatCharge(usage.spent.usd),
  );
  const chargeTitle = $derived(
    usage?.spent == null
      ? ''
      : (costBasis[usage.spent.basis] ?? 'total cost of this session'),
  );
  // The amount belongs to the session, so it shows beside the context even when
  // the model has no measurement.
  const contextLine = $derived(
    !usage && charge === null
      ? null
      : (percent === null
          ? tokens === null
            ? 'context unknown'
            : `${shortCount(tokens)} tokens in context`
          : `${shortCount(tokens!)} of ${shortCount(size!)} tokens${cached === null ? '' : ` · ${shortCount(cached)} cached`}`) +
          (charge === null ? '' : ` · ${charge}`),
  );
  const RING = 2 * Math.PI * 5;

  const ringArcs = $derived.by(() => {
    if (tokens === null || !size || size <= 0 || !segments.length) return [];
    let offset = 0;
    return segments.map((seg) => {
      const len = RING * Math.min(1, seg.tokens / size);
      const arc = {
        key: seg.key,
        len,
        offset,
        color: warm ? seg.color : 'var(--faint)',
      };
      offset += len;
      return arc;
    });
  });

  function toggle() {
    now = Date.now();
    open = !open;
    if (!open) {
      hoveredSeg = null;
      strategyOpen = false;
      liveOpen = false;
    }
  }

  function parseWindowTokens(raw: string): number | null | undefined {
    const cleaned = raw
      .trim()
      .toLowerCase()
      .replace(/[,_\s]/g, '');
    if (
      !cleaned ||
      cleaned === 'default' ||
      cleaned === 'reset' ||
      cleaned === 'off'
    )
      return null;
    const match = cleaned.match(/^(\d+(?:\.\d+)?)(k|m)?$/);
    if (!match) return undefined;
    const mult = match[2] === 'm' ? 1_000_000 : match[2] === 'k' ? 1_000 : 1;
    const value = Math.round(Number(match[1]) * mult);
    return value > 0 && value <= 100_000_000 ? value : undefined;
  }

  function queuedValidator(observed?: string) {
    const pending = queueFor(session.id);
    return pending.window !== undefined ||
      pending.strategy !== undefined ||
      pending.notes !== undefined
      ? pending.etag
      : observed;
  }

  function applyWindow(raw: string, observed = windowInfo?.etag) {
    editingWindow = false;
    const parsed = parseWindowTokens(raw);
    const current =
      queue.window !== undefined
        ? queue.window
        : windowInfo?.read.source === 'session'
          ? (windowInfo.read.context_window ?? null)
          : null;
    if (parsed === undefined) {
      windowDraft = current ? shortCount(current) : '';
      return;
    }
    windowDraft = parsed ? shortCount(parsed) : '';
    if (parsed === current && queue.window === undefined) return;
    patchQueue(session.id, {
      etag: queuedValidator(observed),
      window: parsed,
      error: '',
    });
    if (!working) void flushQueue(session.id);
  }

  function pickStrategy(id: string) {
    strategyOpen = false;
    if (id === activeStrategy && queue.strategy === undefined) return;
    chosenStrategy = id;
    patchQueue(session.id, {
      etag: queuedValidator(strategyETag),
      strategy: id,
      error: '',
    });
    if (!working) void flushQueue(session.id);
  }

  function toggleNotes() {
    patchQueue(session.id, {
      etag: queuedValidator(strategyETag),
      notes: !notesEnabled,
      error: '',
    });
    if (!working) void flushQueue(session.id);
  }

  function runCompact() {
    if (isCompacting) return;
    if (queue.compact) {
      // Clicking again while queued cancels the queued compaction.
      patchQueue(session.id, { compact: false });
      return;
    }
    clearTimeout(queue.timer);
    patchQueue(session.id, { compact: true, lastState: 'idle', error: '' });
    if (!working) void flushQueue(session.id);
  }

  $effect.pre(() => {
    if (open) return keepFocus();
  });

  $effect(() => {
    if (!shown) return;
    return dismissal(
      (target) => !!picker?.contains(target),
      () => {
        open = false;
        hoveredSeg = null;
        strategyOpen = false;
        liveOpen = false;
      },
    );
  });
</script>

{#snippet meterContent()}
  {#if percent !== null && size !== null && tokens !== null && segments.length > 0}
    {@const windowShare = Math.min(1, tokens / size)}
    <div class="m2-head">
      <span class="fill">
        <strong>{usage?.size?.estimated ? '~' : ''}{shortCount(tokens)}</strong>
        / {shortCount(size)} ({percent}%)
      </span>
      <span class="stats">
        {#if charge}
          <span class="cost" title={chargeTitle}>{charge}</span>
        {/if}
        {#if ttlBadgeText}
          <span class="ttl-badge" class:warm title={ttlBadgeTitle}>
            {ttlBadgeText}
          </span>
        {/if}
      </span>
    </div>
    <div class="m2-bar-wrap">
      <div
        class="m2-track"
        class:has-hover={activeSeg !== null}
        role="presentation"
        onpointerenter={(e) => {
          if (e.pointerType === 'mouse' && !hoveredSeg && segments.length > 0)
            hoveredSeg = segments[0].key;
        }}
        onpointerleave={(e) => {
          if (e.pointerType === 'mouse') hoveredSeg = null;
        }}
      >
        {#each segments as seg (seg.key)}
          {@const widthPct = activeSeg
            ? seg.perceptualPct
            : seg.perceptualPct * windowShare}
          <div
            class="seg"
            class:active={activeSeg?.key === seg.key}
            style:width="{widthPct}%"
            style:background={seg.color}
            role="presentation"
            onpointerenter={(e) => {
              if (e.pointerType === 'mouse') hoveredSeg = seg.key;
            }}
            onpointerup={(e) => {
              hoveredSeg =
                e.pointerType === 'mouse'
                  ? seg.key
                  : hoveredSeg === seg.key
                    ? null
                    : seg.key;
            }}
          ></div>
        {/each}
        {#if compactPct !== null}
          <div class="compact-zone" style:width="{100 - compactPct}%"></div>
        {/if}
      </div>
      <span
        class="m2-status"
        style:color={activeSeg ? activeSeg.color : 'var(--muted)'}
        style:font-weight={activeSeg ? '600' : '400'}
      >
        {#if activeSeg}
          {activeSeg.label} · {shortCount(activeSeg.tokens)} ({Math.round(
            (activeSeg.tokens / tokens) * 100,
          ) || '<1'}%)
        {:else if untilCompactTokens !== null}
          {shortCount(untilCompactTokens)} until compaction
        {/if}
      </span>
      {#if compactAtTokens !== null && compactPct !== null}
        <span
          class="compact-lbl"
          class:hidden={activeSeg !== null}
          style:left="{compactPct}%"
        >
          {shortCount(compactAtTokens)}
        </span>
      {/if}
    </div>
  {:else if contextLine}
    <span class="context-line">{contextLine}</span>
  {:else}
    <span class="context-line muted">no context usage yet</span>
  {/if}
  {#if sizeNote && sizeNote.parts.length}
    <div
      class="size-note"
      class:estimated={sizeNote.estimated}
      title="how this size was taken: what a provider measured, and what was only estimated"
    >
      <span class="size-lbl">{sizeNote.label}</span>
      {#if sizeNote.parts.length > 1}{shortCount(sizeNote.tokens)}:
      {/if}{sizeNote.parts.join(' + ')}
    </div>
  {/if}
  <div class="v-ticket">
    <div class="v-ticket-left">
      <div class="v-row dd-wrap" bind:this={strategyHost}>
        <span class="v-lbl">strategy</span>
        <button
          type="button"
          class="pill-ctrl"
          aria-haspopup="menu"
          title={activeStrategy}
          aria-expanded={strategyOpen}
          onclick={() => (strategyOpen = !strategyOpen)}
        >
          <span class="strategy-name">{activeStrategy}</span>
          <Icon name="chevrons-up-down" size={14} />
        </button>
        <Menu
          bind:open={strategyOpen}
          host={strategyHost}
          label="compaction strategy"
          up={!down && !inline}
        >
          {#each strategyOptions as id (id)}
            <button
              type="button"
              role="menuitemradio"
              aria-checked={activeStrategy === id}
              disabled={strategyPending}
              class="item"
              onclick={() => pickStrategy(id)}
            >
              {id}
              {#if activeStrategy === id}<span class="note">✓</span>{/if}
            </button>
          {/each}
          {#if savedNotes !== null}
            <div class="dd-separator" role="separator"></div>
            <button
              type="button"
              role="menuitemcheckbox"
              aria-checked={notesEnabled}
              disabled={strategyPending}
              class="item"
              onclick={toggleNotes}
            >
              + notes
              {#if notesEnabled}<span class="note">✓</span>{/if}
            </button>
          {/if}
        </Menu>
      </div>
      <label class="v-row">
        <span class="v-lbl">window</span>
        <InputGroup size="sm" class="window-field">
          <input
            class="window-input"
            type="text"
            value={windowDraft}
            placeholder={defaultPlaceholder}
            aria-label="Compaction window"
            disabled={queue.inflight}
            onfocus={() => {
              editingWindow = true;
              windowDraftETag = windowInfo?.etag;
            }}
            oninput={(e) =>
              (windowDraft = (e.currentTarget as HTMLInputElement).value)}
            onblur={(e) =>
              applyWindow(
                (e.currentTarget as HTMLInputElement).value,
                windowDraftETag,
              )}
            onkeydown={(e) => {
              if (e.key === 'Enter') {
                e.preventDefault();
                (e.currentTarget as HTMLInputElement).blur();
              }
            }}
          />
          {#if customWindow}
            <Button
              variant="ghost"
              size="sm"
              icon="x"
              label="Reset to model default window"
              title="Reset to model default window"
              onclick={(e) => {
                e.preventDefault();
                applyWindow('default');
              }}
            />
          {/if}
        </InputGroup>
      </label>
    </div>
    <button
      type="button"
      class="v-stub state-{stubView.state}"
      disabled={isCompacting}
      title={queue.error ||
        (queue.compact
          ? 'compaction queued until this turn finishes. activate to cancel.'
          : 'Compact session context')}
      onclick={runCompact}
    >
      <span class="v-top">{stubView.top}</span>
      <span class="v-sub">{stubView.sub}</span>
    </button>
  </div>
  <div class="live-row dd-wrap" bind:this={liveHost}>
    <span class="v-lbl">live output</span>
    <button
      type="button"
      class="pill-ctrl live-ctrl"
      aria-haspopup="menu"
      aria-expanded={liveOpen}
      aria-label="live output: {liveChoice.label}"
      title={live?.error || liveChoice.help}
      disabled={!live?.etag}
      onclick={() => (liveOpen = !liveOpen)}
    >
      <span class="strategy-name">{liveChoice.label}</span>
      <Icon name="chevrons-up-down" size={14} />
    </button>
    <Menu
      bind:open={liveOpen}
      host={liveHost}
      label="live output"
      up={!down && !inline}
    >
      {#each liveChoices as choice (choice.value)}
        <button
          type="button"
          role="menuitemradio"
          aria-checked={liveChoice.value === choice.value}
          disabled={live?.saving}
          class="item"
          onclick={() => pickLiveOutput(choice.value)}
        >
          <span class="live-choice">
            {choice.label}
            <span class="live-help">{choice.help}</span>
          </span>
        </button>
      {/each}
    </Menu>
  </div>
  {#if live?.error}
    <p class="live-error" role="alert">{live.error}</p>
  {/if}
{/snippet}

{#if inline}
  <div
    class="context-picker inline-meter nodrag"
    bind:this={picker}
    role="group"
    onpointerleave={(e) => {
      if (e.pointerType === 'mouse') hoveredSeg = null;
    }}
  >
    {@render meterContent()}
  </div>
{:else if usage}
  <span
    class="context-picker nodrag"
    class:open
    bind:this={picker}
    role="group"
  >
    <button
      type="button"
      class="context-chip"
      class:down
      class:near={percent !== null &&
        compactPct !== null &&
        percent >= compactPct}
      class:cold={!warm}
      aria-haspopup="true"
      aria-expanded={shown}
      aria-label={contextLine ?? 'context usage'}
      onclick={toggle}
    >
      <!-- Cropped to the ring's outer edge, so its ink fills the 16px box like the artifact's ring. -->
      <svg
        viewBox="0.7 0.7 12.6 12.6"
        width="16"
        height="16"
        aria-hidden="true"
      >
        <circle cx="7" cy="7" r="5" class="track" />
        {#if ringArcs.length > 0}
          {#each ringArcs as arc (arc.key)}
            <circle
              cx="7"
              cy="7"
              r="5"
              class="seg-arc"
              stroke={arc.color}
              stroke-dasharray="{arc.len} {RING}"
              stroke-dashoffset={-arc.offset}
              transform="rotate(-90 7 7)"
            />
          {/each}
        {:else if percent !== null}
          <circle
            cx="7"
            cy="7"
            r="5"
            class="fill"
            stroke-dasharray="{(RING * Math.min(percent, 100)) / 100} {RING}"
            transform="rotate(-90 7 7)"
          />
        {/if}
      </svg>
      <span class="share">{percent === null ? '—' : `${percent}%`}</span>
    </button>
    {#if shown}
      <div
        class="tip rich"
        class:down
        {@attach (node) => {
          queueMicrotask(() => node.isConnected && fit(node));
        }}
        role="dialog"
        aria-label="context usage"
        tabindex="-1"
        onfocusout={(event) => {
          // Saving can disable or remove the focused control. Keep the open
          // panel in the composer without bringing the keyboard back up.
          if (
            shown &&
            event.target !== event.currentTarget &&
            !event.relatedTarget &&
            document.hasFocus()
          )
            event.currentTarget.focus({ preventScroll: true });
        }}
      >
        {@render meterContent()}
      </div>
    {/if}
  </span>
{/if}

<style>
  .context-picker {
    --c-sys: oklch(from var(--accent) 0.72 0.11 calc(h - 60));
    --c-msg: var(--you);
    --c-tool: var(--accent);
    --c-img: oklch(from var(--accent) 0.78 0.16 calc(h + 38));
    --c-audio: oklch(from var(--accent) 0.76 0.14 calc(h + 110));
    --c-video: oklch(from var(--accent) 0.74 0.11 calc(h + 160));
    position: relative;
    display: inline-flex;
    flex: none;
    user-select: none;
  }
  .context-picker.open {
    z-index: 30;
  }
  :global(:root[data-albedo-theme='light']) .context-picker {
    --c-sys: oklch(from var(--accent) 0.48 0.12 calc(h - 60));
    --c-msg: var(--you);
    --c-tool: var(--accent);
    --c-img: oklch(from var(--accent) 0.52 0.18 calc(h + 38));
    --c-audio: oklch(from var(--accent) 0.5 0.15 calc(h + 110));
    --c-video: oklch(from var(--accent) 0.48 0.12 calc(h + 160));
  }
  /* A quiet chip like the artifact's model chip, led by the context ring. */
  .context-chip {
    display: inline-flex;
    flex: none;
    align-items: center;
    gap: var(--space-3);
    height: var(--h-sm);
    padding: 0 var(--space-4);
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    line-height: 1;
    white-space: nowrap;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      color var(--dur-quick) ease,
      background-color var(--dur-quick) ease;
  }
  .context-chip:focus-visible {
    outline: var(--ring);
    outline-offset: var(--ring-offset);
  }
  .context-chip.down {
    background: var(--well);
    border-radius: var(--r-md);
  }
  .context-chip.down:hover,
  .context-chip.down[aria-expanded='true'] {
    background: var(--field);
  }
  .context-chip.cold svg {
    opacity: 0.75;
  }
  .context-chip.near {
    color: var(--danger);
  }
  .context-chip[aria-expanded='true'] {
    color: var(--text);
    background: var(--hover);
  }
  @media (hover: hover) {
    .context-chip:hover {
      color: var(--text);
      background: var(--hover);
    }
  }
  .context-chip.near:hover,
  .context-chip.near[aria-expanded='true'] {
    color: var(--danger);
  }
  circle {
    fill: none;
    stroke-width: 2.6;
  }
  .track {
    stroke: color-mix(in oklab, var(--edge) 45%, transparent);
  }
  .seg-arc {
    transition:
      stroke-dasharray 240ms ease,
      stroke-dashoffset 240ms ease,
      stroke 200ms ease;
  }
  .fill {
    stroke: currentColor;
    stroke-linecap: round;
    transition: stroke-dasharray 300ms ease;
  }
  /* The artifact's pane: raised, a float shadow, padded for its own content. */
  .tip {
    position: absolute;
    bottom: calc(100% + 5px);
    left: 0;
    z-index: 20;
    padding: var(--space-6);
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
  }
  .tip.down {
    top: calc(100% + 5px);
    bottom: auto;
  }
  .tip.rich {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
    width: min(296px, calc(100vw - 24px));
  }
  .context-picker.inline-meter {
    display: flex;
    flex-direction: column;
    gap: 8px;
    width: 100%;
    padding: 12px 14px;
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .context-line.muted {
    color: var(--muted);
  }
  /* The fill is on the left. The amount and the cache badge are on the right.
     If the popover is too narrow for both, the badges start a new line at the
     left and look like a caption below the fill. */
  .m2-head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: 4px 10px;
    font-size: calc(var(--type-xs) * var(--ui-scale));
    min-height: 18px;
  }
  .m2-head strong {
    font-family: var(--mono);
    font-weight: var(--weight-strong);
  }
  .m2-head .stats {
    display: inline-flex;
    align-items: center;
    gap: 8px;
  }
  .m2-head .cost {
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .ttl-badge {
    display: inline-flex;
    align-items: center;
    padding: 1.5px 6px;
    border-radius: var(--r-xs);
    font-family: var(--mono);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
    color: var(--muted);
    background: var(--field);
  }
  .ttl-badge.warm {
    color: var(--you);
    background: color-mix(in oklab, var(--you) 15%, var(--field));
  }
  .size-note {
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    line-height: 1.4;
    white-space: normal;
    overflow-wrap: anywhere;
    /* Takes back the half-leading, so the gaps above and below are measured from its ink. */
    margin-block: -2px;
  }
  .size-note.estimated {
    color: var(--faint);
  }
  .size-lbl {
    color: var(--faint);
    margin-right: 2px;
  }
  /* Room for the status line under the track, no more: its ink ends where the pane's gap starts. */
  .m2-bar-wrap {
    position: relative;
    padding-bottom: 12px;
  }
  .m2-track {
    position: relative;
    height: 26px;
    background: var(--field);
    border-radius: var(--r-md);
    overflow: hidden;
    display: flex;
    gap: 2px;
    padding: 2.5px;
    cursor: pointer;
  }
  .m2-track > .seg {
    height: 100%;
    min-width: 2px;
    border-radius: 5.5px;
    transition:
      width 200ms cubic-bezier(0.22, 1, 0.36, 1),
      filter 120ms ease,
      opacity 120ms ease;
  }
  .m2-track.has-hover > .seg {
    opacity: 0.42;
  }
  .m2-track.has-hover > .seg.active {
    opacity: 1;
    filter: brightness(1.15);
  }
  .compact-zone {
    position: absolute;
    top: 2.5px;
    right: 2.5px;
    bottom: 2.5px;
    border-left: 1.5px dashed
      color-mix(in oklab, var(--danger) 80%, transparent);
    background: repeating-linear-gradient(
      -45deg,
      color-mix(in oklab, var(--danger) 15%, transparent) 0 3.5px,
      transparent 3.5px 7px
    );
    border-radius: 0 5.5px 5.5px 0;
    pointer-events: none;
    transition:
      opacity 160ms ease,
      transform 200ms cubic-bezier(0.22, 1, 0.36, 1);
  }
  .m2-track.has-hover .compact-zone {
    opacity: 0;
    transform: translateX(18px);
  }
  .m2-status {
    position: absolute;
    left: 0;
    bottom: 0;
    font-family: var(--mono);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
  }
  .compact-lbl {
    position: absolute;
    bottom: 0;
    transform: translateX(-50%);
    font-family: var(--mono);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    font-weight: var(--weight-strong);
    color: var(--danger);
    transition: opacity 140ms ease;
  }
  .compact-lbl.hidden {
    opacity: 0;
  }
  .v-ticket {
    display: grid;
    grid-template-columns: 1fr 86px;
    background: var(--field);
    border-radius: var(--r-md);
  }
  .v-ticket-left {
    padding: var(--space-4);
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
    min-width: 0;
    border-right: 1.5px dashed var(--line);
  }
  .v-row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 6px;
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .v-lbl {
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  /* The strategy opens a menu, so it is drawn as the artifact's small select. */
  .pill-ctrl {
    display: inline-flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-2);
    width: 112px;
    height: var(--h-sm);
    padding: 0 6px 0 var(--space-4);
    color: var(--text);
    font: inherit;
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    background: var(--raised);
    border: 0;
    border-radius: var(--r-sm);
    box-shadow: inset 0 0 0 1px var(--edge);
    cursor: pointer;
    transition: box-shadow var(--dur-quick) ease;
  }
  @media (hover: hover) {
    .pill-ctrl:hover:not(:disabled) {
      box-shadow: inset 0 0 0 1px var(--muted);
    }
  }
  .pill-ctrl:focus-visible {
    outline: var(--ring);
    outline-offset: 1px;
  }
  .pill-ctrl :global(.icon) {
    color: var(--muted);
  }
  .strategy-name {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .v-row :global(.window-field) {
    width: 112px;
  }
  .v-row input.window-input {
    font-family: var(--mono);
    user-select: text;
  }
  @media (pointer: coarse) {
    /* Below 16px, iOS zooms the page when the field takes focus. */
    .v-row input.window-input {
      font-size: 16px;
    }
  }
  .dd-wrap {
    position: relative;
  }
  .live-row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 6px;
    padding: 0 var(--space-4);
  }
  .live-ctrl {
    width: auto;
    min-width: 112px;
  }
  /* Narrow enough that the menu stays inside the popover at phone width. */
  .live-choice {
    display: grid;
    gap: 2px;
    max-width: 220px;
    white-space: normal;
  }
  .live-help {
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .live-error {
    margin: 0;
    padding: 0 var(--space-4);
    color: var(--danger);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .dd-separator {
    height: 1px;
    margin: var(--space-2) var(--space-3);
    background: var(--line);
  }
  .v-stub {
    display: flex;
    flex-direction: column;
    align-items: center;
    justify-content: center;
    gap: 3px;
    margin: 0;
    padding: 6px 8px;
    color: var(--text);
    font: inherit;
    background: none;
    border: 0;
    border-radius: 0 var(--r-md) var(--r-md) 0;
    cursor: pointer;
    transition:
      background-color 120ms ease,
      color 120ms ease;
  }
  .v-stub:hover:not(:disabled) {
    background: color-mix(in oklab, var(--accent) 18%, var(--field));
    color: var(--accent);
  }
  .v-stub:disabled {
    cursor: default;
  }
  .v-stub .v-top {
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
    line-height: 1.1;
    color: var(--accent);
    white-space: nowrap;
  }
  .v-stub .v-sub {
    font-family: var(--mono);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    line-height: 1.1;
    color: var(--muted);
    white-space: nowrap;
  }
  .v-stub.state-compacting,
  .v-stub.state-queued {
    background: color-mix(in oklab, var(--accent) 14%, transparent);
  }
  .v-stub.state-compacting .v-sub,
  .v-stub.state-queued .v-sub {
    color: var(--accent);
  }
  .v-stub.state-compacted {
    background: color-mix(in oklab, var(--you) 16%, transparent);
    color: var(--you);
  }
  .v-stub.state-compacted .v-top,
  .v-stub.state-compacted .v-sub {
    color: var(--you);
  }
  .v-stub.state-failed {
    background: color-mix(in oklab, var(--danger) 14%, transparent);
  }
  .v-stub.state-failed .v-top,
  .v-stub.state-failed .v-sub {
    color: var(--danger);
  }
</style>
