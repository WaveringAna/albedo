<script lang="ts">
  import Button from '../../ui/parts/Button.svelte';
  import { serviceEnabled } from '../../runtime/services.svelte';
  import { sessionExports } from './exports.svelte';

  // The session's export: how far it is while it runs out of sight, that a
  // copy waits to be checked, or, with `start`, the way to begin one.
  let { sessionId, start = false }: { sessionId: string; start?: boolean } =
    $props();
  const flow = $derived(sessionExports.of(sessionId));
  const percent = $derived(
    flow?.share == null ? '' : `, ${Math.round(flow.share * 100)}%`,
  );
  const word = $derived(
    flow?.step === 'running'
      ? flow.job?.phase === 'downloading'
        ? `downloading the model${percent}`
        : flow.job?.phase === 'scanning'
          ? `redacting${percent}`
          : 'exporting'
      : flow?.step === 'review'
        ? 'redacted copy ready'
        : '',
  );
  const open = () => sessionExports.open(sessionId);
</script>

{#if word}
  <Button
    variant="ghost"
    size="sm"
    icon={flow?.step === 'review' ? 'eye' : 'loader'}
    onclick={open}
  >
    {word}
  </Button>
{:else if start && serviceEnabled('export', sessionId)}
  <Button
    variant="ghost"
    size="sm"
    icon="file-archive"
    label="export this session"
    title="export this session"
    onclick={open}
  />
{/if}
