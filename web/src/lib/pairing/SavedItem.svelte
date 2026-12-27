<script lang="ts">
  import { onDestroy } from 'svelte';
  import Button from '../ui/parts/Button.svelte';
  import {
    readBlob,
    readItem,
    type Copy,
    type Item,
    type Asset,
  } from './replicas';

  let { copy, item }: { copy: Copy; item: Item } = $props();
  const controller = new AbortController();
  onDestroy(() => controller.abort());
  let expanded = $state.raw<Item>();
  let texts = $state<Record<string, string>>({});
  let busy = $state('');
  let problem = $state('');
  const row = $derived(expanded ?? item);

  async function load(key: string, file?: string) {
    if (busy) return;
    problem = '';
    busy = key;
    const { signal } = controller;
    try {
      if (key === 'entry') {
        expanded = await readItem(copy, item, signal);
        return;
      }
      const data = await readBlob(copy, key, signal);
      if (!file) {
        texts[key] = await data.text();
        return;
      }
      // Never execute artifact code or follow a URL from a saved transcript.
      const link = document.createElement('a');
      const url = URL.createObjectURL(data);
      link.href = url;
      link.download = file;
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), 60000);
    } catch (error) {
      if (!signal.aborted)
        problem =
          error instanceof Error ? error.message : 'could not read this item';
    } finally {
      busy = '';
    }
  }
</script>

{#snippet asset(part: Asset, name: string)}
  {#if part.blob}
    {@const blob = part.blob}
    <Button
      size="sm"
      disabled={!!busy}
      busy={busy === blob}
      onclick={() => load(blob, name)}
    >
      download {name}
    </Button>
  {:else}
    <span>{name} · not saved</span>
  {/if}
{/snippet}

<article>
  <header
    class:user={row.kind === 'user'}
    class:assistant={row.kind === 'assistant'}
  >
    {row.title ?? row.kind ?? row.id}{#if row.version}
      · v{row.version}{/if}
  </header>
  {#if row.page_blob}
    <Button size="sm" busy={!!busy} onclick={() => load('entry')}>
      show large entry
    </Button>
  {:else}
    {#each row.content ?? [] as part}
      {#if part.kind === 'text'}
        <p>{part.text}</p>
      {:else if part.kind === 'reference' && part.blob}
        {@const blob = part.blob}
        {#if texts[blob] !== undefined}
          <p>{texts[blob]}</p>
        {:else}
          <Button
            size="sm"
            disabled={!!busy}
            busy={busy === blob}
            onclick={() => load(blob)}
          >
            show {part.reference.field}
          </Button>
        {/if}
      {:else if part.kind === 'image'}
        {@render asset(part, part.image.mime_type || 'media')}
      {:else}
        <details>
          <summary>{part.kind}</summary>
          <p>{JSON.stringify(part, null, 2)}</p>
        </details>
      {/if}
    {/each}
    {#each row.files ?? [] as file}
      {@render asset(file, file.path || file.name || 'file')}
    {/each}
  {/if}
  {#if problem}<p role="alert">{problem}</p>{/if}
</article>

<style>
  article {
    display: flex;
    flex-direction: column;
    align-items: flex-start;
    gap: var(--space-3);
    max-width: 70ch;
    margin: 0 auto var(--space-7);
  }
  header {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .user {
    color: var(--you);
  }
  .assistant {
    color: var(--agent);
  }
  p {
    margin: 0;
    white-space: pre-wrap;
    line-height: 1.55;
  }
  article :global(.btn) {
    max-width: 100%;
    white-space: normal;
    height: auto;
    min-height: var(--h-sm);
  }
</style>
