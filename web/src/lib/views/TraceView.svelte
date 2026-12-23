<script lang="ts">
  import { untrack } from 'svelte';
  import { SvelteMap, SvelteSet } from 'svelte/reactivity';
  import { cubicOut } from 'svelte/easing';
  import { slide } from 'svelte/transition';
  import { getSession, readContentBatch, type Session } from '../api';
  import { horizontalLink } from '../transcript/scale';
  import { busy } from '../transcript/live.svelte';
  import { sessions } from '../sessions/sessions.svelte';
  import {
    commandName,
    oneLine,
    type Trace as CallTrace,
  } from '../transcript/burst';
  import {
    clockOf,
    count,
    details,
    readTrace,
    TraceCursor,
    span,
    spent,
    totals,
    turnBefore,
    type Details,
    type Lane,
    type Spent,
    type Step,
    type Trace,
  } from '../transcript/trace';
  import { traceLink } from '../transcript/tracelink.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import { actionIcon } from '../transcript/actions';
  import Button from '../ui/parts/Button.svelte';
  import InputGroup from '../ui/parts/InputGroup.svelte';

  // A task as albedo ran it (robot-docs/web.md): one lane per agent, its
  // model and tool calls taking turns along it, and under each lane how full
  // its context was. Above them, where the time went. A call is one press
  // from its code and output, and from the same call in the chat. Zooming,
  // panning and replaying only move CSS variables (--w the timeline's width,
  // --left how far it is panned, --t the playhead), so none re-renders a bar.
  let {
    sessionId,
    from,
    earlier = 0,
    onearlier,
    onjob,
    onreview,
    ondisplay,
  }: {
    sessionId: string;
    from: number;
    earlier?: number;
    onearlier?: (earlier: number) => void;
    onjob?: (sessionId: string, job: string) => void;
    /** Opens the review of a turn at one file, for an edit in a call's drawer. */
    onreview?: (
      sessionId: string,
      turn: string,
      from: number,
      path: string,
    ) => void;
    ondisplay?: (
      sessionId: string,
      entryId: string,
      index: number,
      title: string,
      detail?: string,
    ) => void;
  } = $props();

  const GUTTER = 176;
  const PAD = 14;
  const STRIP = 26;
  /** Where a lane's strip sits in its row, and so where hand-offs meet it. */
  const STRIP_MID = 8 + STRIP / 2;
  /** How long a replay takes, whatever the task's length. */
  const REPLAY_MS = 12_000;
  const POLL_MS = 3000;
  const RETRY_MS = 5000;
  const reduced =
    typeof matchMedia === 'function' &&
    matchMedia('(prefers-reduced-motion: reduce)').matches;
  const ease = (x: number) => 1 - (1 - x) ** 4;

  let trace = $state.raw<Trace | null>(null);
  let failure = $state('');
  const entering = new SvelteSet<string>();
  /** What a page only referenced of tool calls, read after the trace showed. */
  const fetched = new SvelteMap<string, Details>();
  const detailOf = (step: Step) =>
    fetched.get(step.id)?.input?.line ?? step.detail;

  let root = $state<HTMLElement>();
  let body = $state<HTMLElement>();
  let trackWidth = $state(600);
  let zoom = $state(1);
  let left = $state(0);
  /** The playhead as a fraction of the axis, or null when the whole task shows. */
  let playhead = $state<number | null>(null);
  let playing = $state(false);
  let query = $state('');
  let match = $state(0);
  let hovered = $state<{ step: Step; x: number; y: number } | null>(null);
  /** The call whose drawer is open. */
  let selected = $state<string | null>(null);

  // A live trace's axis runs ahead of now and grows in steps, a quarter of
  // the task at a time, so what is drawn holds still under the pointer
  // between steps instead of creeping left on every read.
  let horizon = $state(0);
  $effect(() => {
    if (!trace) return;
    const ahead = trace.live
      ? Math.max(30_000, (trace.end - trace.start) / 4)
      : 0;
    if (!trace.live) horizon = trace.end;
    else if (trace.end > horizon || horizon - trace.end > ahead * 2)
      horizon = trace.end + ahead;
  });
  const clock = $derived(
    trace ? clockOf(trace, Math.max(horizon, trace.end)) : null,
  );
  /** The axis's length in milliseconds of work, idle stretches folded. */
  const duration = $derived(clock?.total ?? 1);
  const fraction = (time: number) => clock?.at(time) ?? 0;
  const timeAt = (at: number) => clock?.time(at) ?? 0;
  const width = $derived(Math.max(1, (trackWidth - PAD * 2) * zoom));
  const maxLeft = $derived(Math.max(0, width + PAD * 2 - trackWidth));
  const maxZoom = $derived(
    Math.max(1, duration / Math.max(1, (trackWidth - PAD * 2) * 4)),
  );
  const steps = $derived(trace?.lanes.flatMap((lane) => lane.steps) ?? []);
  const stepById = $derived(new Map(steps.map((step) => [step.id, step])));
  const chosen = $derived(selected ? (stepById.get(selected) ?? null) : null);
  /** The chat's entry for a tool call: its result once there is one, else the call. */
  const linkOf = (step: Step) =>
    step.kind === 'tool' ? (step.result ?? step.call ?? null) : null;

  async function sessionOf(id: string, signal: AbortSignal): Promise<Session> {
    return sessions.byId.get(id) ?? getSession(id, signal);
  }

  /** Where each turn shown begins: `from`, then the turns before it, newest first. */
  let starts: number[] = [];
  const cursor = new TraceCursor();
  /** No turn comes before the earliest shown. */
  let oldest = $state(false);

  async function startOf(signal: AbortSignal): Promise<number> {
    if (starts[0] !== from) starts = [from];
    while (starts.length <= earlier && !oldest) {
      const before = await turnBefore(sessionId, starts.at(-1)!, signal);
      if (before === null) oldest = true;
      else starts.push(before);
    }
    return starts[Math.min(earlier, starts.length - 1)];
  }

  async function load(signal: AbortSignal, follows: boolean | undefined) {
    try {
      const start = await startOf(signal);
      // The first read shows the session's own lane while its agents are read.
      const first = !trace;
      const next = await readTrace(
        await sessionOf(sessionId, signal),
        start,
        Math.min(earlier, starts.length - 1) + 1,
        follows,
        signal,
        (root) => {
          if (first && !signal.aborted) trace = root;
        },
        cursor,
      );
      if (signal.aborted) return;
      const known = new Set(steps.map((step) => step.id));
      const fresh = next.lanes
        .flatMap((lane) => lane.steps.map((step) => step.id))
        .filter((id) => !known.has(id));
      if (!reduced) for (const id of fresh) entering.add(id);
      trace = next;
      failure = '';
      if (
        next.lanes.some((lane) =>
          lane.steps.some(
            (step) => (step.entry || step.traced) && !fetched.has(step.id),
          ),
        )
      )
        details(next, signal, fetched).then(
          (found) => found.forEach((detail, id) => fetched.set(id, detail)),
          () => {},
        );
      if (!reduced && fresh.length)
        setTimeout(() => fresh.forEach((id) => entering.delete(id)), 1100);
    } catch (error) {
      if (!signal.aborted) failure = String((error as Error).message ?? error);
    }
  }

  // Reads while anything in the trace works, a hidden tab waiting until it
  // shows. A trace that follows its session also reads whenever the session
  // starts or stops, so each new turn arrives as it begins.
  const phase = $derived(sessions.byId.get(sessionId)?.status?.phase);
  let reread: (() => void) | null = null;
  let loading = $state(false);

  $effect(() => {
    sessionId;
    from;
    const controller = new AbortController();
    let timer: ReturnType<typeof setTimeout> | undefined;
    let reading = false;
    let queued = false;
    const read = async () => {
      clearTimeout(timer);
      if (reading) return void (queued = true);
      reading = loading = true;
      await load(controller.signal, trace?.follows);
      reading = loading = false;
      if (controller.signal.aborted) return;
      if (queued) {
        queued = false;
        return read();
      }
      // A failed read (the daemon restarting, say) is tried again, more slowly.
      if (failure) timer = setTimeout(again, RETRY_MS);
      else if (trace?.live || busy(sessions.byId.get(sessionId)))
        timer = setTimeout(again, POLL_MS);
    };
    const again = () =>
      document.hidden
        ? document.addEventListener('visibilitychange', again, { once: true })
        : read();
    reread = read;
    untrack(read);
    return () => {
      reread = null;
      controller.abort();
      clearTimeout(timer);
      document.removeEventListener('visibilitychange', again);
    };
  });

  $effect(() => {
    phase;
    untrack(() => trace?.follows && reread?.());
  });

  // An earlier turn is read in place, so the view keeps its zoom and the new bars draw in.
  let asked = untrack(() => earlier);
  $effect(() => {
    if (earlier === asked) return;
    asked = earlier;
    untrack(() => reread?.());
  });

  // Where the time went, as far as the playhead has come.
  const until = $derived(playhead === null ? undefined : timeAt(playhead));
  const time = $derived(trace ? spent(trace, until) : null);
  const sums = $derived.by(() => {
    if (!trace) return null;
    return totals(trace, until);
  });
  const PARTS: { kind: keyof Spent; label: string }[] = [
    { kind: 'thinking', label: 'thinking' },
    { kind: 'running', label: 'running code' },
    { kind: 'agents', label: 'waiting on agents' },
    { kind: 'you', label: 'waiting on you' },
    { kind: 'between', label: 'between steps' },
  ];
  const parts = $derived(
    time ? PARTS.map((part) => ({ ...part, ms: time[part.kind] })) : [],
  );
  const whole = $derived(parts.reduce((total, part) => total + part.ms, 0));
  /** Parts too small to name still draw; "between steps" names itself only once it matters. */
  const named = $derived(
    parts.filter(
      (part) =>
        part.ms > 0 && (part.kind !== 'between' || part.ms / whole > 0.08),
    ),
  );

  // Each lane's context, as its last model call left it.
  function contextOf(lane: Lane) {
    const last = lane.steps.findLast(
      (step) => step.kind === 'model' && step.input !== undefined,
    );
    return last
      ? {
          last: last.input!,
          share: last.input ? (last.cached ?? 0) / last.input : 0,
        }
      : null;
  }
  const contexts = $derived(
    new Map(trace?.lanes.map((lane) => [lane.id, contextOf(lane)]) ?? []),
  );

  // What each tool call did, as chips along the row under its lane: searches,
  // web and MCP calls, commands, reads and edits from its trace, or the
  // first line of its code when it did none of those.
  type Chip = {
    kind: string;
    verb: string;
    target: string;
    ms?: number;
    text: string;
    title: string;
    failed: boolean;
    path?: string;
    display?: { index: number; detail?: string };
  };
  /** A path's last part, which is what tells files apart in a chip; the title has the rest. */
  const leaf = (path: string) =>
    path.replace(/\/+$/, '').split('/').pop() + (path.endsWith('/') ? '/' : '');
  const VERBS: Record<string, string> = {
    read: 'read',
    list: 'list',
    search: 'find',
    run: 'ran',
    web: 'web',
    display: 'showed',
    mcp: 'mcp',
    cua: 'computer',
    artifact: 'made',
    skill: 'loaded',
  };
  // A step's chips are worked out again only when what they come from changes.
  const chipCache = new WeakMap<
    Step,
    { did: CallTrace | undefined; detail: string; chips: Chip[] }
  >();
  function chipsOf(step: Step): Chip[] {
    const did = step.did ?? fetched.get(step.id)?.did;
    const detail = detailOf(step);
    const known = chipCache.get(step);
    if (known && known.did === did && known.detail === detail)
      return known.chips;
    const chips = chipsFrom(step, did, detail);
    chipCache.set(step, { did, detail, chips });
    return chips;
  }
  function chipsFrom(
    step: Step,
    did: CallTrace | undefined,
    detail: string,
  ): Chip[] {
    let displays = 0;
    const chips: Chip[] = (did?.activities ?? []).map((activity) => {
      const text =
        activity.kind === 'read' || activity.kind === 'list'
          ? leaf(activity.target)
          : activity.kind === 'run'
            ? commandName(activity.target)
            : oneLine(activity.target);
      const verb = VERBS[activity.kind] ?? activity.kind;
      const timing = activity.ms === undefined ? '' : ` · ${span(activity.ms)}`;
      const display =
        activity.kind === 'display'
          ? { index: displays++, detail: activity.detail }
          : undefined;
      return {
        kind: activity.kind,
        verb,
        target: activity.target,
        ms: activity.ms,
        text: text.slice(0, 60),
        title: `${verb} ${activity.target}${timing}`,
        failed: activity.ok === false,
        display,
      };
    });
    for (const change of did?.changes ?? []) {
      const counts =
        change.kind === 'diff' ? ` +${change.added} −${change.removed}` : '';
      chips.push({
        kind: 'edit',
        verb: 'edited',
        target: change.path + counts,
        text: leaf(change.path) + counts,
        title: `edited ${change.path}${counts}`,
        failed: false,
        path: change.path,
      });
    }
    if (!chips.length && detail)
      chips.push({
        kind: 'code',
        verb: 'ran',
        target: detail,
        text: detail,
        title: detail,
        failed: false,
      });
    return chips;
  }
  // A call's chip names the most telling thing it did; the rest are counted.
  const RANK = [
    'web',
    'mcp',
    'cua',
    'artifact',
    'skill',
    'edit',
    'run',
    'search',
    'read',
    'list',
    'display',
    'code',
  ];
  function chipOf(step: Step) {
    const chips = chipsOf(step);
    if (!chips.length) return null;
    const lead = chips.reduce((best, chip) =>
      RANK.indexOf(chip.kind) < RANK.indexOf(best.kind) ? chip : best,
    );
    return {
      ...lead,
      more: chips.length - 1,
      title: chips.map((chip) => chip.title).join('\n'),
      failed: chips.some((chip) => chip.failed),
    };
  }
  // Calls closer together than a chip can be read are one cluster: its kinds
  // counted, and a press zooms in until they come apart. Clusters depend on
  // the zoom, so they are worked out again as it changes; none overlaps the next.
  const CHIP_MIN = 64;
  type Cluster = {
    key: string;
    steps: Step[];
    chip: NonNullable<ReturnType<typeof chipOf>> | null;
    kinds: [string, number][];
    title: string;
    start: number;
    until: number;
  };
  function clustersOf(lane: Lane): Cluster[] {
    const found: { steps: Step[]; start: number }[] = [];
    for (const step of lane.steps) {
      if (step.kind !== 'tool' || !chipsOf(step).length) continue;
      const start = fraction(step.start);
      const last = found.at(-1);
      if (last && (start - last.start) * width < CHIP_MIN)
        last.steps.push(step);
      else found.push({ steps: [step], start });
    }
    return found.map(({ steps, start }, index) => {
      const tally = new Map<string, number>();
      for (const step of steps)
        for (const chip of chipsOf(step))
          tally.set(chip.kind, (tally.get(chip.kind) ?? 0) + 1);
      // As many kinds as fit before the next cluster, about 32 px each.
      const room = ((found[index + 1]?.start ?? 1) - start) * width - 12;
      const kinds = [...tally]
        .sort((a, b) => RANK.indexOf(a[0]) - RANK.indexOf(b[0]))
        .slice(0, Math.max(1, Math.min(3, Math.floor(room / 32))));
      return {
        key: steps[0].id,
        steps,
        chip: steps.length === 1 ? chipOf(steps[0]) : null,
        kinds,
        title: steps.map((step) => chipOf(step)!.title).join('\n'),
        start,
        until: found[index + 1]?.start ?? 1 + 160 / width,
      };
    });
  }
  const clusters = $derived(
    new Map(trace?.lanes.map((lane) => [lane.id, clustersOf(lane)]) ?? []),
  );

  // A lane's jobs, packed into as few tracks as keep them from overlapping.
  // A job is drawn at least JOB_MIN wide, so tracks are packed by where jobs end on screen.
  const JOB_MIN = 18;
  function packed(lane: Lane) {
    const ends: number[] = [];
    return lane.jobs.map((job) => {
      const start = fraction(job.start);
      let track = ends.findIndex((end) => end <= start);
      if (track < 0) track = ends.push(0) - 1;
      ends[track] = Math.max(fraction(job.end), start + (JOB_MIN + 3) / width);
      return { job, track };
    });
  }
  const jobs = $derived(
    new Map(trace?.lanes.map((lane) => [lane.id, packed(lane)]) ?? []),
  );
  /** The lane whose overlapping jobs are floated open. */
  let unfolded = $state<string | null>(null);

  // Calls are often a few pixels wide, so the strip finds the call under the
  // pointer itself: the one there, else the nearest within a reach either side.
  const REACH = 10;
  function callAt(lane: Lane, event: MouseEvent): Step | null {
    const strip = event.currentTarget as HTMLElement;
    const rect = strip.getBoundingClientRect();
    const scale = rect.width / strip.offsetWidth || 1;
    const at = ((event.clientX - rect.left) / scale + left - PAD) / width;
    const reach = REACH / width;
    let best: Step | null = null;
    let distance = Infinity;
    for (const step of lane.steps) {
      const [start, end] = [fraction(step.start), fraction(step.end)];
      const gap = at < start ? start - at : at > end ? at - end : 0;
      // The nearest wins, but a thin tool call close by beats the wide model
      // call the pointer is on, and anything beats the wait around it.
      const score =
        gap +
        (step.kind === 'model'
          ? reach * 0.7
          : step.kind === 'waiting'
            ? reach
            : 0);
      if (gap <= reach && score < distance) [best, distance] = [step, score];
    }
    return best;
  }

  /** Hues for agents, in order, clear of red; the task's own lane keeps the accent. */
  const HUES = [235, 165, 280, 200, 135, 320, 255, 185];
  const hue = $derived(
    new Map(
      trace?.lanes.map((lane, index) => [
        lane.id,
        index ? HUES[(index - 1) % HUES.length] : undefined,
      ]) ?? [],
    ),
  );
  const nameOf = (id: string) =>
    trace?.lanes.find((lane) => lane.id === id)?.name ?? 'an agent';

  // Search.
  const needle = $derived(query.trim().toLowerCase());
  const haystacks = new WeakMap<
    Step,
    { chips: Chip[]; source: string; text: string }
  >();
  function haystack(step: Step) {
    const chips = chipsOf(step);
    const source =
      fetched.get(step.id)?.input?.source ?? step.source ?? step.detail;
    const known = haystacks.get(step);
    if (known && known.chips === chips && known.source === source)
      return known.text;
    const text =
      `${step.name} ${source} ${chips.map((chip) => chip.title).join(' ')} ${step.error ?? ''}`.toLowerCase();
    haystacks.set(step, { chips, source, text });
    return text;
  }
  const matches = $derived(
    needle
      ? steps.filter(
          (step) => step.kind !== 'waiting' && haystack(step).includes(needle),
        )
      : [],
  );
  const matched = $derived(new Set(matches.map((step) => step.id)));
  $effect(() => {
    needle;
    match = 0;
  });

  function seek(by: number) {
    if (!matches.length) return;
    match = (match + by + matches.length) % matches.length;
    choose(matches[match], true);
  }

  // Picking a call opens its drawer, brings it into view, and shows it in the chat.
  function choose(step: Step | null, reveal = false) {
    selected = step?.id ?? null;
    if (!step) return;
    const link = linkOf(step);
    if (link) traceLink.reveal = link;
    if (reveal) {
      const [start, end] = [fraction(step.start), fraction(step.end)];
      if (start * width < left || end * width + PAD * 2 > left + trackWidth)
        glideTo(zoom, ((start + end) / 2) * width + PAD - trackWidth / 2);
      requestAnimationFrame(() => {
        const lane = body?.querySelector<HTMLElement>(
          `[data-lane="${CSS.escape(step.lane)}"]`,
        );
        if (!lane || !body) return;
        const top = lane.offsetTop - 48;
        if (
          top < body.scrollTop ||
          lane.offsetTop + lane.offsetHeight >
            body.scrollTop + body.clientHeight
        )
          body.scrollTop = top;
      });
    }
  }

  // The drawer's calls step left and right along their lane.
  function move(by: number) {
    if (!chosen) return;
    const lane = trace?.lanes.find((candidate) => candidate.id === chosen.lane);
    const calls =
      lane?.steps.filter((candidate) => candidate.kind !== 'waiting') ?? [];
    const next =
      calls[calls.findIndex((candidate) => candidate.id === chosen.id) + by];
    if (next) choose(next, true);
  }

  function keydown(event: KeyboardEvent) {
    if ((event.target as HTMLElement).closest('input')) return;
    if (event.key === 'Escape' && selected) choose(null);
    else if (event.key === 'ArrowRight' && chosen) move(1);
    else if (event.key === 'ArrowLeft' && chosen) move(-1);
    else return;
    event.preventDefault();
    event.stopPropagation();
  }

  // A trace scrolled or zoomed out of view stops its animations.
  let asleep = $state(false);
  $effect(() => {
    if (!root) return;
    const watcher = new IntersectionObserver(
      ([entry]) => (asleep = !entry.isIntersecting),
    );
    watcher.observe(root);
    return () => watcher.disconnect();
  });

  // Keys reach the trace once a press inside it has focused it.
  $effect(() => {
    if (!root) return;
    const element = root;
    element.addEventListener('keydown', keydown);
    return () => element.removeEventListener('keydown', keydown);
  });

  // What a tool call ran and what came back, read when its drawer opens.
  const bodies = new SvelteMap<
    string,
    { code: string; output: string; failed: boolean } | 'loading' | 'gone'
  >();
  $effect(() => {
    const step = chosen;
    if (!step || step.kind !== 'tool' || !step.call || bodies.has(step.id))
      return;
    bodies.set(step.id, 'loading');
    readContentBatch(step.lane, [
      `${step.call}:arguments`,
      ...(step.result ? [`${step.result}:result`] : []),
    ])
      .then((fields) => {
        const args = parse(fields.get(step.call!)?.arguments);
        const result = parse(fields.get(step.result ?? '')?.result);
        const code =
          args && typeof args === 'object'
            ? String(
                (args as Record<string, unknown>).code ??
                  JSON.stringify(args, null, 2),
              )
            : '';
        const cell =
          result && typeof result === 'object'
            ? (result as { output?: string; value?: string; status?: string })
            : null;
        const output = cell
          ? [cell.output, cell.value].filter(Boolean).join('\n').trim()
          : typeof result === 'string'
            ? result
            : '';
        bodies.set(step.id, {
          code,
          output,
          failed: cell?.status === 'error' || step.failed,
        });
      })
      .catch(() => bodies.set(step.id, 'gone'));
  });

  function parse(raw: string | undefined): unknown {
    if (raw === undefined) return undefined;
    try {
      return JSON.parse(raw);
    } catch {
      return raw;
    }
  }

  // Zoom and pan.
  let animation = 0;
  const clamp = (value: number, low: number, high: number) =>
    Math.min(high, Math.max(low, value));

  /** Sets the zoom keeping `anchor` (px inside the track) on the same moment. */
  function zoomTo(next: number, anchor = trackWidth / 2) {
    const clamped = clamp(next, 1, maxZoom);
    const moment = (left + anchor - PAD) / width;
    const nextWidth = Math.max(1, (trackWidth - PAD * 2) * clamped);
    zoom = clamped;
    left = clamp(
      moment * nextWidth + PAD - anchor,
      0,
      Math.max(0, nextWidth + PAD * 2 - trackWidth),
    );
  }

  function glideTo(toZoom: number, toLeft: number) {
    cancelAnimationFrame(animation);
    const start = { zoom, left };
    const began = performance.now();
    const length = reduced ? 0 : 320;
    const frame = (now: number) => {
      const progress = length ? Math.min(1, (now - began) / length) : 1;
      const k = ease(progress);
      zoom = start.zoom + (toZoom - start.zoom) * k;
      const room = Math.max(
        0,
        Math.max(1, (trackWidth - PAD * 2) * zoom) + PAD * 2 - trackWidth,
      );
      left = clamp(start.left + (toLeft - start.left) * k, 0, room);
      if (progress < 1) animation = requestAnimationFrame(frame);
    };
    animation = requestAnimationFrame(frame);
  }

  /** Glides to show `start`..`end` (times), with a margin either side. */
  function focusOn(start: number, end: number) {
    const [a, b] = [fraction(start), fraction(end)];
    const wanted = clamp((1 / Math.max(b - a, 1 / maxZoom)) * 0.6, 1, maxZoom);
    const nextWidth = (trackWidth - PAD * 2) * wanted;
    glideTo(wanted, ((a + b) / 2) * nextWidth + PAD - trackWidth / 2);
  }

  const fit = () => glideTo(1, 0);

  // A pinch over the lanes zooms them, a sideways swipe pans them; the canvas
  // leaves both to anything marked zooms-itself.
  $effect(() => {
    if (!body) return;
    const element = body;
    const wheel = (event: WheelEvent) => {
      const pixels = (delta: number) =>
        event.deltaMode === WheelEvent.DOM_DELTA_PIXEL ? delta : delta * 40;
      if (event.ctrlKey || event.metaKey) {
        event.preventDefault();
        cancelAnimationFrame(animation);
        const track = element
          .querySelector<HTMLElement>('.track')!
          .getBoundingClientRect();
        const scale = track.width / trackWidth || 1;
        zoomTo(
          zoom * Math.exp(-pixels(event.deltaY) / 160),
          (event.clientX - track.left) / scale,
        );
        return;
      }
      const sideways =
        Math.abs(event.deltaX) > Math.abs(event.deltaY)
          ? event.deltaX
          : event.shiftKey
            ? event.deltaY
            : 0;
      if (!sideways || zoom <= 1) return;
      event.preventDefault();
      cancelAnimationFrame(animation);
      left = clamp(left + pixels(sideways), 0, maxLeft);
    };
    element.addEventListener('wheel', wheel, { passive: false });
    return () => element.removeEventListener('wheel', wheel);
  });

  /** A fold the person's message ends: their pill says it instead of an idle label. */
  function answered(gap: { at: number; width: number }) {
    return !!trace?.marks.some(
      (mark) =>
        Math.abs(fraction(mark.at) - (gap.at + gap.width / 2)) * width < 60,
    );
  }

  // A fold's idle label sits on the axis, so ticks keep clear of it.
  const ticks = $derived(
    clock
      ? clock
          .ticks(
            Math.max(0, left - PAD) / width,
            (left + trackWidth) / width,
            110 / width,
          )
          .filter(
            (tick) =>
              !clock.breaks.some(
                (gap) =>
                  Math.abs(tick.at - (gap.at + gap.width / 2)) * width < 48,
              ),
          )
      : [],
  );

  function label(ms: number): string {
    if (ms === 0) return '0s';
    if (ms < 1000) return `${Math.round(ms)}ms`;
    if (ms < 60_000) return `${+(ms / 1000).toFixed(ms < 10_000 ? 1 : 0)}s`;
    const minutes = Math.floor(ms / 60_000);
    const seconds = Math.round((ms % 60_000) / 1000);
    return seconds ? `${minutes}m ${seconds}s` : `${minutes}m`;
  }

  // Scrubbing: a press on the axis moves the playhead there, a drag carries it.
  function pointAt(event: PointerEvent, track: HTMLElement): number {
    const rect = track.getBoundingClientRect();
    const scale = rect.width / track.offsetWidth || 1;
    return clamp(
      ((event.clientX - rect.left) / scale + left - PAD) / width,
      0,
      1,
    );
  }

  function scrubDown(event: PointerEvent) {
    if (event.button !== 0 || !trace) return;
    event.preventDefault();
    const track = event.currentTarget as HTMLElement;
    track.setPointerCapture(event.pointerId);
    pause();
    scrub(pointAt(event, track));
    const move = (moved: PointerEvent) => scrub(pointAt(moved, track));
    const up = () => {
      track.removeEventListener('pointermove', move);
      track.removeEventListener('pointerup', up);
    };
    track.addEventListener('pointermove', move);
    track.addEventListener('pointerup', up);
  }

  function scrub(at: number) {
    playhead = at >= 0.999 ? null : at;
  }

  // Replay.
  let ticking = 0;

  function play() {
    if (!trace) return;
    if (playhead === null || playhead >= 1) playhead = 0;
    playing = true;
    let last = performance.now();
    const advance = (now: number) => {
      if (!playing) return;
      playhead = Math.min(1, (playhead ?? 0) + (now - last) / REPLAY_MS);
      last = now;
      follow();
      if (playhead >= 1) {
        playing = false;
        playhead = null;
        return;
      }
      ticking = requestAnimationFrame(advance);
    };
    ticking = requestAnimationFrame(advance);
  }

  function pause() {
    playing = false;
    cancelAnimationFrame(ticking);
  }

  /** Keeps the playhead in view while zoomed in, paging ahead as it nears the edge. */
  function follow() {
    if (zoom <= 1 || playhead === null) return;
    const x = playhead * width + PAD - left;
    if (x > trackWidth * 0.85 || x < 0)
      left = clamp(playhead * width + PAD - trackWidth * 0.15, 0, maxLeft);
  }

  let ownEntry: string | null = null;
  $effect(() => () => {
    pause();
    cancelAnimationFrame(animation);
    if (ownEntry && traceLink.entry === ownEntry) traceLink.entry = null;
  });

  // Hovering a call: a small card, and the same call lit in the chat.
  let hiding: ReturnType<typeof setTimeout> | undefined;
  function show(step: Step, bar: Element, clientX: number) {
    clearTimeout(hiding);
    if (!root) return;
    const rect = root.getBoundingClientRect();
    const scale = rect.width / root.offsetWidth || 1;
    const box = bar.getBoundingClientRect();
    hovered = {
      step,
      x: (clamp(clientX, box.left, box.right) - rect.left) / scale,
      y: (box.top - rect.top) / scale,
    };
    traceLink.entry = ownEntry = linkOf(step);
  }

  function hoverAt(lane: Lane, event: PointerEvent) {
    const step = callAt(lane, event);
    const bar =
      step &&
      (event.currentTarget as HTMLElement).querySelector(
        `[data-step="${CSS.escape(step.id)}"]`,
      );
    if (step && bar) show(step, bar, event.clientX);
    else leave();
  }

  function leave() {
    clearTimeout(hiding);
    hiding = setTimeout(() => (hovered = null), 80);
    ownEntry = null;
    traceLink.entry = null;
  }

  // A call lit in the chat lights here too.
  const lit = $derived(traceLink.entry);

  // Hand-offs between lanes: measured from where each lane's row sits.
  let lanesElement = $state<HTMLElement>();
  let tops = $state(new Map<string, number>());
  $effect(() => {
    if (!lanesElement) return;
    const element = lanesElement;
    const measure = () =>
      (tops = new Map(
        [...element.querySelectorAll<HTMLElement>('[data-lane]')].map((row) => [
          row.dataset.lane!,
          row.offsetTop,
        ]),
      ));
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    measure();
    return () => observer.disconnect();
  });

  const links = $derived.by(() => {
    if (!trace) return [];
    return trace.links.flatMap((link) => {
      const source = stepById.get(link.from);
      const target = stepById.get(link.to);
      const y1 = source && tops.get(source.lane);
      const y2 = target && tops.get(target.lane);
      if (!source || !target || y1 === undefined || y2 === undefined) return [];
      // A spawn leaves the call that made the agent; a reply leaves the agent's last step.
      const x1 =
        PAD +
        fraction(
          link.kind === 'spawn'
            ? Math.min(target.start, source.end)
            : source.end,
        ) *
          width -
        left;
      const x2 = PAD + fraction(target.start) * width - left;
      return [
        {
          ...link,
          at: fraction(target.start),
          d: horizontalLink([x1, y1 + STRIP_MID], [x2, y2 + STRIP_MID]),
        },
      ];
    });
  });

  function tokensOf(step: Step): string {
    if (step.input === undefined && step.output === undefined) return '';
    return `${count(step.input ?? 0)} in · ${count(step.output ?? 0)} out`;
  }
