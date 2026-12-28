<script lang="ts">
  import type { Board } from '../board/board.svelte';
  import { prefs } from '../ui/prefs.svelte';
  import { notifications } from '../sessions/notifications.svelte';
  import NameField from './NameField.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import TileView from './TileView.svelte';
  import { tileTitle } from './title';
  import { windows, type Tabs } from './tree';

  // Tiles stacked behind a quiet strip of tabs, as zen's desk keeps them: the
  // shown one lit, a window's tab with its ×. Every tab's windows stay
  // mounted, so coming back to a page or a shell finds it as it was; the
  // hidden ones skip layout and paint. A tab is also a handle to carry what
  // it holds elsewhere, and a double-click names it.
  let { board, tabs }: { board: Board; tabs: Tabs } = $props();

  let strip = $state<HTMLElement>();

  // The wheel scrolls the strip sideways, and the shown tab stays in view.
  function sideways(node: HTMLElement) {
    const wheel = (event: WheelEvent) => {
      if (
        Math.abs(event.deltaY) <= Math.abs(event.deltaX) ||
        node.scrollWidth <= node.clientWidth
      )
        return;
      event.preventDefault();
      node.scrollLeft += event.deltaY;
    };
    node.addEventListener('wheel', wheel, { passive: false });
    return () => node.removeEventListener('wheel', wheel);
  }

  $effect(() => {
    void tabs.active;
    const tab = strip?.querySelector<HTMLElement>('.tab.active');
    if (!strip || !tab) return;
    const box = strip.getBoundingClientRect();
    const at = tab.getBoundingClientRect();
    if (at.left < box.left) strip.scrollLeft -= box.left - at.left;
    else if (at.right > box.right) strip.scrollLeft += at.right - box.right;
  });
</script>

<div class="tabs" class:slim={prefs.compactBars} data-tile={tabs.id}>
  <div
    class="strip"
    role="tablist"
    aria-label="tabs"
    bind:this={strip}
    {@attach sideways}
  >
    {#each tabs.children as child (child.id)}
      {@const name = tileTitle(child, board.windows)}
      {@const active = child.id === tabs.active}
      {@const window = child.kind === 'leaf' ? child.window : undefined}
      {@const chats = windows(child)
        .map((id) => board.windows[id])
        .filter((window) => window?.type === 'session')}
      {@const unread = chats.some((window) =>
        notifications.unread.has(window.data.sessionId),
      )}
      {@const attention = chats.some((window) =>
        notifications.flashing.has(window.data.sessionId),
      )}
      <span class="tab" class:active class:unread-attention={attention}>
        {#if board.naming === child.id}
          <NameField
            value={child.name ?? ''}
            placeholder={tileTitle(
              { ...child, name: undefined },
              board.windows,
            )}
            label="Tab name"
            ondone={(next) => {
              board.naming = null;
              if (next !== null) board.rename(child.id, next);
            }}
          />
        {:else}
          <button
            role="tab"
            aria-selected={active}
            title={name}
            data-dock-window={window}
            data-dock-tile={window ? undefined : child.id}
            onclick={() => (
              board.activate(tabs.id, child.id),
              board.select(window ?? windows(child)[0])
            )}
            ondblclick={() => (board.naming = child.id)}
          >
            {#if unread}<span
                class="unread-dot"
                role="img"
                aria-label="unread"
                title="unread"
              ></span>{/if}
            <span class="name">{name}</span>
          </button>
        {/if}
        {#if window}
          <button
            class="drop"
            aria-label="close {name}"
            title="close"
            onclick={() => board.remove(window)}
          >
            <Icon name="x" size={12} />
          </button>
        {/if}
      </span>
    {/each}
  </div>
  <div class="view">
    {#each tabs.children as child (child.id)}
      {@const shown = child.id === tabs.active}
      <div
        class="page"
        class:shown
        class:tiled={child.kind !== 'leaf'}
        inert={!shown}
      >
        <TileView {board} tile={child} headed={false} />
      </div>
    {/each}
  </div>
</div>

<style>
  .tabs {
    display: flex;
    flex: 1;
    width: 100%;
    height: 100%;
    flex-direction: column;
    min-width: 0;
    min-height: 0;
    overflow: hidden;
    background: var(--well);
    border-radius: var(--r-xl);
    box-shadow: 0 0 0 1px var(--line);
  }
  .strip {
    display: flex;
    flex: none;
    gap: 2px;
    padding: 6px 6px 0;
    overflow-x: auto;
    scrollbar-width: none;
  }
  .tab {
    position: relative;
    display: flex;
    flex: 0 1 auto;
    align-items: center;
    min-width: 112px;
    max-width: 220px;
    color: var(--muted);
    border-radius: var(--r-md) var(--r-md) 0 0;
    transition:
      color var(--dur-quick) ease,
      background-color var(--dur-quick) ease;
  }
  .tab:hover {
    color: var(--text);
  }
  .tab.active {
    color: var(--text);
    background: var(--title-bar);
  }
  .tab > button[role='tab'] {
    display: flex;
    flex: 1;
    align-items: center;
    min-width: 0;
    gap: 7px;
    height: 32px;
    padding: 0 4px 0 11px;
    color: inherit;
    font: inherit;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    background: none;
    border: 0;
    border-radius: inherit;
    cursor: pointer;
  }
  .tab > button[role='tab']:focus-visible,
  .drop:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  .name {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .drop {
    display: grid;
    flex: none;
    place-items: center;
    width: 20px;
    height: 20px;
    margin-right: var(--space-2);
    padding: 0;
    color: var(--faint);
    background: none;
    border: 0;
    border-radius: var(--r-xs);
    cursor: pointer;
    opacity: 0;
    transition: opacity var(--dur-quick) ease;
  }
  .tab:hover .drop,
  .tab.active .drop,
  .drop:focus-visible {
    opacity: 1;
  }
  .drop:hover {
    color: var(--text);
    background: var(--hover);
  }
  /* As tall as a compact title bar (nodes/WindowFrame.svelte) and section header (tiles/SectionHead.svelte). */
  .slim .strip {
    padding: 2px 4px 0;
  }
  .slim .tab {
    min-width: 88px;
    border-radius: var(--r-sm) var(--r-sm) 0 0;
  }
  .slim .tab > button[role='tab'] {
    height: 22px;
    padding: 0 3px 0 9px;
  }
  .slim .drop {
    width: 18px;
    height: 18px;
    margin-right: 3px;
  }
  /* The shown window joins its tab: square where they meet, and no shadow of its own inside the sheet. */
  .view {
    position: relative;
    display: flex;
    flex: 1;
    min-height: 0;
    background: var(--title-bar);
  }
  .page {
    position: absolute;
    inset: 0;
    display: flex;
  }
  .page:not(.shown) {
    content-visibility: hidden;
    pointer-events: none;
  }
  /* A tiled tab keeps the gap tiles have around them. */
  .page.tiled {
    padding: 6px;
  }
  .page > :global(.leaf .window) {
    box-shadow: none;
    border-radius: 0;
  }
  .page > :global(.leaf .window > header) {
    border-radius: 0;
  }
</style>
