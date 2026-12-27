<script lang="ts">
  import { boardJumpKey } from './ui/keys';
  import { boards } from './board/boards.svelte';
  import { notifications } from './sessions/notifications.svelte';
  import Icon from './ui/foundation/Icon.svelte';
  import Button from './ui/parts/Button.svelte';
  import Dialog from './ui/parts/Dialog.svelte';

  let recovering = $state(false);
  let failed = $state(false);

  function recover(id: string) {
    failed = false;
    try {
      boards.recover(id);
      if (!boards.legacy.length) recovering = false;
    } catch {
      failed = true;
    }
  }

  let dragging = $state<string | null>(null);

  function finish(
    event: Event & { currentTarget: HTMLInputElement },
    keep: boolean,
  ) {
    if (boards.renaming && keep)
      boards.rename(boards.renaming, event.currentTarget.value);
    boards.renaming = null;
  }

  function select(input: HTMLInputElement) {
    input.focus();
    input.select();
  }
</script>

<div class="tabs" role="tablist" aria-label="Boards">
  {#each boards.tabs as tab, index (tab.id)}
    {@const ids = boards.sessionIds(tab.id)}
    {@const unread = ids.some((id) => notifications.unread.has(id))}
    {@const attention = ids.some((id) => notifications.flashing.has(id))}
    <div
      class="tab"
      class:active={tab.id === boards.active}
      class:unread-attention={attention}
      class:dragging={tab.id === dragging}
      role="tab"
      tabindex={tab.id === boards.active ? 0 : -1}
      aria-selected={tab.id === boards.active}
      title="{tab.name}{index < 9
        ? ` · ${boardJumpKey(String(index + 1))}`
        : ''} · double-click to rename"
      draggable={boards.renaming !== tab.id}
      ondragstart={(event) => {
        dragging = tab.id;
        event.dataTransfer?.setData('text/plain', tab.name);
      }}
      ondragover={(event) => {
        if (!dragging) return;
        event.preventDefault();
        boards.move(dragging, tab.id);
      }}
      ondragend={() => (dragging = null)}
      onclick={() => (boards.active = tab.id)}
      ondblclick={() => (boards.renaming = tab.id)}
      onauxclick={(event) => event.button === 1 && boards.close(tab.id)}
      onkeydown={(event) => {
        if (event.key === 'Enter' || event.key === ' ') boards.active = tab.id;
        else if (event.key === 'F2') boards.renaming = tab.id;
      }}
    >
      {#if boards.renaming === tab.id}
        <input
          class="rename"
          value={tab.name}
          aria-label="Board name"
          {@attach select}
          onblur={(event) => finish(event, true)}
          onkeydown={(event) => {
            event.stopPropagation();
            if (event.key === 'Enter') event.currentTarget.blur();
            else if (event.key === 'Escape') finish(event, false);
          }}
        />
      {:else}
        {#if unread}<span
            class="unread-dot"
            role="img"
            aria-label="unread"
            title="unread"
          ></span>{/if}
        <span class="label">{tab.name}</span>
      {/if}
      {#if boards.tabs.length > 1}
        <button
          type="button"
          class="close"
          aria-label="Close {tab.name}"
          title="Close tab (⇧W · the board is kept)"
          onclick={(event) => (event.stopPropagation(), boards.close(tab.id))}
        >
          <Icon name="x" size={12} />
        </button>
      {/if}
    </div>
  {/each}
  <span class="add">
    <Button
      variant="ghost"
      size="sm"
      icon="plus"
      label="New board"
      title="New board (B)"
      onclick={() => boards.create()}
    />
    {#if boards.legacy.length}
      <Button variant="ghost" size="sm" onclick={() => (recovering = true)}>
        recover boards
      </Button>
    {/if}
  </span>
</div>

{#if recovering}
  <Dialog
    aria-labelledby="recover-title"
    oncancel={() => (recovering = false)}
    focus="footer button"
    sheet
  >
    {#snippet header()}
      <h2 id="recover-title">recover boards</h2>
      <p>
        This browser saved these boards before it tracked which computer they
        belonged to. Import only boards from this computer. Their layouts will
        sync with its mesh. Draft notes stay in this browser.
      </p>
    {/snippet}
    {#each boards.legacy as entry (entry.id)}
      <div class="legacy">
        <span>{entry.name}</span>
        <Button
          onclick={() => recover(entry.id)}
          aria-label="import {entry.name}"
        >
          import
        </Button>
      </div>
    {/each}
    {#if failed}
      <p role="alert">
        Could not import this board. Check browser storage and try again.
      </p>
    {/if}
    {#snippet footer()}
      <Button onclick={() => (recovering = false)}>done</Button>
    {/snippet}
  </Dialog>
{/if}

<style>
  .legacy {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-4);
    padding-block: var(--space-2);
  }
  .tabs {
    display: flex;
    align-items: flex-end;
    gap: 2px;
    min-width: 0;
    height: 100%;
    padding-top: var(--space-3);
    overflow-x: auto;
    overscroll-behavior: contain;
    scrollbar-width: none;
  }
  .tab {
    position: relative;
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-3);
    max-width: 220px;
    height: 100%;
    padding: 0 var(--space-3) 0 var(--space-5);
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
    border-radius: var(--r-md) var(--r-md) 0 0;
    cursor: default;
    user-select: none;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  .tab:only-of-type {
    padding-right: var(--space-5);
  }
  @media (hover: hover) {
    .tab:hover {
      color: var(--text);
      background: var(--hover);
    }
  }
  .tab.active {
    color: var(--text);
    background: var(--ground);
  }
  .tab:focus-visible {
    outline-offset: -2px;
  }
  .tab.dragging {
    opacity: 0.5;
  }
  .label {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .rename {
    width: 14ch;
    margin: 0 -5px;
    padding: 1px 4px;
    color: var(--text);
    font: inherit;
    background: var(--raised);
    border: 0;
    border-radius: var(--r-xs);
    outline: var(--ring);
    outline-offset: 0;
  }
  /* a quiet icon button, a step smaller than the part's smallest to sit inside the tab */
  .close {
    display: grid;
    flex: none;
    place-items: center;
    width: var(--h-xs);
    height: var(--h-xs);
    padding: 0;
    color: var(--muted);
    background: none;
    border: 0;
    border-radius: var(--r-xs);
    cursor: pointer;
    opacity: 0;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  .tab:hover .close,
  .tab.active .close,
  .close:focus-visible {
    opacity: 1;
  }
  @media (hover: hover) {
    .close:hover {
      color: var(--text);
      background: var(--hover);
    }
  }
  .add {
    display: inline-flex;
    flex: none;
    align-self: center;
    margin: var(--space-2) 0 0 var(--space-2);
  }
</style>