</script>

<div
  class="trace"
  class:asleep
  bind:this={root}
  style:--w="{width}px"
  style:--left="{left}px"
  style:--t={playhead ?? 1}
  style:--gutter="{GUTTER}px"
  role="region"
  aria-label="trace"
  tabindex="-1"
>
  <header class="top">
    <div class="title">
      {#if trace?.live}<span class="live" title="still running"></span>{/if}
      <span class="what" title={trace?.title}>
        {trace?.title || (failure ? 'trace' : 'reading the trace…')}
      </span>
      {#if trace?.follows}<span
          class="follows"
          title="each new turn of this chat is added as it starts"
        >
          and every turn after
        </span>{/if}
    </div>
    <InputGroup class="search">
      <Icon name="search" />
      <input
        bind:value={query}
        placeholder="find a call"
        aria-label="find a call"
        onkeydown={(event) => {
          event.stopPropagation();
          if (event.key === 'Enter')
            seek(event.shiftKey ? -1 : matches[match]?.id === selected ? 1 : 0);
          if (event.key === 'Escape') query = '';
        }}
      />
      {#if needle}<span class="addon found">
          {matches.length ? `${match + 1} of ${matches.length}` : 'none'}
        </span>{/if}
    </InputGroup>
  </header>

  {#if trace && time}
    <section class="spent" aria-label="where the time went">
      <div class="bar">
        {#each parts as part (part.kind)}
          <span
            class="part {part.kind}"
            style:flex-grow={part.ms}
            title="{part.label}: {span(part.ms)}"
          ></span>
        {/each}
      </div>
      <div class="key">
        {#each named as part (part.kind)}
          <span class="item {part.kind}">
            {part.label} <b>{span(part.ms)}</b>
          </span>
        {/each}
        {#if sums}
          <span class="sums">
            {span((until ?? trace.end) - trace.start)} · {count(
              sums.input + sums.output,
            )} tokens · {sums.calls} model {sums.calls === 1 ? 'call' : 'calls'} ·
            {sums.tools}
            {sums.tools === 1 ? 'tool call' : 'tool calls'}{#if sums.errors}
              · <em>{sums.errors} failed</em>{/if}
          </span>
        {/if}
      </div>
    </section>
  {/if}

  {#if failure && !trace}
    <p class="state">
      <span aria-hidden="true">(｡•︿•｡)</span> couldn't read this trace: {failure}
    </p>
  {:else if !trace}
    <div class="skeleton" aria-hidden="true">
      {#each [0.7, 0.45, 0.6] as size, index (index)}
        <div
          class="ghost"
          style:--size={size}
          style:--delay="{index * 90}ms"
        ></div>
      {/each}
    </div>
  {:else if !steps.length}
    <p class="state">
      <span aria-hidden="true">(・_・ )</span> nothing ran in this turn
    </p>
  {:else}
    <div class="body nowheel zooms-itself" bind:this={body}>
      <div class="axis">
        <div class="tools">
          <Button
            size="sm"
            icon={playing ? 'pause' : 'play'}
            label={playing ? 'pause the replay' : 'replay the task'}
            title={playing ? 'pause' : 'replay'}
            onclick={() => (playing ? pause() : play())}
          />
          {#if !oldest && onearlier}
            <Button
              variant="ghost"
              size="sm"
              icon="chevron-left"
              disabled={loading}
              title="add the turn before this one"
              onclick={() => onearlier(earlier + 1)}
            >
              earlier turn
            </Button>
          {/if}
        </div>
        <div
          class="track scrub"
          bind:clientWidth={trackWidth}
          role="slider"
          tabindex="-1"
          aria-label="playhead"
          aria-valuemin={0}
          aria-valuemax={100}
          aria-valuenow={Math.round((playhead ?? 1) * 100)}
          onpointerdown={scrubDown}
          ondblclick={fit}
        >
          {#each ticks as tick (tick.value)}
            <span class="tick" style:--x={tick.at}>{label(tick.value)}</span>
          {/each}
          {#each clock?.breaks ?? [] as gap (gap.at)}
            {#if !answered(gap)}
              <span
                class="idle"
                style:--x={gap.at + gap.width / 2}
                title="{span(gap.idle)} with nothing running"
              >
                {span(gap.idle)} idle
              </span>
            {/if}
          {/each}
          {#each trace.marks as mark, index (index)}
            {@const waited = clock?.breaks.find(
              (gap) =>
                answered(gap) &&
                Math.abs(gap.at + gap.width - fraction(mark.at)) * width < 60,
            )}
            <span
              class="said"
              style:--x={fraction(mark.at)}
              title="you{waited
                ? `, after ${span(waited.idle)} idle`
                : ''}: {mark.text}"
            >
              you
            </span>
          {/each}
          <span class="knob" class:active={playhead !== null}></span>
          {#if zoom > 1.01}
            <span class="fit">
              <Button
                size="sm"
                onpointerdown={(event) => event.stopPropagation()}
                onclick={fit}
                title="show the whole task"
              >
                fit
              </Button>
            </span>
          {/if}
        </div>
      </div>

      <div class="lanes" bind:this={lanesElement}>
        {#each trace.lanes as lane (lane.id)}
          {@const context = contexts.get(lane.id)}
          <div
            class="lane"
            data-lane={lane.id}
            style:--hue={hue.get(lane.id)}
            style:--depth={lane.depth}
          >
            <div class="who">
              <span class="name">
                <i class="dot" class:busy={lane.busy}></i><span
                  class="text"
                  title={lane.name}
                >
                  {lane.name}
                </span>
              </span>
              <span class="model">{lane.model}</span>
              {#if context}
                <span
                  class="context"
                  title="the last model call sent {context.last.toLocaleString()} tokens, {Math.round(
                    context.share * 100,
                  )}% of them from the cache"
                >
                  {count(context.last)} ctx{#if context.share >= 0.05}
                    · {Math.round(context.share * 100)}% cached{/if}
                </span>
              {/if}
            </div>
            <div class="track">
              <div
                class="strip"
                role="presentation"
                onpointermove={(event) => hoverAt(lane, event)}
                onpointerleave={leave}
                onclick={(event) => {
                  const step = callAt(lane, event);
                  hovered = null;
                  choose(!step || selected === step.id ? null : step);
                }}
                ondblclick={(event) => {
                  const step = callAt(lane, event);
                  if (step) focusOn(step.start, step.end);
                }}
              >
                {#each lane.steps as step (step.id)}
                  <button
                    class="call {step.kind}"
                    class:failed={step.failed}
                    class:open={step.open}
                    class:compaction={step.compaction}
                    class:enter={entering.has(step.id)}
                    class:dim={matches.length > 0 && !matched.has(step.id)}
                    class:chosen={selected === step.id}
                    class:lit={!!lit && linkOf(step) === lit}
                    class:near={hovered?.step.id === step.id}
                    data-step={step.id}
                    data-call={linkOf(step)}
                    style:--x0={fraction(step.start)}
                    style:--x1={fraction(step.end)}
                    style:--fb={step.firstByte
                      ? fraction(step.firstByte)
                      : fraction(step.start)}
                    style:--delay="{Math.min(
                      700,
                      fraction(step.start) * 600 + lane.depth * 60,
                    )}ms"
                    aria-label="{step.kind === 'waiting'
                      ? 'waiting'
                      : step.name}, {span(step.end - step.start)}"
                    onclick={(event) => {
                      // A press is the strip's to place; a key press lands here.
                      if (event.detail) return;
                      event.stopPropagation();
                      choose(selected === step.id ? null : step);
                    }}
                  ></button>
                {/each}
              </div>
              {#if clusters.get(lane.id)?.length}
                <div class="did">
                  {#each clusters.get(lane.id) ?? [] as cluster (cluster.key)}
                    {@const one =
                      cluster.steps.length === 1 ? cluster.steps[0] : null}
                    <button
                      class="chip {cluster.chip?.kind ?? 'many'}"
                      class:failed={cluster.chip?.failed}
                      class:dim={matches.length > 0 &&
                        !cluster.steps.some((step) => matched.has(step.id))}
                      class:chosen={cluster.steps.some(
                        (step) => step.id === selected,
                      )}
                      style:--x0={cluster.start}
                      style:--x1={cluster.until}
                      title={cluster.title}
                      onpointerenter={() =>
                        one && (traceLink.entry = ownEntry = linkOf(one))}
                      onpointerleave={leave}
                      onclick={() => {
                        hovered = null;
                        if (one) choose(selected === one.id ? null : one);
                        else
                          focusOn(
                            cluster.steps[0].start,
                            cluster.steps.at(-1)!.end,
                          );
                      }}
                    >
                      {#if cluster.chip}
                        {@render glyph(cluster.chip.kind)}<span class="label">
                          {cluster.chip.text}
                        </span>{#if cluster.chip.more}<span class="more">
                            +{cluster.chip.more}
                          </span>{/if}
                      {:else}
                        {#each cluster.kinds as [kind, n] (kind)}
                          <span class="tally">{@render glyph(kind)}{n}</span>
                        {/each}
                      {/if}
                    </button>
                  {/each}
                </div>
              {/if}
              {#if jobs.get(lane.id)?.length}
                {@const placed = jobs.get(lane.id) ?? []}
                {@const tracks =
                  Math.max(...placed.map((item) => item.track)) + 1}
                <!-- One row however many jobs overlap; pointing at it floats the
                     rest out over what is below, so the lanes never move. -->
                <div
                  class="jobs"
                  class:stacked={tracks > 1}
                  class:open={tracks > 1 && unfolded === lane.id}
                  style:--tracks={tracks}
                  role="group"
                  aria-label="jobs"
                  onpointerenter={() => (unfolded = lane.id)}
                  onpointerleave={() =>
                    unfolded === lane.id && (unfolded = null)}
                  onfocusin={() => (unfolded = lane.id)}
                  onfocusout={(event) =>
                    !(event.currentTarget as HTMLElement).contains(
                      event.relatedTarget as Node,
                    ) &&
                    unfolded === lane.id &&
                    (unfolded = null)}
                >
                  {#each placed as { job, track } (job.id)}
                    <button
                      class="job"
                      class:running={job.running}
                      class:failed={!job.running &&
                        (job.timedOut || (job.exit !== null && job.exit !== 0))}
                      class:service={job.service}
                      class:deep={track > 0}
                      style:--x0={fraction(job.start)}
                      style:--x1={fraction(job.end)}
                      style:--track={track}
                      title="{job.command}&#10;{job.running
                        ? 'running for'
                        : 'ran'} {span(job.end - job.start)}{job.running
                        ? ''
                        : job.timedOut
                          ? ' · timed out'
                          : ` · exit ${job.exit}`}"
                      onclick={() => onjob?.(lane.id, job.id)}
                    >
                      {@render glyph('run')}<span class="label">
                        {oneLine(job.command)}
                      </span>
                    </button>
                  {/each}
                </div>
              {/if}
            </div>
          </div>
          {#if chosen && chosen.lane === lane.id}
            {@const content = bodies.get(chosen.id)}
            <div
              class="drawer"
              transition:slide={{
                duration: reduced ? 0 : 220,
                easing: cubicOut,
              }}
              style:--hue={hue.get(lane.id)}
            >
              <div class="drawer-head">
                <strong class="kind-{chosen.kind}" class:failed={chosen.failed}>
                  {chosen.kind === 'waiting'
                    ? `waiting for ${nameOf(trace.lanes.find((other) => other.parent === lane.id)?.id ?? '')}`
                    : chosen.name}
                </strong>
                <span class="facts">
                  {chosen.open ? 'running for' : 'took'}
                  {span(chosen.end - chosen.start)} · at {label(
                    chosen.start - trace.start,
                  )}
                </span>
                <span class="spacer"></span>
                <span class="nav">
                  <Button
                    variant="ghost"
                    size="sm"
                    icon="chevron-left"
                    label="previous call"
                    title="previous call (←)"
                    onclick={() => move(-1)}
                  />
                  <Button
                    variant="ghost"
                    size="sm"
                    icon="chevron-right"
                    label="next call"
                    title="next call (→)"
                    onclick={() => move(1)}
                  />
                  <Button
                    variant="ghost"
                    size="sm"
                    icon="x"
                    label="close"
                    title="close (esc)"
                    onclick={() => choose(null)}
                  />
                </span>
              </div>
              {#if chosen.kind === 'model'}
                <dl class="facts-grid">
                  {#if chosen.detail !== chosen.name}<div>
                      <dt>model</dt>
                      <dd>{chosen.detail}</dd>
                    </div>{/if}
                  {#if chosen.firstByte}<div>
                      <dt>first byte</dt>
                      <dd>{span(chosen.firstByte - chosen.start)}</dd>
                    </div>{/if}
                  {#if chosen.input !== undefined}<div>
                      <dt>sent</dt>
                      <dd>{count(chosen.input)} tokens</dd>
                    </div>{/if}
                  {#if chosen.cached}<div>
                      <dt>from cache</dt>
                      <dd>
                        {count(chosen.cached)} ({Math.round(
                          (chosen.cached / Math.max(1, chosen.input ?? 1)) *
                            100,
                        )}%)
                      </dd>
                    </div>{/if}
                  {#if chosen.output !== undefined}<div>
                      <dt>wrote</dt>
                      <dd>{count(chosen.output)} tokens</dd>
                    </div>{/if}
                </dl>
                {#if chosen.error}<p class="error">{chosen.error}</p>{/if}
              {:else if chosen.kind === 'tool'}
                {@const did = chipsOf(chosen).filter(
                  (chip) => chip.kind !== 'code',
                )}
                {#if did.length}
                  <ul class="activity">
                    {#each did as chip, index (index)}
                      {@const turn = chosen.turn}
                      <li class:failed={chip.failed}>
                        {#if chip.path && turn && onreview}
                          <button
                            class="open"
                            title="show this edit in the turn's review"
                            onclick={() =>
                              onreview(
                                chosen.lane,
                                turn.id,
                                turn.from,
                                chip.path!,
                              )}
                          >
                            {@render glyph(chip.kind)}
                            <span class="verb">{chip.verb}</span>
                            <span class="target">{chip.target}</span>
                            <Icon name="chevron-right" class="go" />
                          </button>
                        {:else if chip.display && chosen.result && ondisplay}
                          <button
                            class="open"
                            title="open {chip.target}"
                            onclick={() =>
                              ondisplay(
                                chosen.lane,
                                chosen.result!,
                                chip.display!.index,
                                chip.target,
                                chip.display!.detail,
                              )}
                          >
                            {@render glyph(chip.kind)}
                            <span class="verb">{chip.verb}</span>
                            <span class="target">{chip.target}</span>
                            <Icon name="chevron-right" class="go" />
                          </button>
                        {:else}
                          {@render glyph(chip.kind)}
                          <span class="verb">{chip.verb}</span>
                          <span class="target" title={chip.target}>
                            {chip.target}
                          </span>
                          {#if chip.ms !== undefined}<span class="ms">
                              {span(chip.ms)}
                            </span>{/if}
                        {/if}
                      </li>
                    {/each}
                  </ul>
                {/if}
                {#if content === 'loading' || content === undefined}
                  <p class="quiet">reading the call…</p>
                {:else if content === 'gone'}
                  <p class="quiet">this call's content could not be read</p>
                {:else}
                  {#if content.code}<pre class="code">{content.code}</pre>{/if}
                  {#if content.output}<pre
                      class="output"
                      class:failed={content.failed}>{content.output}</pre>{:else if !chosen.open}<p
                      class="quiet"
                    >
                      no output
                    </p>{/if}
                {/if}
              {:else}
                <p class="quiet">
                  nothing ran here while an agent below worked.
                </p>
              {/if}
            </div>
          {/if}
        {/each}

        <div class="overlay" aria-hidden="true">
          {#each clock?.breaks ?? [] as gap (gap.at)}
            <span class="gap" style:--x={gap.at} style:--dx={gap.width}></span>
          {/each}
          {#each trace.marks as mark, index (index)}
            <span class="turn" style:--x={fraction(mark.at)}></span>
          {/each}
          <svg class="links">
            <defs>
              <marker
                id="trace-arrow"
                viewBox="0 0 8 8"
                refX="7"
                refY="4"
                markerWidth="7"
                markerHeight="7"
                orient="auto"
              >
                <path
                  d="M1 1l6 3-6 3"
                  fill="none"
                  stroke="context-stroke"
                  stroke-width="1.4"
                  stroke-linecap="round"
                  stroke-linejoin="round"
                />
              </marker>
            </defs>
            {#each links as link (link.id)}
              <path
                class="link {link.kind}"
                pathLength="1"
                d={link.d}
                style:--at={link.at}
                marker-end="url(#trace-arrow)"
              />
            {/each}
          </svg>
          {#if trace.live}<span
              class="now"
              style:--x={fraction(trace.end)}
              title="now"
            ></span>{/if}
          <span class="playhead" class:active={playhead !== null}></span>
        </div>
      </div>
    </div>
  {/if}

  {#if hovered}
    {@const step = hovered.step}
    <div
      class="tip"
      style:left="{hovered.x}px"
      style:top="{hovered.y}px"
      role="tooltip"
    >
      <strong>
        {step.kind === 'waiting' ? 'waiting for an agent' : step.name}
      </strong>
      <span>
        {span(
          step.end - step.start,
        )}{#if step.kind === 'model' && tokensOf(step)}
          · {tokensOf(step)}{/if}
      </span>
      {#if step.kind === 'tool' && detailOf(step)}<code>
          {detailOf(step)}
        </code>{/if}
      {#if step.error}<span class="error">{step.error}</span>{/if}
    </div>
  {/if}
</div>

{#snippet glyph(kind: string)}
  <Icon name={actionIcon(kind)} class="glyph" />
{/snippet}

<style>
  .trace {
    position: relative;
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    outline: none;
    --ease: var(--ease-out);
    --model: color-mix(in oklab, var(--text) 22%, transparent);
    --model-wait: color-mix(in oklab, var(--text) 9%, transparent);
  }
  /* The task's own lane is the accent; each agent turns it round the hue
     circle, clear of red, which only failures use. */
  .lane,
  .drawer {
    --lane: var(--accent);
  }
  .lane[style*='--hue'],
  .drawer[style*='--hue'] {
    --lane: oklch(from var(--accent) l c var(--hue));
  }

  .top {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-5);
    padding: var(--space-5) var(--space-6) var(--space-4);
  }
  .title {
    display: flex;
    flex: 1;
    align-items: center;
    gap: var(--space-4);
    min-width: 0;
  }
  .title .what {
    overflow: hidden;
    font-weight: var(--weight-strong);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .follows {
    flex: none;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .live {
    flex: none;
    width: 7px;
    height: 7px;
    position: relative;
    background: var(--success);
    border-radius: 50%;
  }
  /* Animations here move only transform and opacity, which the compositor
     runs without the page restyling or repainting every frame. */
  .live::after {
    position: absolute;
    inset: 0;
    background: var(--success);
    border-radius: inherit;
    content: '';
    animation: breathe 1.8s var(--ease) infinite;
  }
  @keyframes breathe {
    from {
      opacity: 0.5;
    }
    70%,
    100% {
      opacity: 0;
      transform: scale(2.7);
    }
  }
  .top :global(.search) {
    flex: none;
    width: 210px;
  }
  .found {
    font-variant-numeric: tabular-nums;
  }

  /* Where the time went. */
  .spent {
    flex: none;
    padding: var(--space-2) var(--space-6) var(--space-6);
  }
  .bar {
    display: flex;
    gap: 2px;
    height: 8px;
    overflow: hidden;
    border-radius: 4px;
  }
  .part {
    flex-basis: 0;
    min-width: 0;
    transition: flex-grow 360ms var(--ease);
  }
  .part:first-child {
    border-radius: 4px 0 0 4px;
  }
  .part:last-child {
    border-radius: 0 4px 4px 0;
  }
  .part.thinking {
    background: var(--model);
  }
  .part.running {
    background: var(--accent);
  }
  .part.agents {
    background: repeating-linear-gradient(
      -45deg,
      color-mix(in oklab, var(--accent) 45%, transparent) 0 3px,
      color-mix(in oklab, var(--accent) 15%, transparent) 3px 6px
    );
  }
  .part.you {
    background: var(--you);
  }
  .part.between {
    background: var(--line);
  }
  .key {
    display: flex;
    flex-wrap: wrap;
    align-items: baseline;
    gap: var(--space-3) var(--space-6);
    margin-top: var(--space-4);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .item {
    display: inline-flex;
    align-items: baseline;
    gap: 5px;
    white-space: nowrap;
  }
  /* The bar's own grey is too faint for words: the muted ink says it. */
  .item.thinking {
    color: var(--muted);
  }
  .item.running {
    color: var(--accent);
  }
  .item.agents {
    color: color-mix(in oklab, var(--accent) 72%, var(--muted));
  }
  .item.you {
    color: var(--you);
  }
  .item b {
    color: var(--text);
    font-weight: var(--weight-strong);
    font-variant-numeric: tabular-nums;
  }
  .sums {
    margin-left: auto;
    color: var(--muted);
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .sums em {
    color: var(--danger);
    font-style: normal;
  }

  /* The lanes, under one axis. */
  .body {
    position: relative;
    flex: 1;
    min-height: 0;
    overflow-x: hidden;
    overflow-y: auto;
    border-top: 1px solid var(--line);
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  .axis {
    position: sticky;
    top: 0;
    z-index: 5;
    display: grid;
    grid-template-columns: var(--gutter) 1fr;
    height: 34px;
    background: var(--surface);
    border-bottom: 1px solid var(--line);
  }
  .tools {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    padding: 0 var(--space-4) 0 var(--space-6);
  }
  .track {
    position: relative;
    min-width: 0;
    /* Clipped sideways only, so floated jobs can hang below their lane. */
    overflow-x: clip;
  }
  .scrub {
    cursor: col-resize;
    touch-action: none;
    user-select: none;
  }
  .tick,
  .said,
  .idle {
    position: absolute;
    left: calc(14px + var(--x) * var(--w) - var(--left));
    white-space: nowrap;
    pointer-events: none;
  }
  /* Marks on the timeline stay at their base size: the script places and sizes
     them in px, and pinching the trace is what makes them bigger. */
  .tick {
    top: 10px;
    color: var(--muted);
    font-size: var(--type-xs);
    font-variant-numeric: tabular-nums;
    translate: -50% 0;
  }
  .tick:first-child {
    translate: 0 0;
  }
  .said {
    top: 8px;
    z-index: 1;
    padding: 1px 6px;
    color: var(--accent);
    font-size: var(--type-xs);
    font-weight: var(--weight-medium);
    background: var(--accent-soft);
    border-radius: var(--r-full);
    translate: -50% 0;
    opacity: clamp(0, calc((var(--t) - var(--x)) * 100000), 1);
    transition: opacity var(--dur-base) ease;
  }
  .idle {
    top: 10px;
    z-index: 1;
    padding: 0 5px;
    color: var(--muted);
    font-size: var(--type-xs);
    font-variant-numeric: tabular-nums;
    background: var(--surface);
    translate: -50% 0;
  }
  .knob {
    position: absolute;
    top: 50%;
    left: calc(14px + var(--t) * var(--w) - var(--left));
    z-index: 2;
    width: 11px;
    height: 11px;
    background: var(--text);
    border: 2px solid var(--surface);
    border-radius: 50%;
    box-shadow: var(--float);
    opacity: 0;
    translate: -50% -50%;
    transition: opacity var(--dur-base) ease;
  }
  .knob.active {
    opacity: 1;
  }
  .fit {
    position: absolute;
    top: 5px;
    right: var(--space-4);
    z-index: 3;
  }

  .lanes {
    position: relative;
  }
  .lane {
    display: grid;
    grid-template-columns: var(--gutter) 1fr;
    border-bottom: 1px solid var(--line);
  }
  .who {
    display: flex;
    flex-direction: column;
    justify-content: center;
    gap: 1px;
    min-width: 0;
    padding: var(--space-4) 10px var(--space-4)
      calc(var(--space-6) + var(--depth) * 12px);
  }
  .name {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    min-width: 0;
    font-weight: var(--weight-medium);
  }
  .text {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .dot {
    flex: none;
    width: 8px;
    height: 8px;
    background: var(--lane);
    border-radius: 3px;
  }
  .dot.busy {
    animation: beat 1.4s var(--ease) infinite;
  }
  @keyframes beat {
    50% {
      transform: scale(0.6);
      opacity: 0.6;
    }
  }
  .model,
  .context {
    overflow: hidden;
    color: var(--muted);
    font-size: var(--type-xs);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  /* Under the name, past its dot. */
  .model {
    padding-left: calc(8px + var(--space-3));
  }
  .context {
    padding-left: calc(8px + var(--space-3));
    font-variant-numeric: tabular-nums;
  }
  .lane .track {
    padding: 8px 0 10px;
  }
  /* The strip is taller than its bars, and finds the nearest call itself. */
  .strip {
    position: relative;
    height: 26px;
    cursor: pointer;
  }

  /* A call draws from --x0 to --x1 of an axis --w wide, panned by --left,
     and only as far as the playhead --t has come. */
  .call {
    position: absolute;
    top: 6px;
    left: calc(14px + var(--x0) * var(--w) - var(--left));
    width: max(
      3px,
      calc((min(var(--x1), var(--t)) - var(--x0)) * var(--w) - 1px)
    );
    height: 14px;
    padding: 0;
    background: color-mix(in oklab, var(--lane) 78%, var(--surface));
    border: 0;
    border-radius: 4px;
    opacity: clamp(0, calc((var(--t) - var(--x0)) * 100000), 1);
    pointer-events: none;
    transition:
      opacity var(--dur-quick) ease,
      filter var(--dur-base) ease,
      box-shadow 160ms var(--ease),
      translate 160ms var(--ease);
  }
  .call.model {
    background: linear-gradient(
      90deg,
      var(--model-wait) 0
        calc(
          (var(--fb) - var(--x0)) / max(0.0000001, var(--x1) - var(--x0)) * 100%
        ),
      var(--model) 0
    );
  }
  .call.compaction {
    background: color-mix(in oklab, var(--accent) 35%, var(--surface));
  }
  .call.waiting {
    background: repeating-linear-gradient(
      -45deg,
      color-mix(in oklab, var(--lane) 35%, transparent) 0 3px,
      transparent 3px 7px
    );
    box-shadow: inset 0 0 0 1px
      color-mix(in oklab, var(--lane) 25%, transparent);
  }
  .call.failed {
    min-width: 8px;
    background: var(--danger);
  }
  .call.open {
    overflow: hidden;
    --sheen: color-mix(in oklab, var(--surface) 50%, transparent);
  }
  .call.open::after,
  .job.running::after {
    position: absolute;
    inset: 0;
    background: linear-gradient(
      90deg,
      transparent 30%,
      var(--sheen) 50%,
      transparent 70%
    );
    content: '';
    animation: shimmer 1.4s linear infinite;
  }
  .call.model.open {
    background-color: var(--model);
  }
  @keyframes shimmer {
    from {
      transform: translateX(-100%);
    }
    to {
      transform: translateX(100%);
    }
  }
  .call.near,
  .call.lit {
    translate: 0 -1px;
    box-shadow: 0 0 0 2px color-mix(in oklab, var(--lane) 40%, transparent);
  }
  .call.model.near,
  .call.model.lit {
    box-shadow: 0 0 0 2px color-mix(in oklab, var(--text) 20%, transparent);
  }
  .call.chosen {
    box-shadow: 0 0 0 2px var(--text);
  }
  .call.dim {
    filter: opacity(0.2) saturate(0.4);
  }
  .call.enter {
    animation: draw 620ms var(--ease) var(--delay) both;
  }
  @keyframes draw {
    from {
      clip-path: inset(0 100% 0 0 round 4px);
    }
    to {
      clip-path: inset(0 0 0 0 round 4px);
    }
  }

  /* What each tool call did, from where it started up to the lane's next
     tool call; a pinch shows more of a crowded stretch. */
  .did {
    position: relative;
    height: 20px;
    margin-top: 2px;
  }
  .chip {
    position: absolute;
    top: 0;
    left: calc(14px + var(--x0) * var(--w) - var(--left));
    display: flex;
    align-items: center;
    gap: 4px;
    max-width: min(260px, calc((var(--x1) - var(--x0)) * var(--w) - 4px));
    height: 20px;
    padding: 0 6px 0 5px;
    overflow: hidden;
    color: var(--muted);
    font: inherit;
    font-size: var(--type-xs);
    background: color-mix(in oklab, var(--lane) 9%, transparent);
    border: 0;
    border-radius: 5px;
    cursor: pointer;
    opacity: clamp(0, calc((var(--t) - var(--x0)) * 100000), 1);
    transition:
      opacity var(--dur-quick) ease,
      filter var(--dur-base) ease,
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  .chip:hover,
  .chip.chosen {
    color: var(--text);
    background: color-mix(in oklab, var(--lane) 18%, var(--surface));
  }
  .chip.dim {
    filter: opacity(0.25);
  }
  .chip .label {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .chip.code .label,
  .chip.run .label,
  .chip.edit .label,
  .chip.read .label,
  .chip.list .label {
    font-family: var(--mono);
    font-size: var(--type-xs);
  }
  .chip.web,
  .chip.mcp {
    color: var(--text);
    background: color-mix(in oklab, var(--lane) 15%, transparent);
  }
  .chip.failed {
    color: var(--danger);
    background: color-mix(in oklab, var(--danger) 10%, transparent);
  }
  .chip .tally {
    display: inline-flex;
    flex: none;
    align-items: center;
    gap: 2px;
    font-variant-numeric: tabular-nums;
  }
  .chip.many {
    gap: 7px;
  }
  .more {
    flex: none;
    color: var(--muted);
    font-size: var(--type-2xs);
    font-variant-numeric: tabular-nums;
  }
  .trace :global(.glyph) {
    --icon: 12px;
    opacity: 0.8;
  }

  /* The lane's background jobs, on the same clock, packed into tracks. */
  .jobs {
    position: relative;
    height: 14px;
    margin-top: 5px;
  }
  /* Jobs that overlap the first row fold into a thin band of ticks under
     it; pointing at them fans them out to their own rows over what is
     below. Only transform and opacity move, so nothing reflows. */
  .jobs.stacked {
    height: 19px;
  }
  .jobs .job {
    top: 0;
    transform-origin: top;
    transition:
      transform 220ms var(--ease),
      opacity 140ms ease,
      background-color 120ms ease,
      color 120ms ease;
  }
  .jobs .job.deep {
    transform: translateY(16px) scaleY(0.2);
  }
  .jobs .job.deep > * {
    opacity: 0;
    transition: opacity 120ms ease;
  }
  .jobs.open {
    z-index: 4;
  }
  .jobs.open .job.deep {
    transform: translateY(calc(var(--track) * 17px));
  }
  .jobs.open .job.deep > * {
    opacity: 1;
  }
  .jobs.stacked::before {
    position: absolute;
    top: -4px;
    right: 0;
    left: 6px;
    height: calc(var(--tracks) * 17px + 5px);
    background: var(--surface);
    border-radius: 8px;
    box-shadow: var(--float);
    content: '';
    opacity: 0;
    transform: scaleY(calc(1 / var(--tracks)));
    transform-origin: top;
    transition:
      opacity 160ms ease,
      transform 220ms var(--ease);
    pointer-events: none;
  }
  .jobs.open::before {
    opacity: 1;
    transform: none;
    pointer-events: auto;
  }
  .job {
    position: absolute;
    left: calc(14px + var(--x0) * var(--w) - var(--left));
    display: flex;
    align-items: center;
    gap: 4px;
    width: max(18px, calc((min(var(--x1), var(--t)) - var(--x0)) * var(--w)));
    height: 14px;
    padding: 0 6px 0 4px;
    overflow: hidden;
    color: var(--muted);
    font: inherit;
    font-family: var(--mono);
    font-size: var(--type-2xs);
    background: color-mix(in oklab, var(--lane) 12%, transparent);
    border: 0;
    border-radius: var(--r-xs);
    cursor: pointer;
    opacity: clamp(0, calc((var(--t) - var(--x0)) * 100000), 1);
    transition:
      opacity 140ms ease,
      background-color 120ms ease,
      color 120ms ease;
  }
  .job .label {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .job:hover {
    color: var(--text);
    background: color-mix(in oklab, var(--lane) 16%, transparent);
  }
  /* A service keeps running past its turn: striped, as a lane's waiting is. */
  .job.service {
    background: repeating-linear-gradient(
      -45deg,
      color-mix(in oklab, var(--lane) 16%, transparent) 0 3px,
      color-mix(in oklab, var(--lane) 6%, transparent) 3px 6px
    );
  }
  .job.failed {
    color: var(--danger);
    background: var(--danger-soft);
  }
  .job.running {
    --sheen: color-mix(in oklab, var(--lane) 22%, transparent);
  }

  /* Folded idle time, the person's messages, hand-offs and the playhead,
     drawn over the lanes' tracks. */
  .overlay {
    position: absolute;
    top: 0;
    right: 0;
    bottom: 0;
    left: var(--gutter);
    overflow: hidden;
    pointer-events: none;
  }
  .gap {
    position: absolute;
    top: 0;
    bottom: 0;
    left: calc(14px + var(--x) * var(--w) - var(--left));
    width: calc(var(--dx) * var(--w));
    background: repeating-linear-gradient(
      90deg,
      transparent 0 3px,
      color-mix(in oklab, var(--text) 5%, transparent) 3px 4px
    );
    border-inline: 1px solid var(--line);
  }
  .turn {
    position: absolute;
    top: 0;
    bottom: 0;
    left: calc(14px + var(--x) * var(--w) - var(--left));
    border-left: 1px dashed color-mix(in oklab, var(--accent) 40%, transparent);
    opacity: clamp(0, calc((var(--t) - var(--x)) * 100000), 1);
  }
  .links {
    position: absolute;
    inset: 0;
    width: 100%;
    height: 100%;
    overflow: visible;
  }
  .link {
    fill: none;
    stroke: color-mix(in oklab, var(--accent) 55%, transparent);
    stroke-width: 1.5;
    stroke-dasharray: 1;
    opacity: clamp(0, calc((var(--t) - var(--at)) * 100000), 1);
    transition: opacity var(--dur-base) ease;
    animation: trace-link 700ms var(--ease) 500ms both;
  }
  .link.reply {
    stroke: color-mix(in oklab, var(--success) 75%, transparent);
  }
  @keyframes trace-link {
    from {
      stroke-dashoffset: 1;
    }
    to {
      stroke-dashoffset: 0;
    }
  }
  /* Where a live task has got to; the axis runs on past it. */
  .now {
    position: absolute;
    top: 0;
    bottom: 0;
    left: calc(14px + var(--x) * var(--w) - var(--left));
    border-left: 1.5px dashed
      color-mix(in oklab, var(--success) 60%, transparent);
    transition: left 600ms var(--ease);
  }
  .playhead {
    position: absolute;
    top: 0;
    bottom: 0;
    left: calc(14px + var(--t) * var(--w) - var(--left));
    border-left: 1.5px solid color-mix(in oklab, var(--text) 50%, transparent);
    opacity: 0;
    transition: opacity 180ms ease;
  }
  .playhead.active {
    opacity: 1;
  }

  /* A call opened under its lane. */
  .drawer {
    position: relative;
    z-index: 2;
    padding: var(--space-5) var(--space-6) var(--space-6)
      calc(var(--gutter) - 2px);
    background: color-mix(in oklab, var(--lane) 4%, var(--surface));
    border-bottom: 1px solid var(--line);
    box-shadow: inset 2px 0 0 var(--lane);
  }
  .drawer-head {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    min-width: 0;
    margin-bottom: var(--space-4);
  }
  .drawer-head strong {
    flex: none;
    font-weight: var(--weight-medium);
    color: var(--lane);
  }
  .drawer-head strong.kind-model {
    color: var(--model);
  }
  .drawer-head strong.kind-waiting {
    color: var(--muted);
  }
  .drawer-head strong.failed {
    color: var(--danger);
  }
  .facts {
    overflow: hidden;
    color: var(--muted);
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .spacer {
    flex: 1;
  }
  .nav {
    display: flex;
    flex: none;
    gap: var(--space-1);
  }
  .nav > :global(.btn:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  .activity {
    display: grid;
    gap: var(--space-1);
    margin: 0 0 var(--space-4);
    padding: 0;
    list-style: none;
  }
  .activity li {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    min-width: 0;
    color: var(--muted);
  }
  .activity .verb {
    flex: none;
    width: 52px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .activity .target {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    color: var(--text);
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .activity .ms {
    flex: none;
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
  }
  /* A line that opens what it did: the artifact's item, hung into the drawer's padding. */
  .activity .open {
    display: flex;
    flex: 1;
    align-items: center;
    gap: var(--space-4);
    min-width: 0;
    margin: -2px calc(-1 * var(--space-3));
    padding: 2px var(--space-3);
    color: inherit;
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      transform var(--dur-quick) var(--ease);
  }
  .activity .open:hover {
    background: var(--hover);
  }
  .activity .open:active {
    transform: scale(0.99);
  }
  .activity :global(.go) {
    --icon: 12px;
    color: var(--muted);
    opacity: 0;
    transition: opacity var(--dur-quick) ease;
  }
  .activity .open:hover :global(.go) {
    opacity: 1;
  }
  .activity .failed,
  .activity .failed .target {
    color: var(--danger);
  }
  .facts-grid {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-3) var(--space-7);
    margin: 0;
  }
  .facts-grid dt {
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
  }
  .facts-grid dd {
    margin: 1px 0 0;
    font-variant-numeric: tabular-nums;
  }
  /* A call's code and output, each a code block. */
  pre {
    max-height: 200px;
    margin: 0 0 var(--space-3);
    padding: var(--space-4) 12px;
    overflow: auto;
    color: var(--code-text);
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.6;
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    background: var(--well);
    border-radius: var(--r-lg);
    box-shadow: var(--sunk);
    scrollbar-width: thin;
  }
  .output {
    color: var(--code-comment);
  }
  .output.failed,
  .error {
    color: var(--danger);
  }
  .error {
    margin: var(--space-4) 0 0;
  }
  .quiet {
    margin: 0;
    color: var(--muted);
  }

  .tip {
    position: absolute;
    z-index: 10;
    display: flex;
    flex-direction: column;
    gap: var(--space-1);
    max-width: 300px;
    padding: var(--space-4) var(--space-5);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: var(--raised);
    border-radius: var(--r-md);
    box-shadow: var(--float);
    translate: -50% calc(-100% - 8px);
    pointer-events: none;
    animation: rise 120ms var(--ease) both;
  }
  @keyframes rise {
    from {
      opacity: 0;
      transform: translateY(3px) scale(0.98);
    }
  }
  .tip strong {
    font-weight: var(--weight-strong);
  }
  .tip span {
    color: var(--muted);
    font-variant-numeric: tabular-nums;
  }
  .tip code {
    overflow: hidden;
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .tip .error {
    margin: 0;
    color: var(--danger);
  }

  .state {
    margin: auto;
    color: var(--muted);
  }
  .skeleton {
    display: flex;
    flex: 1;
    flex-direction: column;
    gap: var(--space-7);
    padding: var(--space-8) var(--space-6) var(--space-8)
      calc(var(--gutter) + 14px);
  }
  .ghost {
    position: relative;
    overflow: hidden;
    width: calc(var(--size) * 100%);
    height: 14px;
    background: var(--field);
    border-radius: var(--r-sm);
  }
  .ghost::after {
    position: absolute;
    inset: 0;
    background: linear-gradient(
      90deg,
      transparent 0%,
      color-mix(in oklab, var(--text) 14%, transparent) 50%,
      transparent 100%
    );
    content: '';
    animation: shimmer 1.4s linear var(--delay) infinite;
  }

  /* Off screen, nothing animates. */
  .asleep *,
  .asleep *::after {
    animation-play-state: paused !important;
  }

  @media (prefers-reduced-motion: reduce) {
    .live::after,
    .dot.busy,
    .call.open::after,
    .call.enter,
    .job.running::after,
    .ghost::after,
    .link,
    .tip {
      animation: none;
    }
  }
</style>
