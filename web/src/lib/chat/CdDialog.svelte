<script lang="ts">
  import { copyText } from '../api';
  import { clock, motion } from '../transcript/live.svelte';
  import { frames } from '../transcript/moods';
  import { prefs } from '../ui/prefs.svelte';
  import { NOTE, QUESTION, type CdQuestion } from './move/cd.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Dialog from '../ui/parts/Dialog.svelte';
  import GitHandoff from './move/GitHandoff.svelte';

  // The /cd question for a folder on another host, centred over the page
  // like the terminal's box: ↑ ↓ move the highlight between yes, the
  // profile lines of a session that runs there only on another profile,
  // and no; Enter does the highlighted one (on a profile line it picks that
  // profile), Esc changes nothing, or, once yes is
  // moving, puts the box away while the daemon goes on. At the checklist
  // Enter disarms everything listed and finishes the move; Esc is later.
  let {
    question,
    picked = false,
    onno,
    onclose,
  }: {
    question: CdQuestion;
    /** Picked from the composer, so the box is not an answer to a typed /cd. */
    picked?: boolean;
    /** No: move only the kernel, as /cd always did. */
    onno: () => void;
    onclose: () => void;
  } = $props();

  let dialog = $state<HTMLDialogElement>();
  const q = $derived(question);
  const listing = $derived(q.phase === 'checklist' || q.phase === 'finishing');
  const animating = $derived(
    q.checking ||
      q.phase === 'moving' ||
      q.phase === 'finishing' ||
      (q.phase === 'checklist' && !q.move && !q.failure),
  );
  const animated = $derived(
    animating && !q.hidden && prefs.animateFaces && !motion.reduced,
  );
  const offerGit = $derived(q.canMove && q.peerId && !q.checkpoint);
  let preparing = $state(false);
  let copied = $state('');
  const face = $derived.by(() => {
    const shown = frames(
      'connecting',
      [...q.host].reduce((sum, char) => sum * 31 + char.charCodeAt(0), 7),
    );
    return shown[(animated ? clock.tick : 0) % shown.length];
  });

  $effect(() => {
    if (animated) return clock.use();
  });
  // A box put away comes back when the move settles.
  $effect(() => {
    if (!dialog) return;
    if (q.hidden && dialog.open) dialog.close();
    else if (!q.hidden && !dialog.open) dialog.showModal();
  });

  function act() {
    if (q.phase === 'asking') {
      const option = q.options[q.option - 1];
      if (option) q.pick(option.session, option.profile);
      else if (q.yes && q.canMove) void q.begin();
      else if (q.meshOnly) onclose();
      else onno();
    } else if (q.phase === 'failed') void q.begin();
    else if (q.phase === 'checklist') void (q.move ? q.finish() : q.reread());
    else if (q.phase === 'moved') onclose();
  }

  /** Esc while the move goes on, or at the checklist (later), only hides the box. */
  function dismiss() {
    if (q.phase === 'moving' || listing) q.hidden = true;
    else onclose();
  }

  async function copy(url: string) {
    await copyText(url);
    copied = url;
    setTimeout(() => copied === url && (copied = ''), 1400);
  }

  function keydown(event: KeyboardEvent) {
    const key = event.key;
    if (key === 'Tab' && (offerGit || q.checkpoint)) return;
    // Enter on a footer button is that button's; anywhere else it does the highlighted line.
    if (q.phase === 'asking' && ['ArrowUp', 'ArrowDown', 'Tab'].includes(key))
      q.step(key === 'ArrowUp' || (key === 'Tab' && event.shiftKey) ? -1 : 1);
    else if (
      key === 'Enter' &&
      !event.isComposing &&
      !(event.target as HTMLElement).closest('footer, .copy, .git')
    )
      act();
    else if (key !== 'Escape') return;
    else dismiss();
    event.preventDefault();
    event.stopPropagation();
  }

  const verb = $derived.by(() => {
    if (q.phase === 'failed' || (q.phase === 'checklist' && q.failure))
      return 'retry';
    if (q.phase === 'finishing')
      return q.bindings.length ? 'disarming…' : 'finishing…';
    if (listing)
      return q.bindings.length
        ? 'disarm all and finish the move'
        : 'finish the move';
    if (q.phase === 'moved') return 'close';
    if (q.option) return 'pick';
    if (q.yes) return 'move';
    return q.meshOnly ? 'stay' : 'cd';
  });

  // The focus stays on the highlighted line, so the keys and the ring agree.
  $effect(() => {
    if (q.phase === 'asking' && !q.hidden)
      dialog
        ?.querySelector<HTMLElement>(
          `[data-choice="${q.option || (q.yes ? 'yes' : 'no')}"]`,
        )
        ?.focus();
    else if (q.phase === 'checklist' && !q.hidden)
      dialog
        ?.querySelector<HTMLElement>("footer [data-variant='primary']")
        ?.focus();
  });
