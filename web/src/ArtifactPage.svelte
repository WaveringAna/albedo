<script lang="ts">
  import { onMount } from 'svelte';
  import {
    ApiError,
    getArtifact,
    waitForArtifact,
    type ArtifactDetail,
  } from './lib/api';
  import { sessionTarget } from './lib/api/transport';
  import { paired } from './lib/pairing/mode';
  import { pairingKey } from './lib/pairing/pairing-key';
  import ArtifactView from './lib/views/ArtifactView.svelte';
  import Button from './lib/ui/parts/Button.svelte';

  const params = new URLSearchParams(location.search);
  const id = params.get('artifact') ?? '';
  const version = params.has('version') ? Number(params.get('version')) : null;
  let detail = $state.raw<ArtifactDetail>();
  let problem = $state('');

  async function open(signal: AbortSignal) {
    if (
      !/^(?:[a-f0-9]{64}~)?[\w-]+$/.test(id) ||
      (version !== null && (!Number.isSafeInteger(version) || version < 1))
    )
      throw new Error('invalid artifact link.');
    if (paired) {
      const { connectArtifact } = await import('./lib/pairing/artifact');
      await connectArtifact(sessionTarget(id).machine, signal);
    }
    let page = await getArtifact(id, signal);
    if (version !== null && !page.history.some((v) => v.version === version))
      throw new Error('this version does not exist.');
    detail = page;
    while (!signal.aborted && version === null) {
      try {
        if ((await waitForArtifact(page, signal)) > page.version) {
          page = await getArtifact(id, signal);
          detail = page;
        }
      } catch (error) {
        if (error instanceof ApiError && error.status === 404) return;
        // Keep the last page readable while its machine reconnects.
        if (!signal.aborted)
          await new Promise((done) => setTimeout(done, 5000));
      }
    }
  }

  onMount(() => {
    const controller = new AbortController();
    const close = () => controller.abort();
    const changed = (event: StorageEvent) => {
      if (paired && (!event.key || event.key === pairingKey)) location.reload();
    };
    const show = (event: PageTransitionEvent) => {
      if (event.persisted) location.reload();
    };
    window.addEventListener('storage', changed);
    window.addEventListener('pagehide', close);
    window.addEventListener('pageshow', show);
    void open(controller.signal).catch((error) => {
      if (!controller.signal.aborted) problem = error.message;
      close();
    });
    return () => {
      close();
      window.removeEventListener('storage', changed);
      window.removeEventListener('pagehide', close);
      window.removeEventListener('pageshow', show);
    };
  });
</script>

<svelte:head><title>{detail?.title ?? 'artifact'} · albedo</title></svelte:head>

<main>
  {#if detail}
    <ArtifactView artifactId={id} standalone={detail} {version} fill />
  {:else if problem}
    <p role="alert">{problem}</p>
    <Button onclick={() => location.reload()}>reload</Button>
  {:else}
    <p role="status">opening the page…</p>
  {/if}
</main>

<style>
  main {
    height: 100%;
    display: flex;
    flex-direction: column;
    justify-content: center;
  }
  main > p,
  main > :global(.btn) {
    align-self: center;
  }
</style>
