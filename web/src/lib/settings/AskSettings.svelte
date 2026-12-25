<script lang="ts">
  import RankedProviders from './RankedProviders.svelte';
  import SettingsEmpty from './SettingsEmpty.svelte';
  import SettingsPane from './SettingsPane.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Field from '../ui/parts/Field.svelte';
  import Input from '../ui/parts/Input.svelte';
  import Select from '../ui/parts/Select.svelte';
  import {
    changeAttentionProvider,
    chooseEmbeddings,
    listAttentionProviders,
    listEmbeddingProviders,
    ApiError,
    type EmbeddingProvider,
  } from '../api';

  // The /attention and /embeddings pages: which profiles pick the lines that
  // answer a question, in order, and the one that embeds text. Embeddings have
  // no fallback, because vectors of two models do not compare.
  let {
    active = true,
    onopen,
  }: {
    active?: boolean;
    onopen?: (section: 'extensions' | 'configuration') => void;
  } = $props();

  let embedders = $state.raw<EmbeddingProvider[]>([]);
  let profile = $state('');
  let model = $state('');
  let busy = $state(false);
  let problem = $state('');
  const chosen = $derived(embedders.find((one) => one.model !== null));

  $effect(() => {
    if (!active) return;
    const read = new AbortController();
    load(read.signal);
    return () => read.abort();
  });

  async function load(signal?: AbortSignal) {
    try {
      const next = await listEmbeddingProviders(signal);
      if (signal?.aborted) return;
      embedders = next;
      const picked = next.find((one) => one.model !== null) ?? next[0];
      profile = picked?.name ?? '';
      model = picked?.model ?? '';
    } catch (error) {
      // The list above says when ask is off.
      if (
        signal?.aborted ||
        (error instanceof ApiError && error.status === 404)
      )
        return;
      problem = error instanceof Error ? error.message : String(error);
    }
  }

  async function choose(name: string, next: string | null) {
    busy = true;
    problem = '';
    try {
      await chooseEmbeddings(name, next);
      await load();
    } catch (error) {
      problem = error instanceof Error ? error.message : String(error);
    } finally {
      busy = false;
    }
  }
</script>

<SettingsPane>
  <h3>attention</h3>
  <RankedProviders
    {active}
    label="Profiles that pick lines, in the order they are asked"
    alloff="Every profile is off, so lines are matched by words."
    read={listAttentionProviders}
    write={changeAttentionProvider}
  >
    {#snippet missing()}<SettingsEmpty
        title="ask is off"
        description="Turn on the ask extension to choose what it uses."
        action="open extensions"
        onclick={onopen && (() => onopen('extensions'))}
      />{/snippet}
    {#snippet empty()}<SettingsEmpty
        title="no profile can pick lines"
        description="Lines are matched by words. Connect Stencil under providers to have them picked by meaning."
      />{/snippet}
  </RankedProviders>

  {#if embedders.length}
    <h3>embeddings</h3>
    <form
      onsubmit={(event) => {
        event.preventDefault();
        choose(profile, model.trim());
      }}
    >
      <Field label="profile">
        {#snippet control({ id, describedby })}<Select
            {id}
            aria-describedby={describedby}
            bind:value={profile}
          >
            {#each embedders as one (one.name)}<option value={one.name}>
                {one.name}
              </option>{/each}
          </Select>{/snippet}
      </Field>
      <Field
        label="model"
        help="The embedding model, as the endpoint names it. Asking about a session's whole transcript sends all of its text there, tool output included."
        error={problem}
      >
        {#snippet control({ id, describedby, invalid })}<Input
            {id}
            aria-invalid={invalid}
            aria-describedby={describedby}
            bind:value={model}
            spellcheck="false"
            autocomplete="off"
          />{/snippet}
      </Field>
      <div class="actions">
        <Button
          variant="primary"
          type="submit"
          disabled={busy || !profile || !model.trim()}
        >
          use this model
        </Button>
        {#if chosen}<Button
            variant="ghost"
            disabled={busy}
            onclick={() => choose(chosen.name, null)}
          >
            match by words instead
          </Button>{/if}
      </div>
    </form>
  {:else if problem}<SettingsEmpty
      title="could not read what embeds text"
      description={problem}
    />{/if}
</SettingsPane>

<style>
  h3 {
    margin: 0;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  form {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
    max-width: 520px;
  }
  .actions {
    display: flex;
    gap: var(--space-3);
  }
</style>