</script>

<Dialog
  bind:element={dialog}
  width="480px"
  sheet
  aria-label={picked ? `move to ${q.host}` : '/cd'}
  oncancel={dismiss}
  onkeydown={keydown}
  onclick={(event) =>
    event.target === dialog &&
    q.phase !== 'moving' &&
    q.phase !== 'finishing' &&
    dismiss()}
>
  {#snippet header()}
    <div class="where">
      {#if !picked}<span class="title">/cd</span>{/if}<span
        class="target"
        title={q.target}
      >
        {q.checkpoint ? `${q.host}:${q.checkpoint.cwd}` : q.target}
      </span>
    </div>
    {#if listing || q.phase === 'moved'}
      <h2 class="question">{q.host} runs this session now</h2>
      {#if listing}<p class="note">
          This copy stays live until what still fires here is disarmed.
          Finishing disarms all of it and leaves a read-only record here.
        </p>{/if}
    {:else}
      <h2 class="question">{QUESTION}</h2>
      {#if !q.meshOnly}<p class="note">{NOTE}</p>{/if}
    {/if}
  {/snippet}
  {#if q.checkpoint}
    <p class="faint receipt" role="status">
      Pushed <code>{q.checkpoint.remote}/{q.checkpoint.branch}</code> and
      checked out
      <code>{q.checkpoint.commit.slice(0, 12)}</code> in
      <code>{q.checkpoint.cwd}</code>
      on {q.host}.
      {#if q.phase === 'asking'}Closing leaves the branch and worktree in place.{/if}
    </p>
  {/if}
  <div class="box">
    {#if q.phase === 'asking'}
      <div class="choices" role="radiogroup" aria-label="move the agent">
        <button
          type="button"
          role="radio"
          data-choice="yes"
          tabindex={q.yes ? 0 : -1}
          class="choice"
          class:on={q.yes}
          aria-checked={q.yes}
          aria-disabled={!q.canMove}
          onclick={() =>
            q.canMove &&
            (q.yes
              ? act()
              : ((q.touched = true), (q.yes = true), (q.option = 0)))}
        >
          <span class="mark" aria-hidden="true">{q.yes ? '›' : ''}</span>
          <span class="label">yes</span>
          {#if q.checking}
            <span class="aside">
              checking {q.host} <span class="face">{face}</span>
            </span>
          {:else if !q.canMove}
            <span class="aside">unavailable</span>
          {/if}
          {#if q.checking}
            <span class="detail"></span>
          {:else if q.canMove}
            <span class="detail">{q.facts}</span>
            {#if q.waiting}<span class="detail read">{q.waiting}</span>{/if}
          {:else}
            <span class="detail reason" class:read={!!q.words}>
              {q.unavailable}
            </span>
            {#if q.words}<span class="detail words">{q.words}</span>{/if}
          {/if}
        </button>
        {#each q.picks as run (run.session_id)}
          <div
            class="pick"
            role="radiogroup"
            aria-label="profile for {run.name} on {q.host}"
          >
            <span class="who">{run.name} · {run.model}</span>
            <span class="detail">{run.reason}; run it there on</span>
            {#each run.alternatives as profile (profile)}
              {@const n =
                q.options.findIndex(
                  (o) => o.session === run.session_id && o.profile === profile,
                ) + 1}
              {@const picked = q.profiles[run.session_id] === profile}
              <button
                type="button"
                role="radio"
                data-choice={n}
                tabindex={q.option === n ? 0 : -1}
                class="choice option"
                class:on={q.option === n}
                class:picked
                aria-checked={picked}
                onclick={() => q.pick(run.session_id, profile)}
              >
                <span class="mark" aria-hidden="true">
                  {q.option === n ? '›' : ''}
                </span>
                <span class="label">
                  <span class="dot" aria-hidden="true">
                    {picked ? '●' : '○'}
                  </span>{profile}
                </span>
              </button>
            {/each}
          </div>
        {/each}
        <button
          type="button"
          role="radio"
          data-choice="no"
          tabindex={q.yes || q.option ? -1 : 0}
          class="choice"
          class:on={!q.yes && !q.option}
          aria-checked={!q.yes && !q.option}
          onclick={() =>
            !q.yes && !q.option
              ? act()
              : ((q.touched = true), (q.yes = false), (q.option = 0))}
        >
          <span class="mark" aria-hidden="true">
            {q.yes || q.option ? '' : '›'}
          </span>
          <span class="label">no</span>
        </button>
      </div>
      {#if offerGit}
        <div class="git">
          <span class="faint">Workspace files stay here.</span>
          <Button size="sm" onclick={() => (preparing = true)}>
            Prepare Git checkpoint…
          </Button>
        </div>
      {:else if q.checkpoint && !q.checking && !q.canMove}
        <div class="git">
          <Button onclick={() => q.reviewCheckpoint()}>Retry move check</Button>
        </div>
      {/if}
    {:else if q.phase === 'moving'}
      <div class="state" role="status">
        <p>
          <span class="lead">moving to {q.host}</span>
          <span class="face">{face}</span>
        </p>
        <div class="bar" class:unknown={q.share === null}>
          <span style:width="{(q.share ?? 0.3) * 100}%"></span>
        </div>
        <p class="faint">{q.progress}</p>
      </div>
    {:else if listing}
      {#if !q.move}
        <div class="state" role="status">
          {#if q.failure}<p class="error">{q.failure}</p>{:else}<p>
              <span class="lead">reading the checklist</span>
              <span class="face">{face}</span>
            </p>{/if}
        </div>
      {:else}
        {#if q.bindings.length}
          <ul class="bindings" aria-label="disarmed when the move finishes">
            {#each q.bindings as binding (`${binding.kind}:${binding.id}`)}
              <li>
                <span class="kind">{binding.kind}</span>
                <span class="label">{binding.label}</span>
                {#if binding.status !== 'pending'}<span
                    class="status {binding.status}"
                  >
                    {binding.status === 'disarmed' ? '✓ disarmed' : '✗ failed'}
                  </span>{/if}
                {#if binding.detail}<span class="detail">
                    {binding.detail}
                  </span>{/if}
                {#if binding.old_url}<span class="url">
                    <span class="tag">was</span><code>{binding.old_url}</code>
                  </span>{/if}
                {#if binding.new_url}
                  {@const url = binding.new_url}
                  <span class="url">
                    <span class="tag">re-point to</span><code>
                      {url}
                    </code><Button
                      variant="ghost"
                      size="sm"
                      class="copy"
                      onclick={() => copy(url)}
                    >
                      {copied === url ? 'copied' : 'copy'}
                    </Button>
                  </span>
                {/if}
                {#if binding.error}<span class="detail reason">
                    {binding.error}
                  </span>{/if}
              </li>
            {/each}
          </ul>
        {:else}
          <p class="faint tail">
            nothing here still fires for this session; finishing marks this copy
            moved.
          </p>
        {/if}
        {#if q.move.lost.length}
          <p class="faint tail">notes from {q.host}</p>
          <ul class="notes" aria-label="notes from {q.host}">
            {#each q.move.lost as note, i (i)}<li>{note}</li>{/each}
          </ul>
        {/if}
        {#if q.phase === 'finishing'}
          <p class="faint tail" role="status">
            disarming here <span class="face">{face}</span>
          </p>
        {:else if q.failure}
          <p class="error tail" role="alert">{q.failure}</p>
        {/if}
      {/if}
    {:else if q.phase === 'moved'}
      <div class="state" role="status">
        <p>
          <span class="ok">moved</span>
          <span class="lead">to {q.host} · {q.target}</span>
        </p>
        <p class="faint">
          open it there: <code>albedo web</code> on {q.host}{q.move?.target_home
            ? ` (albedo home ${q.move.target_home})`
            : ''}
        </p>
        {#if q.move?.lost.length}<p class="faint">
            not restored: {q.move.lost.join(', ')}
          </p>{/if}
      </div>
    {:else}
      <div class="state" role="alert">
        <p class="error">{q.failure}</p>
        <p class="faint">the session stays here, as it was.</p>
        {#if q.words}<p class="faint words">{q.words}</p>{/if}
      </div>
    {/if}
  </div>
  {#snippet footer()}
    {#if q.phase === 'moving'}
      <Button variant="ghost" onclick={dismiss}>
        hide<span class="why">· the move goes on</span><kbd>esc</kbd>
      </Button>
    {:else if listing}
      <Button variant="ghost" onclick={dismiss}>
        {q.phase === 'finishing' ? 'hide' : 'later'}<kbd>esc</kbd>
      </Button>
      <Button
        variant="primary"
        disabled={q.phase === 'finishing'}
        onclick={act}
      >
        {verb}<kbd>↵</kbd>
      </Button>
    {:else}
      {#if q.phase !== 'moved'}
        <Button variant="ghost" onclick={dismiss}>
          {q.phase === 'failed' ? 'close' : 'cancel'}<kbd>esc</kbd>
        </Button>
      {/if}
      <Button variant="primary" onclick={act}>
        {verb}<kbd>↵</kbd>
      </Button>
    {/if}
  {/snippet}
</Dialog>

{#if preparing}
  <GitHandoff question={q} onclose={() => (preparing = false)} />
{/if}

<style>
  /* The box reads at the large size; the Dialog part draws the shell. */
  .box,
  .note {
    font-size: calc(var(--type-lg) * var(--ui-scale));
    line-height: 1.45;
  }
  .box {
    display: flex;
    flex-direction: column;
  }
  .git {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3);
    margin-top: var(--space-4);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .receipt {
    overflow-wrap: anywhere;
  }
  .where {
    display: flex;
    align-items: baseline;
    gap: 10px;
    min-width: 0;
    margin-bottom: var(--space-2);
  }
  .title {
    flex: none;
    font: var(--weight-strong) calc(var(--type-md) * var(--ui-scale))
      var(--mono);
  }
  .target {
    min-width: 0;
    overflow: hidden;
    color: var(--muted);
    font: calc(var(--type-md) * var(--ui-scale)) var(--mono);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  p {
    margin: 0;
  }
  .question {
    font-weight: var(--weight-strong);
    line-height: 1.45;
    text-wrap: balance;
  }
  .note,
  .faint {
    color: var(--muted);
  }
  .note {
    text-wrap: pretty;
  }

  .choices {
    display: grid;
    gap: var(--space-1);
    margin: 0 calc(-1 * var(--space-4));
  }
  .choice {
    display: grid;
    grid-template-columns: 14px auto 1fr;
    column-gap: 4px;
    align-items: baseline;
    min-height: var(--h-md);
    padding: 6px var(--space-4);
    color: var(--muted);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  .choice:hover:not([aria-disabled='true']) {
    background: var(--hover);
  }
  .choice.on {
    color: var(--accent);
    background: var(--accent-soft);
  }
  .choice[aria-disabled='true'] {
    cursor: default;
  }
  .choice[aria-disabled='true'] .label {
    color: var(--faint);
  }
  .choice:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  .mark {
    font-weight: var(--weight-medium);
  }
  .label {
    font-weight: var(--weight-medium);
  }
  .aside {
    justify-self: start;
    margin-left: 10px;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .detail {
    grid-column: 2 / -1;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .detail:empty {
    display: none;
  }
  /* A reading of the daemon's words, which follow it smaller and fainter. */
  .detail.read {
    color: var(--muted);
  }
  .words {
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    overflow-wrap: anywhere;
  }
  p.words {
    margin-top: 8px;
  }
  .pick {
    display: grid;
    margin: 6px 0 4px 18px;
  }
  .pick > .who,
  .pick > .detail {
    grid-column: auto;
    padding: 0 8px;
  }
  .who {
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .option {
    padding-block: 3px;
  }
  .option .label {
    font-weight: var(--weight-medium);
  }
  .option.picked:not(.on) .label {
    color: var(--text);
  }
  .dot {
    display: inline-block;
    width: 1.3em;
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .face {
    color: var(--accent);
    font-family: var(--face);
    white-space: pre;
  }

  .state {
    display: grid;
    gap: var(--space-3);
  }
  .lead {
    color: var(--muted);
  }
  .ok {
    color: var(--success);
    font-weight: var(--weight-strong);
  }
  .error {
    color: var(--danger);
    overflow-wrap: anywhere;
  }
  code {
    font: calc(var(--type-md) * var(--ui-scale)) var(--mono);
  }
  .bar {
    height: 4px;
    overflow: hidden;
    background: var(--field);
    border-radius: var(--r-full);
  }
  .bar span {
    display: block;
    height: 100%;
    background: var(--accent);
    border-radius: var(--r-full);
    transition: width 300ms ease;
  }
  .bar.unknown span {
    animation: sweep 1.4s ease-in-out infinite;
  }
  @keyframes sweep {
    from {
      transform: translateX(-100%);
    }
    to {
      transform: translateX(340%);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .bar.unknown span {
      animation: none;
    }
  }

  .bindings {
    display: grid;
    gap: var(--space-1);
    max-height: min(46vh, 360px);
    margin: 0 calc(-1 * var(--space-4));
    padding: 0;
    overflow-y: auto;
    list-style: none;
  }
  .bindings li {
    display: grid;
    grid-template-columns: calc(64px * var(--ui-scale)) 1fr auto;
    column-gap: 8px;
    align-items: baseline;
    padding: 6px var(--space-4);
    border-radius: var(--r-md);
  }
  .bindings li:nth-child(odd) {
    background: var(--field);
  }
  .kind {
    color: var(--muted);
    font: calc(var(--type-sm) * var(--ui-scale)) var(--mono);
  }
  .bindings .label {
    min-width: 0;
    overflow-wrap: anywhere;
  }
  .status {
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
  }
  .status.disarmed {
    color: var(--success);
  }
  .status.failed {
    color: var(--danger);
  }
  .bindings .detail,
  .url {
    grid-column: 2 / -1;
  }
  .url {
    display: flex;
    align-items: baseline;
    gap: 6px;
    min-width: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .url code {
    min-width: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    overflow-wrap: anywhere;
  }
  .tag {
    flex: none;
    min-width: calc(64px * var(--ui-scale));
  }
  .url :global(.copy) {
    margin-inline-start: auto;
  }
  .bindings .reason {
    color: var(--danger);
  }
  .tail {
    margin-top: 12px;
  }
  .notes {
    display: grid;
    gap: 4px;
    max-height: min(24vh, 180px);
    margin: 6px 0 0;
    padding-left: 18px;
    overflow-y: auto;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    overflow-wrap: anywhere;
  }

  .why {
    color: var(--muted);
    font-weight: var(--weight-regular);
  }

  @media (max-width: 760px) {
    .url {
      flex-wrap: wrap;
      row-gap: 0;
    }
    .url code {
      flex-basis: 100%;
      order: 1;
    }
  }
</style>
