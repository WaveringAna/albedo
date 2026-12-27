<script lang="ts">
  import type { Artifact } from './api';
  import { sessionTarget } from './api/transport';
  import { mesh } from './pairing/mesh.svelte';
  import Icon from './ui/foundation/Icon.svelte';
  import Button from './ui/parts/Button.svelte';
  import Dialog from './ui/parts/Dialog.svelte';

  let {
    artifact,
    remove,
    refresh,
    onclose,
  }: {
    artifact: Artifact;
    remove: (artifact: Artifact) => Promise<void>;
    refresh: () => Promise<void>;
    onclose: () => void;
  } = $props();
  const home = $derived(mesh.label(sessionTarget(artifact.id).machine));
  let busy = $state(false);
  let problem = $state('');

  function close() {
    if (!busy) onclose();
  }

  async function submit() {
    if (busy) return;
    busy = true;
    try {
      if (problem) await refresh();
      else await remove(artifact);
    } catch {
      problem = problem
        ? "couldn't refresh the artifact list. try again."
        : `couldn't confirm that "${artifact.title}" was deleted. refresh the artifact list to check.`;
      return;
    } finally {
      busy = false;
    }
    close();
  }
</script>

<Dialog
  role="alertdialog"
  aria-labelledby="delete-artifact-title"
  aria-describedby="delete-artifact-warning"
  oncancel={close}
>
  {#snippet header()}
    <h2 id="delete-artifact-title">
      <Icon name="triangle-alert" />delete "{artifact.title}"?
    </h2>
    <p id="delete-artifact-warning">
      this permanently deletes all versions of the artifact{home
        ? ` on ${home}`
        : ''}.
    </p>
    {#if problem}<p class="problem" role="alert">{problem}</p>{/if}
  {/snippet}
  {#snippet footer()}
    <Button disabled={busy} autofocus onclick={close}>
      {problem ? 'close' : 'keep artifact'}
    </Button>
    <Button
      variant={problem ? 'default' : 'danger'}
      solid={!problem}
      {busy}
      onclick={submit}
    >
      {problem ? 'refresh artifact list' : 'delete artifact'}
    </Button>
  {/snippet}
</Dialog>

<style>
  h2 :global(.icon) {
    color: var(--danger);
  }
  .problem {
    margin-top: var(--space-3);
    color: var(--danger);
  }
</style>
