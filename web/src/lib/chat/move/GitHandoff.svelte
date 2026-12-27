<script lang="ts">
  import { onMount, untrack } from 'svelte';
  import { SvelteSet } from 'svelte/reactivity';
  import {
    gitStatus,
    prepareGitHandoff,
    uuidv7,
    type GitPlan,
    type GitStatus,
  } from '../../api';
  import Button from '../../ui/parts/Button.svelte';
  import Checkbox from '../../ui/parts/Checkbox.svelte';
  import Dialog from '../../ui/parts/Dialog.svelte';
  import Field from '../../ui/parts/Field.svelte';
  import Input from '../../ui/parts/Input.svelte';
  import { message, type CdQuestion } from '../cd.svelte';

  let { question, onclose }: { question: CdQuestion; onclose: () => void } =
    $props();
  let remote = $state('origin');
  let branch = $state(`albedo/${uuidv7().slice(-12)}`);
  let repo = $state('');
  let cwd = $state(untrack(() => question.destination[1]));
  let status = $state.raw<GitStatus>();
  let error = $state('');
  let reading = $state(false);
  let pushing = $state(false);
  const selected = new SvelteSet<string>();
  const controller = new AbortController();
  const validRemote = $derived(
    /^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$/.test(remote),
  );
  const review = $derived(status?.remote === remote ? status : undefined);
  const selectedCount = $derived(
    `${selected.size} selected change${selected.size === 1 ? '' : 's'}`,
  );
  const sameFolder = $derived(!!repo && repo === cwd);
  const plan = $derived.by((): GitPlan | undefined => {
    if (!review || !question.peerId) return;
    if (!repo.startsWith('/') || !cwd.startsWith('/')) return;
    if (sameFolder) return;
    if (!/^albedo\/[^\s:]+$/.test(branch)) return;
    return {
      remote,
      branch,
      repo,
      cwd,
      target: question.peerId,
      head: review.head,
      status_id: review.status_id,
      paths: [...selected],
    };
  });
  // Changing any field, file or reviewed snapshot invalidates the approval.
  let approved = $state.raw<GitPlan>();

  onMount(() => {
    void check();
    return () => controller.abort();
  });

  async function check() {
    reading = true;
    error = '';
    status = undefined;
    selected.clear();
    approved = undefined;
    try {
      status = await gitStatus(question.sessionId, remote, controller.signal);
    } catch (e) {
      error = message(e);
    } finally {
      reading = false;
    }
  }

  async function push() {
    if (!plan || approved !== plan || pushing) return;
    approved = undefined;
    pushing = true;
    error = '';
    try {
      const result = await prepareGitHandoff(question.sessionId, {
        ...plan,
        consent: true,
      });
      question.reviewCheckpoint(result);
      onclose();
    } catch (e) {
      error =
        `${message(e)} The session has not moved. ` +
        `Check ${remote}/${branch} and ${cwd} before trying again.`;
    } finally {
      pushing = false;
    }
  }
</script>

{#snippet files(label: string, paths: string[])}
  {#if paths.length}
    <strong>{label}</strong>
    {#each paths as path (path)}
      <Checkbox
        checked={selected.has(path)}
        disabled={pushing}
        onchange={(event) =>
          event.currentTarget.checked
            ? selected.add(path)
            : selected.delete(path)}
      >
        <code>{JSON.stringify(path).slice(1, -1)}</code>
      </Checkbox>
    {/each}
  {/if}
{/snippet}

<Dialog
  width="500px"
  sheet
  aria-label="Git checkpoint"
  oncancel={() => !pushing && onclose()}
>
  {#snippet header()}
    <h2>Prepare a Git checkpoint</h2>
    <p>
      Push a new branch and check it out on {question.host}. Confirm the session
      move separately.
    </p>
  {/snippet}

  <Field
    label="Git remote on both machines"
    error={validRemote ? '' : 'Use a configured remote name, not a URL.'}
  >
    {#snippet control({ id, describedby, invalid })}
      <div class="remote">
        <Input
          {id}
          mono
          bind:value={remote}
          disabled={reading || pushing}
          aria-describedby={describedby}
          aria-invalid={invalid}
        />
        <Button
          busy={reading}
          disabled={reading || pushing || !validRemote}
          onclick={check}
        >
          {review ? 'refresh' : 'check'}
        </Button>
      </div>
    {/snippet}
  </Field>
  {#if reading}
    <p role="status">Reading Git status…</p>
  {:else if review}
    <div role="status">
      <code>{review.cwd} · {review.head.slice(0, 12)}</code>
      <p>
        {review.dirty.length} changed · {review.untracked.length} untracked · {review.unpushed}
        unpushed {review.unpushed === 1 ? 'commit' : 'commits'}
      </p>
    </div>
    {#if review.dirty.length || review.untracked.length}
      <div class="files">
        {@render files('Changed', review.dirty)}
        {@render files('Untracked', review.untracked)}
      </div>
    {/if}
    <p class="hint">
      {selected.size
        ? 'Include working tree contents, not staged versions.'
        : 'Push HEAD only.'} Source files and index stay unchanged.
    </p>
    <Field label="Existing repository on {question.host}">
      {#snippet control({ id })}
        <Input
          {id}
          mono
          bind:value={repo}
          disabled={pushing}
          placeholder="/path/to/repo"
        />
      {/snippet}
    </Field>
    <Field
      label="New worktree on {question.host}"
      help="Use a new absolute path inside an existing folder."
      error={sameFolder
        ? 'Choose a different path from the existing repository.'
        : ''}
    >
      {#snippet control({ id, describedby, invalid })}
        <Input
          {id}
          mono
          bind:value={cwd}
          disabled={pushing}
          aria-invalid={invalid}
          aria-describedby={describedby}
        />
      {/snippet}
    </Field>
    <Field
      label="New branch"
      help="Use albedo/ followed by a new branch name. Existing branches cannot be replaced."
    >
      {#snippet control({ id, describedby })}
        <Input
          {id}
          mono
          bind:value={branch}
          maxlength={200}
          disabled={pushing}
          aria-describedby={describedby}
        />
      {/snippet}
    </Field>
    <Checkbox
      disabled={!plan || pushing}
      checked={!!plan && approved === plan}
      onchange={(event) =>
        (approved = event.currentTarget.checked ? plan : undefined)}
    >
      <span>
        Push HEAD, including unpushed commits{selected.size
          ? `, plus ${selectedCount}`
          : ''}, to <code>{remote}/{branch}</code>.
      </span>
    </Checkbox>
  {/if}
  {#if error}<p
      class="error"
      role="alert"
      {@attach (node) => {
        node.scrollIntoView({ block: 'nearest' });
      }}
    >
      {error}
    </p>{/if}
  {#snippet footer()}
    <Button variant="ghost" disabled={pushing} onclick={onclose}>back</Button>
    <Button
      variant="primary"
      busy={pushing}
      disabled={!plan || approved !== plan}
      onclick={push}
    >
      push & prepare
    </Button>
  {/snippet}
</Dialog>

<style>
  p {
    margin: 0;
  }
  code {
    font-family: var(--mono);
    white-space: pre-wrap;
  }
  .hint,
  .files,
  code {
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .hint {
    color: var(--muted);
  }
  .remote {
    display: flex;
    gap: var(--space-3);
  }
  .files {
    display: grid;
    gap: var(--space-3);
    max-height: 22dvh;
    overflow: auto;
    padding: var(--space-2);
  }
  .error {
    color: var(--danger);
  }
</style>
