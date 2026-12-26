<script lang="ts">
  import SettingsEmpty from './SettingsEmpty.svelte';
  import SettingsPane from './SettingsPane.svelte';
  import Button from '../ui/parts/Button.svelte';
  import {
    ApiError,
    daemonMachine,
    readExportModel,
    removeExportModel,
    type ExportModel,
  } from '../api';
  import { megabytes } from '../sessions/export/exports.svelte';

  // The models albedo runs on the daemon's own machine. The Hugging Face
  // cache folder is a declared field, which the shared editor shows below.
  let {
    active = true,
    onopen,
  }: { active?: boolean; onopen?: (section: 'extensions') => void } = $props();

  let model = $state.raw<ExportModel | null>(null);
  let off = $state(false);
  let busy = $state(false);
  let problem = $state('');
  const total = $derived(megabytes(model?.bytes_total ?? 0));
  const held = $derived(total - megabytes(model?.bytes_missing ?? 0));
  const status = $derived(
    model?.state === 'ready'
      ? model.owner === 'hugging_face'
        ? `${total} MB, in your Hugging Face cache. albedo only reads it.`
        : `${total} MB, downloaded by albedo.`
      : model?.state === 'partial'
        ? `${held} of ${total} MB downloaded. The next export finishes it.`
        : `Not downloaded. The first export gets it, ${total} MB.`,
  );

  $effect(() => {
    if (!active) return;
    const read = new AbortController();
    readExportModel(read.signal).then(
      (found) => {
        if (read.signal.aborted) return;
        model = found;
        off = false;
        problem = '';
      },
      (error) => {
        if (read.signal.aborted) return;
        off = error instanceof ApiError && error.status === 404;
        problem = off ? '' : String((error as Error).message ?? error);
      },
    );
    return () => read.abort();
  });

  async function remove() {
    busy = true;
    problem = '';
    try {
      model = await removeExportModel();
    } catch (error) {
      problem = String((error as Error).message ?? error);
    } finally {
      busy = false;
    }
  }
</script>

<SettingsPane>
  {#if off}
    <SettingsEmpty
      title="export is off"
      description="Turn on the export extension to use a local model."
      action="open extensions"
      onclick={onopen && (() => onopen('extensions'))}
    />
  {:else if model}
    <div class="row">
      <div>
        <p class="name">secrets model</p>
        <p class="quiet">{status}</p>
        <p class="quiet">
          Finds secrets and personal details in exports, on {daemonMachine()}.
        </p>
      </div>
      {#if model.owner === 'albedo'}
        <Button {busy} onclick={remove}>remove</Button>
      {/if}
    </div>
  {/if}
  {#if problem}<p class="problem" role="alert">{problem}</p>{/if}
</SettingsPane>

<style>
  p {
    margin: 0;
  }
  .row {
    display: flex;
    gap: var(--space-6);
    align-items: center;
    justify-content: space-between;
  }
  .name {
    font-weight: var(--weight-medium);
  }
  .quiet {
    color: var(--muted);
  }
  .problem {
    color: var(--danger);
  }
</style>
