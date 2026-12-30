<!-- What goes along when a session moves to another linked computer, and where it lands. -->
<script lang="ts">
  import Button from '../../ui/parts/Button.svelte';
  import Checkbox from '../../ui/parts/Checkbox.svelte';
  import ChoiceCards from '../../ui/parts/ChoiceCards.svelte';
  import Dialog from '../../ui/parts/Dialog.svelte';
  import Field from '../../ui/parts/Field.svelte';
  import Input from '../../ui/parts/Input.svelte';
  import Loading from '../../ui/parts/Loading.svelte';
  import ProgressBar from '../../ui/parts/ProgressBar.svelte';
  import Select from '../../ui/parts/Select.svelte';
  import { homePath } from '../../ui/format';
  import type { Bring, SessionMove } from './move.svelte';

  let {
    move,
    running,
    from,
    onopen,
    onclose,
  }: {
    move: SessionMove;
    running: boolean;
    /** The computer it leaves. */
    from: string;
    /** Opens the moved session; absent when this client can't reach its new home. */
    onopen?: () => void;
    onclose: () => void;
  } = $props();

  const q = $derived(move.question);
  const repo = $derived(move.bring === 'repo');
  const context = [
    { name: 'message-square' as const },
    { name: 'book-open' as const },
    { name: 'terminal' as const },
  ];
  let changing = $state(false);
  const asking = $derived(q.phase === 'asking');
  const checking = $derived(asking && (move.reading || q.checking));
  const lands = $derived(homePath(q.destination[1]));
  const problem = $derived(
    move.failure ||
      (checking || q.canMove || (q.busy && running) ? '' : q.unavailable),
  );

  const count = (n: number, one: string, many = `${one}s`) =>
    `${n} ${n === 1 ? one : many}`;
  /** What goes with the branch, or '' when that is only the commit it is on. */
  const cargo = $derived(
    [
      move.status?.unpushed
        ? count(move.status.unpushed, 'unpushed commit')
        : '',
      move.selected.size ? count(move.selected.size, 'changed file') : '',
    ]
      .filter(Boolean)
      .join(' and '),
  );
  const staying = $derived(
    move.status
      ? move.status.dirty.length +
          move.status.untracked.length -
          move.selected.size
      : 0,
  );

  const action = $derived.by(() => {
    if (running) return 'move after this turn';
    if (move.pushing) return move.copy ? 'pushing…' : 'pushing and cloning…';
    if (q.busy) return 'check again';
    return repo && !q.checkpoint ? 'push and move' : 'move';
  });

  /** Esc while the daemon moves it only puts the box away. */
  function dismiss() {
    if (q.phase === 'moving') q.hidden = true;
    else if (!move.pushing) onclose();
  }

  function confirm() {
    if (running) move.queued = true;
    else if (q.busy) void q.recheck();
    else void move.go();
  }
</script>

