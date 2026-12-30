<script lang="ts">
  import { gatewayHref, paired } from './pairing/mode';
  import { copyText, frameUrl, latestFrameUrl, type Artifact } from './api';
  import { sessionTarget } from './api/transport';
  import { artifacts } from './runtime/artifacts.svelte';
  import Button from './ui/parts/Button.svelte';

  let {
    artifact,
    pinned = null,
    onclick,
  }: {
    artifact: Pick<Artifact, 'id' | 'version'> & { key?: string };
    pinned?: number | null;
    onclick?: () => void;
  } = $props();

  const direct = $derived(!paired && !sessionTarget(artifact.id).machine);
  const href = $derived.by(() => {
    if (!direct) {
      // The viewer gets the key from the owning machine, never from the link.
      const query = new URLSearchParams({ artifact: artifact.id });
      if (pinned !== null) query.set('version', String(pinned));
      return gatewayHref(`/?${query}`);
    }
    const detail = artifacts.get(artifact.id);
    if (pinned === null) {
      const page = artifact.key
        ? { id: artifact.id, key: artifact.key }
        : detail;
      return page && gatewayHref(latestFrameUrl(page));
    }
    const entry = detail?.history.find((v) => v.version === pinned)?.entry;
    return (
      detail && gatewayHref(frameUrl(detail, pinned, entry ?? detail.entry))
    );
  });

  $effect(() => {
    if (direct && !artifact.key) artifacts.want(artifact.id, artifact.version);
  });

  let feedback = $state('');
  $effect(() => {
    if (!feedback) return;
    const timer = setTimeout(() => (feedback = ''), 1800);
    return () => clearTimeout(timer);
  });

  async function copy() {
    if (!href) return;
    try {
      await copyText(new URL(href, location.href).href);
      feedback = 'link copied';
    } catch {
      feedback = 'could not copy link';
    }
  }
</script>

{#if href}
  <span class="tab">
    <Button
      variant="ghost"
      size="sm"
      icon={feedback
        ? feedback === 'link copied'
          ? 'check'
          : 'circle-alert'
        : 'link'}
      label={feedback || 'copy artifact link'}
      title={feedback || 'copy artifact link'}
      onclick={copy}
    />
    <Button
      variant="ghost"
      size="sm"
      icon="external-link"
      {href}
      target="_blank"
      rel="noopener noreferrer"
      label="open in a browser tab"
      title={pinned === null
        ? 'open in a browser tab, following new versions'
        : `open v${pinned} in a browser tab`}
      {onclick}
    />
  </span>
{/if}

<style>
  .tab {
    display: inline-flex;
    flex: none;
    align-items: center;
  }
</style>
