<script lang="ts">
  import { serviceEnabled } from './runtime/services.svelte';
  import { listArtifacts, type Artifact } from './api';
  import { ago } from './ui/format';
  import MenuButton from './MenuButton.svelte';
  import Icon from './ui/foundation/Icon.svelte';
  import ArtifactTab from './ArtifactTab.svelte';

  // The artifacts a session made: a page icon, with how many, that lists
  // them newest change first and opens one. Read again when the session's
  // work stops and when the list opens. Nothing shows until there is one.
  let {
    sessionId,
    busy = false,
    up = false,
    inline = false,
    onopen,
  }: {
    sessionId: string;
    busy?: boolean;
    up?: boolean;
    inline?: boolean;
    onopen: (artifact: Artifact) => void;
  } = $props();
  const enabled = $derived(serviceEnabled('artifacts', sessionId));
  let made = $state<Artifact[]>([]);
  let listed = $state(false);

  $effect(() => {
    if (!enabled) {
      made = [];
      return;
    }
    void busy;
    void listed;
    const reading = new AbortController();
    listArtifacts({ session: sessionId, signal: reading.signal }).then(
      (found) => {
        if (!reading.signal.aborted) made = found;
      },
      () => {},
    );
    return () => reading.abort();
  });
</script>

{#if enabled && (made.length || inline)}
  <MenuButton
    label="artifacts this session made"
    count={made.length}
    {up}
    {inline}
    bind:open={listed}
  >
    {#snippet icon()}<Icon name="trace-artifact" />{/snippet}
    {#each made as artifact (artifact.id)}
      <li data-chip-target="artifact:{artifact.id}">
        <button onclick={() => ((listed = false), onopen(artifact))}>
          <span class="title" title={artifact.title}>{artifact.title}</span>
          <span class="when">
            {artifact.versions > 1 ? `v${artifact.version}` : ''}
          </span>
          <span class="when time">
            {ago(new Date(artifact.updated_at).toISOString())}
          </span>
        </button>
        <ArtifactTab {artifact} onclick={() => (listed = false)} />
      </li>
    {/each}
  </MenuButton>
{/if}

<style>
  li {
    position: relative;
    display: flex;
    align-items: center;
  }
  li > button {
    flex: 1;
    min-width: 0;
  }
  .time {
    visibility: hidden;
  }
  li :global(.tab) {
    position: absolute;
    right: 6px;
  }
  @media (hover: hover) and (pointer: fine) {
    li:not(:hover):not(:focus-within) .time {
      visibility: visible;
    }
    li:not(:hover):not(:focus-within) :global(.tab) {
      opacity: 0;
    }
  }
  .title {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
</style>
