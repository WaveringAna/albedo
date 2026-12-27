<script lang="ts">
  import { getAbortSignal } from 'svelte';
  import { sessionTarget } from '../api/transport';
  import { getSession } from '../api';
  import { sessions } from '../sessions/sessions.svelte';
  import { fullStamp } from '../ui/format';
  import Badge from '../ui/parts/Badge.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Segmented from '../ui/parts/Segmented.svelte';
  import { readPage } from './replicas';
  import SavedItem from './SavedItem.svelte';

  let { sessionId, onback }: { sessionId: string; onback?: () => void } =
    $props();
  const copy = $derived(sessions.mesh.copies.get(sessionId));
  let view = $state('history');
  let offsets = $state([0]);
  const offset = $derived(offsets[offsets.length - 1]);
  let retry = $state(0);
  const page = $derived.by(() => {
    void retry;
    return (
      copy && readPage(copy, offset, view === 'artifacts', getAbortSignal())
    );
  });

  async function retryOwner() {
    await getSession(sessionId).catch(() => {});
    await sessions.refresh(sessionTarget(sessionId).machine);
  }

  function switchView(next: string) {
    view = next;
    offsets = [0];
  }
</script>

<section aria-label="saved session" class="saved">
  <header>
    {#if onback}<Button
        icon="arrow-left"
        label="sessions"
        variant="ghost"
        onclick={onback}
      />{/if}
    <Badge tone="warning">read only</Badge>
    {#if copy}
      {#if onback}<span>{sessions.mesh.title(sessionId, copy.name)}</span>{/if}
      <span>
        saved on {sessions.mesh.label(copy.holder)} · {fullStamp(
          copy.synced_at * 1000,
        )}
      </span>
      <Segmented
        size="sm"
        label="saved content"
        options={[
          { value: 'history', label: 'history' },
          { value: 'artifacts', label: 'artifacts' },
        ]}
        bind:value={() => view, switchView}
      />
    {:else}
      <span>owner unavailable · no saved copy available</span>
    {/if}
    <Button variant="ghost" size="sm" onclick={retryOwner}>retry owner</Button>
  </header>
  {#if copy && page}
    {#await page}
      <p role="status">reading saved copy…</p>
    {:then result}
      <div class="scroll nowheel">
        {#each result.items as item (item)}
          <SavedItem {copy} {item} />
        {:else}
          <p>no saved {view}</p>
        {/each}
      </div>
      <footer>
        <Button
          size="sm"
          disabled={offsets.length < 2}
          onclick={() => offsets.pop()}
        >
          previous
        </Button>
        {#if result.items.length}<span>
            {offset + 1}{#if result.items.length > 1}–{offset +
                result.items.length}{/if}
          </span>{/if}
        <Button
          size="sm"
          disabled={result.next === null}
          onclick={() => result.next !== null && offsets.push(result.next)}
        >
          next
        </Button>
        {#if view === 'history' && result.next !== null && copy.count}
          {@const last = copy.count - 1}
          <Button size="sm" variant="ghost" onclick={() => offsets.push(last)}>
            latest
          </Button>
        {/if}
      </footer>
    {:catch error}
      <p role="alert">
        {error instanceof Error ? error.message : 'could not read saved copy'}
        <Button size="sm" onclick={() => retry++}>retry</Button>
      </p>
    {/await}
  {/if}
</section>

<style>
  .saved {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-width: 0;
    min-height: 0;
    overflow-wrap: anywhere;
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  header,
  footer {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: var(--space-3) var(--space-4);
    padding: var(--space-4) var(--space-5);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    background: var(--well);
  }
  footer {
    justify-content: center;
    padding-bottom: calc(var(--space-4) + env(safe-area-inset-bottom));
  }
  .scroll {
    flex: 1;
    padding: var(--space-6);
    overflow-y: auto;
    overscroll-behavior: contain;
  }
  p {
    margin: var(--space-6);
    color: var(--muted);
  }
</style>
