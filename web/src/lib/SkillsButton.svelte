<script lang="ts">
  import { serviceEnabled } from './runtime/services.svelte';
  import { listSkillLoads, type SkillLoadSummary } from './api';
  import { ago } from './ui/format';
  import MenuButton from './MenuButton.svelte';
  import Icon from './ui/foundation/Icon.svelte';

  // The skills a session loaded, by its model or by a slash command: a book
  // icon, with how many, that lists them first loaded first with where each
  // came from. Read again when the session's work stops and when the list
  // opens. Nothing shows until there is one.
  let {
    sessionId,
    busy = false,
    up = false,
    inline = false,
  }: {
    sessionId: string;
    busy?: boolean;
    up?: boolean;
    inline?: boolean;
  } = $props();
  const enabled = $derived(serviceEnabled('skills', sessionId));
  let loaded = $state<SkillLoadSummary[]>([]);
  let listed = $state(false);

  $effect(() => {
    void sessionId;
    loaded = [];
  });

  $effect(() => {
    if (!enabled) {
      loaded = [];
      return;
    }
    void busy;
    void listed;
    const reading = new AbortController();
    listSkillLoads(sessionId, reading.signal).then(
      (found) => {
        if (!reading.signal.aborted) loaded = found;
      },
      () => {},
    );
    return () => reading.abort();
  });
</script>

{#if enabled && (loaded.length || inline)}
  <MenuButton
    label="skills this session loaded"
    count={loaded.length}
    {up}
    {inline}
    bind:open={listed}
  >
    {#snippet icon()}<Icon name="book-open" />{/snippet}
    {#each loaded as skill (skill.name)}
      <li class="skill" title={skill.source}>
        <span class="name">{skill.name}</span>
        <span class="when">{skill.scope}</span>
        <span class="when">
          {ago(new Date(skill.last_loaded_at * 1000).toISOString())}
        </span>
      </li>
    {/each}
  </MenuButton>
{/if}

<style>
  .skill {
    display: grid;
    grid-template-columns: minmax(0, 1fr) auto auto;
    align-items: baseline;
    gap: var(--space-5);
    padding: 6px var(--space-4);
    color: var(--text);
  }
  .name {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
</style>
