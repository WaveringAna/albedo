<script lang="ts">
  import type { Session } from '../api';
  import LiveFace from '../LiveFace.svelte';
  import { markOf, sayingOf, stateOf } from '../sessions/agents';
  import { modelName } from '../ui/modelEffort';
  import Icon from '../ui/foundation/Icon.svelte';

  // The sessions this one started at this point of the chat, a row each: its
  // name, what it is doing, and the model it runs. A row opens its session.
  let {
    block,
    sessions,
    onopen,
  }: {
    /** The thread's key for these rows, which the chat finds its place by. */
    block: string;
    sessions: Session[];
    onopen: (session: Session) => void;
  } = $props();
</script>

<ul class="started" data-block={block} aria-label="sessions started here">
  {#each sessions as session (session.id)}
    {@const state = stateOf(session)}
    {@const blocked = !!session.status.blocking_reason}
    <li>
      <button
        data-state={blocked ? 'blocked' : state}
        onclick={() => onopen(session)}
      >
        <Icon name={markOf(session)} size={14} />
        <span class="name">{session.name || 'untitled session'}</span>
        {#if state === 'working' && !blocked}<LiveFace {session} />{/if}
        {#if session.model}<span class="model" title={session.model}>
            {modelName({ id: session.model })}
          </span>{/if}
        <span class="detail">{sayingOf(session)}</span>
      </button>
    </li>
  {/each}
</ul>

<style>
  .started {
    display: grid;
    gap: var(--space-1);
    margin: 0;
    padding: 0;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    line-height: 1.45;
    list-style: none;
  }
  li {
    min-width: 0;
  }
  /* The name and what it is doing share an edge; the model sits at the end, and a long name gives way to it. */
  button {
    display: grid;
    grid-template-columns: auto minmax(0, max-content) auto minmax(
        max-content,
        1fr
      );
    align-items: baseline;
    column-gap: var(--space-4);
    width: calc(100% + 12px);
    margin-inline: -6px;
    padding: 3px 6px;
    color: var(--muted);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  button:hover {
    background: var(--hover);
  }
  button :global(.icon) {
    align-self: center;
    color: var(--subagent);
  }
  .name,
  .model,
  .detail {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .name {
    color: var(--text);
    font-weight: var(--weight-medium);
  }
  .model {
    grid-column: 4;
    justify-self: end;
    max-width: 20ch;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .detail {
    grid-column: 2 / -1;
    /* Takes the row's width without widening the model's column. */
    width: 0;
    min-width: 100%;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  /* Closed out: done with, not only finished. */
  [data-state='closed'] .name {
    color: var(--muted);
    text-decoration: line-through;
  }
  button[data-state='closed'] :global(.icon) {
    color: var(--muted);
  }
  [data-state='blocked'] .detail {
    color: var(--warning);
  }
</style>
