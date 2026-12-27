<script lang="ts">
  import { sessionTarget } from '../../api/transport';
  import { mesh } from '../../pairing/mesh.svelte';
  import Button from '../../ui/parts/Button.svelte';
  import Checkbox from '../../ui/parts/Checkbox.svelte';
  import Dialog from '../../ui/parts/Dialog.svelte';
  import ProgressBar from '../../ui/parts/ProgressBar.svelte';
  import Segmented from '../../ui/parts/Segmented.svelte';
  import {
    daemonMachine,
    type ExportCategory,
    type ExportJob,
  } from '../../api';
  import {
    CATEGORY,
    duration,
    megabytes,
    omission,
    type ExportFlow,
  } from './exports.svelte';
  import type { Segment } from './export-rows';

  // /export: one button gets the model if it is missing and redacts a copy on
  // the daemon's machine; the person reads the copy, then saves it. Closing
  // the dialog leaves the export running.
  let {
    flow,
    title,
    onclose,
  }: { flow: ExportFlow; title: string; onclose: () => void } = $props();

  const home = $derived(sessionTarget(flow.sessionId).machine);
  const machine = $derived(home ? mesh.label(home) : daemonMachine());
  const model = $derived(flow.model);
  const job = $derived(flow.job);
  const missing = $derived(megabytes(model?.bytes_missing ?? 0));
  const total = $derived(megabytes(model?.bytes_total ?? 0));

  const heading = $derived(
    {
      choose: 'export this session',
      running: 'export this session',
      review: 'check the redacted copy',
      saved: 'export saved',
      failed: job?.error?.code.startsWith('download_')
        ? 'the download stopped'
        : 'the export stopped',
    }[flow.step],
  );
  const action = $derived(
    !missing
      ? 'redact and preview'
      : missing < total
        ? `finish download and redact · ${missing} MB`
        : `download model and redact · ${total} MB`,
  );
  const lead = $derived(
    {
      checking: 'checking the model',
      downloading: 'downloading the model',
      collecting: 'reading the session',
      scanning: 'finding secrets',
      packaging: 'putting the copy together',
    }[job?.phase ?? 'checking'],
  );
  const left = $derived(
    flow.left === null ? '' : `, about ${duration(flow.left)} left`,
  );
  const detail = $derived.by(() => {
    const progress = job?.progress;
    if (!progress?.total) return '';
    if (job?.phase === 'downloading')
      return `${megabytes(progress.done)} of ${megabytes(progress.total)} MB${left}`;
    if (job?.phase === 'scanning')
      return `${progress.done.toLocaleString()} of ${progress.total.toLocaleString()} characters${left}`;
    return '';
  });
  const shown = $derived(
    flow.category
      ? flow.rows.filter((row) =>
          row.findings.some((finding) => finding.category === flow.category),
        )
      : flow.rows,
  );
  const unmarked = $derived(
    flow.cut || flow.rows.some((row) => row.missed > 0),
  );

  /** Why the export stopped, and what to do about it. */
  function reason(of: ExportJob): string {
    const error = of.error;
    switch (error?.code) {
      case 'download_stopped':
        return 'Hugging Face stopped answering. What has arrived is kept, and the download goes on from there.';
      case 'disk_full':
        return error.bytes_needed !== undefined &&
          error.bytes_free !== undefined
          ? `The export needs ${megabytes(error.bytes_needed)} MB and ${machine} has ${megabytes(error.bytes_free)} MB free. Free up some space, then try again.`
          : `${machine} has too little free space. Free some up, then try again.`;
      case 'too_large':
      case 'trace_too_large':
        return of.scope === 'session'
          ? 'This session is too large to export. Try its latest turn.'
          : 'This turn is too large to export.';
      case 'interrupted':
        return 'albedo restarted during the export. Try again to start over.';
      case 'known_secret_survived':
        return 'One of albedo’s own credentials was still in the copy, so nothing was kept.';
    }
    const detail = error?.detail ?? 'the export failed';
    return `${detail[0]?.toUpperCase() ?? ''}${detail.slice(1)}.`;
  }

  /** A marker as a person reads it; the file holds `[REDACTED:email#1]`. */
  function marker(text: string, category: ExportCategory): string {
    const number = /^\[REDACTED:\w+#(\d+)\]$/.exec(text)?.[1];
    return number ? `[${CATEGORY[category]} ${number}]` : text;
  }

  function show(category: ExportCategory | null) {
    flow.category = flow.category === category ? null : category;
  }
</script>

{#snippet marked(
  segments: Segment[],
)}{#each segments as part, index (index)}{#if part.category}<mark
        title={CATEGORY[part.category]}
      >
        {marker(part.text, part.category)}
      </mark>{:else}{part.text}{/if}{/each}{/snippet}

<Dialog
  width={flow.step === 'review' ? '720px' : '460px'}
  sheet
  class="export"
  dismissible
  aria-labelledby="export-title"
  oncancel={onclose}
>
  {#snippet header()}
    <h2 id="export-title">{heading}</h2>
    <p>{title}</p>
  {/snippet}

  <div class="stack">
    {#if flow.opening}
      <p class="quiet" role="status">looking for the model…</p>
    {:else if flow.step === 'choose'}
      <Segmented
        label="what to export"
        bind:value={flow.scope}
        options={[
          { value: 'session', label: 'whole session' },
          { value: 'turn', label: 'latest turn' },
        ]}
      />
      <p>
        {flow.scope === 'session'
          ? 'Every message, thought and tool call.'
          : 'Everything from your last message on.'}
        You check the result before anything is saved.
      </p>
      {#if model && !model.runnable}
        <p class="problem" role="alert">
          This albedo build can’t run local models, so it can’t export yet.
        </p>
      {:else if model}
        <p class="quiet">
          {#if missing}
            A small model finds secrets and personal details on {machine}.
            {#if missing < total}{total - missing} of {total} MB is already here.{:else}It
              downloads once, from Hugging Face.{/if}
          {:else if model.owner === 'hugging_face'}
            Uses the model already in your Hugging Face cache, on {machine}.
          {:else}
            A small model finds secrets and personal details on {machine}.
          {/if}
          Your session is not sent anywhere.
        </p>
      {/if}
    {:else if flow.step === 'running'}
      <div class="run">
        <p class="lead" role="status">{lead}</p>
        <ProgressBar value={flow.share} label={lead} valuetext={detail} />
        <p class="quiet">{detail || ' '}</p>
      </div>
      <p class="quiet">
        You can close this and keep working. You’ll get a notice when the copy
        is ready.
      </p>
    {:else if flow.step === 'failed' && job}
      <p role="alert">{reason(job)}</p>
      <p class="quiet">Your session is unchanged.</p>
    {:else if flow.step === 'review' && job}
      <div class="kinds" role="group" aria-label="show">
        <Button
          size="sm"
          pressed={flow.category === null}
          onclick={() => show(null)}
        >
          all {job.findings.toLocaleString()}
        </Button>
        {#each job.categories as { category, count } (category)}
          <Button
            size="sm"
            pressed={flow.category === category}
            onclick={() => show(category)}
          >
            {CATEGORY[category]}
            {count.toLocaleString()}
          </Button>
        {/each}
      </div>
      {#if flow.previewProblem}
        <p class="problem" role="alert">{flow.previewProblem}</p>
        <Button onclick={flow.retryPreview}>try again</Button>
      {:else}
        <!-- svelte-ignore a11y_no_noninteractive_tabindex (a scrolling region must be reachable) -->
        <ol
          class="rows"
          aria-label="redacted copy"
          aria-busy={flow.reading}
          tabindex="0"
        >
          {#each shown as row (`${row.line}.${row.offset}`)}
            <li>
              <span class="kind">{row.line} · {row.kind}</span>
              {#each row.parts as part, index (index)}
                <div class="part">
                  {#if part.label.length}<span class="label">
                      {@render marked(part.label)}
                    </span>{/if}<span class="text">
                    {@render marked(part.text)}
                  </span>
                </div>
              {/each}
            </li>
          {:else}
            <li class="quiet">
              {flow.reading
                ? 'reading the copy…'
                : flow.category
                  ? 'None on this page.'
                  : 'This page is empty.'}
            </li>
          {/each}
        </ol>
      {/if}
      <div class="under">
        <p class="quiet">
          The file also holds ids, times and token counts.
          {#if job.omissions.length}Left out: {job.omissions
              .map((one) => omission(one.kind, one.count))
              .join(', ')}.{/if}
          {#if unmarked}Some redactions on this page are not highlighted.{/if}
        </p>
        {#if flow.page > 0 || flow.more}
          <div class="pages">
            <Button
              variant="ghost"
              size="sm"
              icon="chevron-left"
              label="previous page"
              disabled={flow.page === 0 || flow.reading}
              onclick={() => flow.turn(-1)}
            />
            <span class="quiet">page {flow.page + 1}</span>
            <Button
              variant="ghost"
              size="sm"
              icon="chevron-right"
              label="next page"
              disabled={!flow.more || flow.reading}
              onclick={() => flow.turn(1)}
            />
          </div>
        {/if}
      </div>
      <Checkbox
        bind:checked={flow.reviewed}
        disabled={!!flow.busy || !flow.rows.length}
        desc="The model can miss things. Only you know what is safe to share."
      >
        I’ve checked this copy
      </Checkbox>
    {:else}
      <p>
        The redacted copy is in your downloads as a zip. Nothing was uploaded.
      </p>
    {/if}
    {#if flow.problem}<p class="problem" role="alert">{flow.problem}</p>{/if}
  </div>

  {#snippet footer()}
    {#if flow.opening}
      <Button variant="ghost" onclick={onclose}>cancel</Button>
    {:else if flow.step === 'choose'}
      <Button variant="ghost" onclick={onclose}>cancel</Button>
      <Button
        variant="primary"
        disabled={!model?.runnable}
        busy={flow.busy === 'start'}
        onclick={flow.start}
      >
        {action}
      </Button>
    {:else if flow.step === 'running'}
      <Button
        variant="ghost"
        busy={flow.busy === 'cancel'}
        onclick={flow.cancel}
      >
        cancel export
      </Button>
      <Button variant="primary" onclick={onclose}>keep working</Button>
    {:else if flow.step === 'failed'}
      <Button variant="ghost" onclick={onclose}>not now</Button>
      <Button
        variant="primary"
        busy={flow.busy === 'start'}
        onclick={flow.start}
      >
        {job?.error?.code === 'download_stopped' ? 'resume' : 'try again'}
      </Button>
    {:else if flow.step === 'review'}
      <Button
        variant="ghost"
        busy={flow.busy === 'discard'}
        onclick={flow.discard}
      >
        discard
      </Button>
      <Button
        variant="primary"
        disabled={!flow.reviewed}
        busy={flow.busy === 'approve'}
        onclick={flow.approve}
      >
        approve and save
      </Button>
    {:else}
      <Button variant="ghost" busy={flow.busy === 'save'} onclick={flow.save}>
        save again
      </Button>
      <Button variant="primary" onclick={onclose}>done</Button>
    {/if}
  {/snippet}
</Dialog>

<style>
  /* A long label takes its own row on a phone. */
  :global(.export footer) {
    flex-wrap: wrap-reverse;
  }
  :global(.export footer .btn) {
    min-width: max-content;
  }
  .stack {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
  }
  p {
    margin: 0;
  }
  .quiet {
    color: var(--muted);
    font-variant-numeric: tabular-nums;
  }
  .lead {
    font-weight: var(--weight-medium);
  }
  .run {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
  }
  .problem {
    padding: var(--space-4) var(--space-5);
    color: var(--danger);
    background: var(--danger-soft);
    border-radius: var(--r-md);
  }
  .kinds {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-3);
  }
  .rows {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
    max-height: 44dvh;
    margin: 0;
    padding: var(--space-5);
    overflow: auto;
    list-style: none;
    background: var(--well);
    border-radius: var(--r-md);
  }
  .rows[aria-busy='true'] {
    opacity: 0.6;
  }
  .kind {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .part {
    display: flex;
    flex-wrap: wrap;
    column-gap: var(--space-4);
  }
  .label {
    color: var(--muted);
  }
  .text {
    min-width: 0;
    white-space: pre-wrap;
    overflow-wrap: anywhere;
  }
  .under {
    display: flex;
    gap: var(--space-5);
    align-items: center;
    justify-content: space-between;
  }
  .pages {
    display: flex;
    flex: none;
    gap: var(--space-3);
    align-items: center;
  }
  mark {
    padding: 0 var(--space-2);
    color: var(--accent);
    background: var(--accent-soft);
    border-radius: var(--r-xs);
  }
</style>
