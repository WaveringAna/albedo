<script lang="ts">
  import { onMount } from 'svelte';
  import { defaultHome } from '../api/transport';
  import Button from '../ui/parts/Button.svelte';
  import Checkbox from '../ui/parts/Checkbox.svelte';
  import Dialog from '../ui/parts/Dialog.svelte';
  import { mesh } from './mesh.svelte';
  import { replicaIndex, replicate } from './replicas';

  let { sessionId, onclose }: { sessionId: string; onclose: () => void } =
    $props();
  const home = defaultHome;
  const owner = mesh.localId;
  let checked = $state<Record<string, boolean>>({});
  let targets = $state<string[]>([]);
  let ready = $state(false);
  let saving = $state(false);
  let problem = $state('');

  onMount(() => {
    const read = new AbortController();
    const signal = AbortSignal.any([read.signal, AbortSignal.timeout(10000)]);
    replicaIndex(home, signal)
      .then((index) => {
        const offered =
          index.offers.find((entry) => entry.session === sessionId)?.peers ??
          [];
        targets = [...new Set([...mesh.peers.keys(), ...offered])];
        for (const id of targets) checked[id] = offered.includes(id);
        ready = true;
      })
      .catch(() => {
        problem =
          'could not read the current settings. close and reopen to try again.';
      });
    return () => read.abort();
  });

  async function save() {
    if (!ready || saving || owner !== mesh.localId) return;
    saving = true;
    try {
      await replicate(
        home,
        sessionId,
        targets.filter((id) => checked[id]),
      );
      onclose();
    } catch (error) {
      ready = false;
      problem = `${error instanceof Error ? error.message : 'no confirmation'}. reopen to check which machines are selected.`;
    } finally {
      saving = false;
    }
  }
</script>

<Dialog aria-label="offline copies" oncancel={onclose}>
  {#snippet header()}
    <h2>offline copies</h2>
    <p>
      selected machines keep a read-only copy of this session’s history, uploads
      and artifacts. syncing can take time.
    </p>
  {/snippet}
  {#if problem}
    <p role="alert">{problem}</p>
  {:else if ready}
    <div class="targets">
      {#each targets as id (id)}
        <Checkbox
          bind:checked={checked[id]}
          desc={id.slice(0, 12)}
          disabled={saving}
        >
          {mesh.label(id)}
        </Checkbox>
      {/each}
    </div>
    <p>
      clear every selection to stop sharing. offline machines keep their copies
      until they reconnect.
    </p>
  {:else}
    <p role="status">checking selected machines…</p>
  {/if}
  {#snippet footer()}
    <Button variant="ghost" onclick={onclose}>close</Button>
    <Button
      variant="primary"
      disabled={!ready || saving || owner !== mesh.localId}
      busy={saving}
      onclick={save}
    >
      save
    </Button>
  {/snippet}
</Dialog>

<style>
  .targets {
    display: grid;
    gap: var(--space-5);
  }
  p {
    color: var(--muted);
  }
</style>
