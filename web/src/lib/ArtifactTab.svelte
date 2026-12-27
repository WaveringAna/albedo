<script lang="ts">
  import { gatewayHref, paired } from './pairing/mode';
  import { latestFrameUrl, type Artifact } from './api';
  import { sessionTarget } from './api/transport';
  import { artifacts } from './runtime/artifacts.svelte';
  import Icon from './ui/foundation/Icon.svelte';

  let {
    artifact,
    onclick,
  }: {
    artifact: Pick<Artifact, 'id' | 'version'> & { key?: string };
    onclick?: () => void;
  } = $props();
  const standalone = $derived(!paired && !sessionTarget(artifact.id).machine);
  const page = $derived(
    artifact.key
      ? { id: artifact.id, key: artifact.key }
      : artifacts.get(artifact.id),
  );

  $effect(() => {
    if (standalone && !artifact.key)
      artifacts.want(artifact.id, artifact.version);
  });
</script>

{#if standalone && page}
  <a
    class="tab"
    href={gatewayHref(latestFrameUrl(page))}
    target="_blank"
    rel="noopener noreferrer"
    aria-label="open in a browser tab"
    title="open in a browser tab, following new versions"
    {onclick}
  >
    <Icon name="external-link" size={14} />
  </a>
{/if}

<style>
  .tab {
    display: grid;
    flex: none;
    place-items: center;
    width: var(--h-sm);
    height: var(--h-sm);
    color: var(--muted);
    border-radius: var(--r-sm);
    transition:
      color var(--dur-quick) ease,
      background-color var(--dur-quick) ease;
  }
  .tab:hover {
    color: var(--text);
    background: var(--hover);
  }
</style>
