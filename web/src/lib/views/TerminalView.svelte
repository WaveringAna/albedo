<script lang="ts">
  import { serviceEnabled } from '../runtime/services.svelte';
  import { tick } from 'svelte';
  import { listJobs, stopJob, type Job } from '../api';
  import { Tail, headline, outcome, readable } from '../runtime/jobs.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Segmented from '../ui/parts/Segmented.svelte';

  // One job's output, following it while it runs: the body of the terminal
  // window on the canvas and of the terminal that opens inside a chat on a
  // phone. It only reads; the one thing it does to the job is stop it.
  let {
    sessionId,
    jobId,
    onjob,
  }: { sessionId: string; jobId: string; onjob?: (job: Job) => void } =
    $props();
  const enabled = $derived(serviceEnabled('run', sessionId));

  const tail = $derived(new Tail(sessionId, jobId));
  const shown = $derived(readable(tail.text));
  let now = $state(Date.now());
  let showCode = $state(false);
  let childJobs = $state<Job[]>([]);
  let scroller = $state<HTMLElement>();
  let pinned = true;
  let stopping = $state<'asking' | 'stopping' | null>(null);
  let problem = $state('');

  const hasSource = $derived(tail.job?.kind === 'cell' && !!tail.source);
  const autoCode = $derived(hasSource && !shown && !tail.problem && !tail.done);
  const showingCode = $derived(hasSource && (autoCode || showCode));
  const activeChildren = $derived(
    childJobs.filter((j) => j.parent_id === jobId && j.state === 'running'),
  );
  const statusText = $derived(tail.job ? outcome(tail.job, now) : '');

  $effect(() => {
    if (!enabled) return;
    const current = tail;
    current.start();
    return () => current.stop();
  });

  $effect(() => {
    if (tail.job) onjob?.(tail.job);
  });

  // Update the minute-level running label only at minute boundaries while running.
  $effect(() => {
    const job = tail.job;
    if (
      !job ||
      job.state !== 'running' ||
      !job.started_at ||
      job.started_at <= 0
    )
      return;
    let timer: ReturnType<typeof setTimeout>;
    const schedule = () => {
      const elapsed = Math.max(0, Date.now() - job.started_at);
      const wait = Math.max(1000, 60_000 - (elapsed % 60_000) + 50);
      timer = setTimeout(() => {
        now = Date.now();
        schedule();
      }, wait);
    };
    schedule();
    const sync = () => {
      if (!document.hidden) now = Date.now();
    };
    document.addEventListener('visibilitychange', sync);
    return () => {
      clearTimeout(timer);
      document.removeEventListener('visibilitychange', sync);
    };
  });

  $effect(() => {
    if (!enabled || tail.job?.kind !== 'cell' || tail.job.state !== 'running') {
      childJobs = [];
      return;
    }
    let timer: ReturnType<typeof setTimeout>;
    const abort = new AbortController();
    const refresh = async () => {
      if (!document.hidden) {
        const jobs = await listJobs(sessionId, abort.signal).catch(() => null);
        if (abort.signal.aborted) return;
        if (jobs) childJobs = jobs;
      }
      timer = setTimeout(refresh, 5000);
    };
    refresh();
    return () => {
      clearTimeout(timer);
      abort.abort();
    };
  });

  // Output arriving moves the view only for a reader who is at the end of it.
  $effect(() => {
    shown;
    if (pinned && !showingCode)
      tick().then(
        () => scroller && (scroller.scrollTop = scroller.scrollHeight),
      );
  });

  function scrolled() {
    if (scroller && !showingCode)
      pinned =
        scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight < 24;
  }

  async function stop() {
    if (stopping !== 'asking') {
      stopping = 'asking';
      setTimeout(() => stopping === 'asking' && (stopping = null), 3000);
      return;
    }
    stopping = 'stopping';
    problem = '';
    try {
      await stopJob(sessionId, jobId);
    } catch (error) {
      problem = String((error as Error).message ?? error);
    } finally {
      stopping = null;
    }
  }
</script>

<div class="terminal">
  <pre
    class="output nowheel"
    bind:this={scroller}
    onscroll={scrolled}>{#if showingCode}{#if autoCode}<span class="quiet"
          ><span aria-hidden="true">(・ω・)ﾉ</span> waiting for output…</span
        >{#if activeChildren.length}
          {#each activeChildren.slice(0, 3) as child (child.id)}<span
              class="quiet"
              >↳ {headline(child.command, child.kind)} · {outcome(
                child,
                now,
              )}</span
            >
          {/each}{#if activeChildren.length > 3}<span class="quiet"
              >… +{activeChildren.length - 3} more</span
            >
          {/if}{/if}

<span class="faded">{tail.source}</span>{:else}<span
          class="quiet"
          >cell source

</span>{tail.source}{/if}{:else}{#if tail.skipped}<span class="quiet"
          >… {tail.skipped.toLocaleString()} earlier bytes not shown
</span>{/if}{shown}{#if !shown && !tail.problem && !tail.done}<span
          class="quiet"
          ><span aria-hidden="true">(・ω・)ﾉ</span> waiting for output…</span
        >{:else if !shown && tail.done && !tail.problem}<span class="quiet"
          ><span aria-hidden="true">(・_・ )</span> this {tail.job?.kind ===
          'cell'
            ? 'cell'
            : 'job'} wrote nothing</span
        >{/if}{/if}</pre>
  <footer>
    <span
      class="status"
      class:failed={tail.job?.state === 'exited' &&
        (tail.job.exit_code !== 0 || tail.job.timed_out)}
    >
      {statusText}
    </span>
    {#if tail.problem || problem}<span
        class="problem"
        title={tail.problem || problem}
      >
        {tail.problem || problem}
      </span>{/if}
    <div class="actions">
      {#if hasSource && !autoCode}
        <Segmented
          label="show"
          size="sm"
          options={[
            { value: 'output', label: 'output' },
            { value: 'code', label: 'code' },
          ]}
          bind:value={
            () => (showCode ? 'code' : 'output'),
            (next) => (showCode = next === 'code')
          }
        />
      {/if}
      {#if tail.job?.state === 'running'}
        <Button
          variant="danger"
          size="sm"
          solid={stopping === 'asking'}
          busy={stopping === 'stopping'}
          onclick={stop}
        >
          {stopping === 'asking' ? 'stop it?' : 'stop'}
        </Button>
      {/if}
    </div>
  </footer>
</div>

<style>
  .terminal {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
  }
  /* The output is a code block filling the window: the well, code type. */
  .output {
    flex: 1;
    min-height: 0;
    margin: 0;
    padding: var(--space-5) var(--space-6);
    overflow: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
    color: var(--code-text);
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.6;
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    background: var(--well);
  }
  .quiet,
  .faded {
    color: var(--code-comment);
  }
  footer {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-5);
    min-height: 40px;
    padding: 0 var(--space-6);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: var(--surface);
    border-top: 1px solid var(--line);
  }
  .status {
    color: var(--muted);
    font-variant-numeric: tabular-nums;
  }
  .status.failed,
  .problem {
    color: var(--danger);
  }
  .problem {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .actions {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    margin-left: auto;
  }
</style>