{#snippet picks(paths: string[])}
  {#each paths as path (path)}
    <Checkbox
      checked={move.selected.has(path)}
      onchange={(event) =>
        event.currentTarget.checked
          ? move.selected.add(path)
          : move.selected.delete(path)}
    >
      <code>{path}</code>
    </Checkbox>
  {/each}
{/snippet}

<Dialog
  width="520px"
  sheet
  aria-labelledby="move-title"
  focus="[aria-checked='true']"
  oncancel={dismiss}
>
  {#snippet header()}
    {#if q.phase === 'moving'}
      <h2 id="move-title">moving to {move.to.name}</h2>
      <p role="status">{q.progress}</p>
    {:else if q.phase === 'moved'}
      <h2 id="move-title">on {move.to.name} now</h2>
      <p role="status">
        it works in <b>{lands}</b>. the copy on {from} is read-only.
      </p>
    {:else if q.phase === 'failed'}
      <h2 id="move-title">it didn’t move</h2>
      <p>the session is still on {from}, as it was.</p>
    {:else}
      <h2 id="move-title">move to {move.to.name}</h2>
      <p>the conversation, memory and python go either way.</p>
    {/if}
  {/snippet}

  {#if q.phase === 'moving'}
    <ProgressBar
      label="moved to {move.to.name}"
      value={q.share}
      valuetext={q.progress}
    />
  {:else if q.phase === 'moved'}
    {#if q.move?.lost.length}
      <p class="hint">not restored there: {q.move.lost.join(', ')}</p>
    {/if}
  {:else if q.phase === 'failed'}
    <p class="problem" role="alert">{q.failure}</p>
    {#if q.words}<p class="hint">{q.words}</p>{/if}
    {#if q.checkpoint}
      <p class="hint">
        {q.checkpoint.branch} is already pushed and checked out in {lands}.
        trying again uses it.
      </p>
    {/if}
  {:else if checking}
    <Loading>looking at {move.to.name}…</Loading>
  {:else}
    <ChoiceCards
      label="what goes along"
      disabled={move.pushing || !!q.checkpoint}
      bind:value={() => move.bring, (value: Bring) => (move.bring = value)}
      options={[
        {
          value: 'context',
          label: 'just the context',
          icons: context,
          desc: move.copy
            ? 'work in the copy already there. your files stay here.'
            : 'your files stay here.',
        },
        {
          value: 'repo',
          label: 'context and repo',
          icons: [...context, { name: 'git-branch', lead: true }],
          desc: move.canBring
            ? move.copy
              ? 'carry this branch to a new worktree there.'
              : `carry this branch. ${move.to.name} clones the repo first.`
            : move.refusal,
          disabled: !move.canBring,
        },
      ]}
    />
    <p class="plan">
      {#if q.checkpoint}
        <b>{q.checkpoint.branch}</b>
        is pushed and checked out in
        <b>{homePath(q.checkpoint.cwd)}</b>.
      {:else if repo}
        opens in <b>{homePath(move.checkout)}</b> on a new branch,
        <b>{move.branch}</b>{cargo ? `, with ${cargo}` : ''}. it’s pushed to {move
          .status?.remote}.
        {#if staying}{count(staying, 'other file')}
          {staying === 1 ? 'stays' : 'stay'} here.{/if}
      {:else}
        opens in <b>{homePath(move.folder)}</b>{#if move.copy?.branch}, which is
          on <b>{move.copy.branch}</b>{/if}.
      {/if}
      {#if !changing && !q.checkpoint}
        <Button size="sm" variant="ghost" onclick={() => (changing = true)}>
          change
        </Button>
      {/if}
    </p>
    {#if changing && !q.checkpoint}
      {#if repo}
        <Field label={move.copy ? 'new worktree' : 'new clone'}>
          {#snippet control({ id })}
            <Input {id} mono bind:value={move.checkout} />
          {/snippet}
        </Field>
        <Field label="new branch" help="starts with albedo/">
          {#snippet control({ id, describedby })}
            <Input
              {id}
              mono
              bind:value={move.branch}
              aria-describedby={describedby}
            />
          {/snippet}
        </Field>
        {#if move.changed.length || move.added.length}
          <div class="files" role="group" aria-label="files that go">
            {@render picks(move.changed)}
            {@render picks(move.added)}
            {#if move.status?.kept.length}
              <p class="hint">
                {count(
                  move.status.kept.length,
                  'private file or link',
                  'private files or links',
                )}
                can’t go.
              </p>
            {/if}
          </div>
        {/if}
      {:else}
        <Field label="folder on {move.to.name}">
          {#snippet control({ id })}
            <Input {id} mono bind:value={move.folder} />
          {/snippet}
        </Field>
      {/if}
    {/if}
    {#each q.picks as run (run.session_id)}
      <Field label="{run.name} runs there on" help={run.reason ?? undefined}>
        {#snippet control({ id, describedby })}
          <Select
            {id}
            aria-describedby={describedby}
            bind:value={q.profiles[run.session_id]}
          >
            {#each run.alternatives as profile (profile)}
              <option value={profile}>{profile}</option>
            {/each}
          </Select>
        {/snippet}
      </Field>
    {/each}
    {#if q.waiting}<p class="hint">{q.waiting}</p>{/if}
    {#if problem}
      <p class="problem" role="alert">{problem}</p>
      {#if !move.failure && q.words}<p class="hint">{q.words}</p>{/if}
    {/if}
  {/if}

  {#snippet footer()}
    {#if q.phase === 'moving'}
      <Button variant="ghost" onclick={dismiss}>hide</Button>
    {:else if q.phase === 'moved'}
      <Button variant="ghost" onclick={onclose}>close</Button>
      {#if onopen}
        <Button variant="primary" onclick={onopen}>
          open on {move.to.name}
        </Button>
      {/if}
    {:else if q.phase === 'failed'}
      <Button variant="ghost" onclick={onclose}>close</Button>
      <Button variant="primary" onclick={() => q.begin()}>try again</Button>
    {:else}
      <Button variant="ghost" disabled={move.pushing} onclick={dismiss}>
        cancel
      </Button>
      <Button
        variant="primary"
        busy={move.pushing}
        disabled={checking || !move.ready || move.pushing}
        onclick={confirm}
      >
        {action}
      </Button>
    {/if}
  {/snippet}
</Dialog>

<style>
  p {
    margin: 0;
  }
  b {
    color: var(--text);
    font-weight: var(--weight-medium);
  }
  .plan {
    color: var(--muted);
    line-height: 1.5;
  }
  .files {
    display: grid;
    gap: var(--space-3);
    max-height: 22dvh;
    overflow: auto;
    padding: var(--space-2);
  }
  code {
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    overflow-wrap: anywhere;
  }
  .hint {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .problem {
    color: var(--danger);
  }
</style>
