<script lang="ts">
  import type { Session } from './api';
  import {
    pokeFamily,
    pokeStarted,
    stateOf,
    watchFamily,
    watchStarted,
  } from './sessions/agents';
  import { gather } from './sessions/overview';
  import { descendants } from './transcript/agentTree';
  import Icon from './ui/foundation/Icon.svelte';
  import Button from './ui/parts/Button.svelte';

  // Opens the overview of what a session started, with how many of them are
  // working. Nothing shows until the session has started one.
  let {
    sessionId,
    rootId,
    busy = false,
    up = false,
    onopen,
  }: {
    sessionId: string;
    rootId: string;
    busy?: boolean;
    /** Under the composer, where it reads as one of the composer's chips. */
    up?: boolean;
    onopen: () => void;
  } = $props();
  let family = $state.raw<Session[]>([]);
  let started = $state.raw<Session[]>([]);
  const listed = $derived(gather(descendants(family, sessionId), started));
  const working = $derived(
    listed.filter((session) => stateOf(session) === 'working').length,
  );
  const label = $derived(
    working
      ? `sessions this one started, ${working} working`
      : 'sessions this one started',
  );

  $effect(() => {
    family = [];
    return watchFamily(rootId, (found) => found && (family = found));
  });
  $effect(() => {
    started = [];
    return watchStarted(sessionId, (found) => found && (started = found));
  });

  // A session starts others during a turn, so its turn starting or ending is when to look, not a long wait later.
  let turn: boolean | undefined;
  $effect(() => {
    if (turn !== undefined && turn !== busy) {
      pokeFamily(rootId);
      pokeStarted(sessionId);
    }
    turn = busy;
  });
</script>

{#if listed.length}
  <span class="agents nodrag" class:live={working > 0} class:chip={up}>
    <Button
      variant="ghost"
      size="sm"
      aria-label={label}
      title={label}
      onclick={onopen}
    >
      <Icon name="message-circle" />
      {#if working}<span class="count">{working}</span>{/if}
    </Button>
  </span>
{/if}

<style>
  .agents {
    display: inline-flex;
  }
  /* The same insets as the menu buttons beside it (MenuButton.svelte). */
  .agents :global(.btn) {
    padding-inline: calc((var(--h) - 14px) / 2);
  }
  .agents :global(.btn:has(> svg:only-child)) {
    width: var(--h);
    padding: 0;
  }
  .agents :global(.btn > svg) {
    --icon: 14px;
  }
  .agents.live :global(.btn) {
    color: var(--accent);
  }
  .agents.chip :global(.btn) {
    gap: var(--space-3);
    line-height: 1;
  }
  .count {
    font-weight: var(--weight-regular);
    font-variant-numeric: tabular-nums;
  }
</style>
