<!--
  Where the session runs, along the composer's top edge: the computer, which is
  a menu of the linked ones, then the folder and its branch.
-->
<script lang="ts">
  import { untrack } from 'svelte';
  import { gitCopies, readChanges, type GitCopies, type Session } from '../api';
  import { sessionTarget } from '../api/transport';
  import { boards } from '../board/boards.svelte';
  import Menu from '../Menu.svelte';
  import { sessions } from '../sessions/sessions.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import { homePath } from '../ui/format';
  import type { Destination } from './move/move.svelte';

  let {
    session,
    running,
    onpick,
  }: {
    session: Session;
    running: boolean;
    onpick: (to: Destination, copies: Promise<GitCopies>) => void;
  } = $props();

  const { mesh } = sessions;
  const { machine } = $derived(sessionTarget(session.id));
  const here = $derived(machine || mesh.localId);
  const name = $derived(
    machine ? (mesh.peers.get(machine)?.name ?? '') : mesh.local,
  );
  const folder = $derived(
    (session.location.host ? `${session.location.host}:` : '') +
      homePath(session.location.path),
  );
  /** The folder and what leads to it, which gives way first where room is short. */
  const path = $derived.by(() => {
    const at = folder.lastIndexOf('/') + 1;
    return [folder.slice(0, at), folder.slice(at)];
  });
  const repo = $derived(
    session.location.path.split('/').filter(Boolean).at(-1),
  );

  const computers = $derived([
    ...(mesh.localId
      ? [
          {
            id: mesh.localId,
            name: mesh.local,
            machine: '',
            offline: mesh.primary === 'offline',
          },
        ]
      : []),
    ...[...mesh.peers.values()].map((peer) => ({
      id: peer.id,
      name: peer.name,
      machine: peer.id,
      offline: peer.offline,
    })),
  ]);

  let host = $state<HTMLElement>();
  let open = $state(false);
  let asked: Promise<GitCopies> | undefined;
  let copies = $state.raw<GitCopies>();

  $effect(() => {
    if (!open || computers.length < 2) return;
    copies = undefined;
    asked = gitCopies(session.id);
    // A folder that is no repository has no copies to list.
    asked.then(
      (found) => (copies = found),
      () => {},
    );
  });

  function detail(id: string): string {
    if (id === here) return folder;
    const found = copies?.computers.find((computer) => computer.id === id);
    if (!found) return '';
    if (!found.copy) return `no copy of ${repo} yet`;
    const { branch } = found.copy;
    return homePath(found.copy.repo) + (branch ? ` on ${branch}` : '');
  }

  function pick(to: Destination) {
    open = false;
    if (to.id !== here) onpick(to, asked ?? gitCopies(session.id));
  }

  // The branch can change in any turn, so it is read again as each ends.
  let branch = $state('');
  let etag: string | undefined;
  $effect(() => {
    void session.workspace;
    if (running) return;
    const request = new AbortController();
    readChanges(
      session.id,
      'uncommitted',
      untrack(() => etag),
      request.signal,
    ).then(
      (read) => {
        if (!read || request.signal.aborted) return;
        etag = read.etag;
        branch = read.changes.checkout.branch ?? '';
      },
      () => {
        if (!request.signal.aborted) branch = '';
      },
    );
    return () => request.abort();
  });
</script>

<div class="place nodrag">
  <span class="computer" bind:this={host}>
    <button
      type="button"
      class="now"
      aria-haspopup="menu"
      aria-expanded={open}
      aria-label="runs on {name || 'this computer'}. move it"
      onclick={() => (open = !open)}
    >
      <Icon name="server" size={14} />
      <span>{name || 'this computer'}</span>
      <Icon name="chevron-down" size={14} />
    </button>
    <Menu bind:open {host} label="run this session on" up start>
      <div class="heading">run this session on</div>
      {#each computers as to (to.id)}
        {@const about = detail(to.id)}
        <button
          type="button"
          class="item"
          role="menuitemradio"
          aria-checked={to.id === here}
          disabled={to.offline && to.id !== here}
          onclick={() => pick(to)}
        >
          <Icon name="server" />
          <span class="who">
            <span>{to.name}</span>
            {#if about}<span class="about">{about}</span>{/if}
          </span>
          {#if to.offline}<span class="note">offline</span>{/if}
        </button>
      {:else}
        <button
          type="button"
          class="item"
          role="menuitemradio"
          aria-checked="true"
        >
          <Icon name="server" />this computer
        </button>
      {/each}
      <hr />
      <button
        type="button"
        class="item"
        role="menuitem"
        onclick={() => {
          open = false;
          boards.openSettings();
        }}
      >
        <Icon name="plus" />link a computer…
      </button>
    </Menu>
  </span>
  <span class="fact folder" title={session.location.path}>
    <Icon name="folder" size={14} /><span class="path">{path[0]}</span><span>
      {path[1]}
    </span>
  </span>
  {#if branch}
    <span class="fact branch" title={branch}>
      <Icon name="git-branch" size={14} /><span>{branch}</span>
    </span>
  {/if}
</div>

<style>
  .place {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    margin-inline: 14px;
    padding: var(--space-1) var(--space-2);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    background: var(--field);
    border-radius: var(--r-lg) var(--r-lg) 0 0;
  }
  .computer {
    position: relative;
    flex: none;
  }
  .now,
  .fact {
    display: inline-flex;
    align-items: center;
    gap: var(--space-3);
    white-space: nowrap;
  }
  .now {
    height: var(--h-sm);
    padding: 0 var(--space-4);
    color: var(--text);
    font: inherit;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  .now[aria-expanded='true'] {
    background: var(--hover);
  }
  @media (hover: hover) {
    .now:hover {
      background: var(--hover);
    }
  }
  .now:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  .fact {
    min-width: 0;
  }
  .fact > span {
    overflow: hidden;
    text-overflow: ellipsis;
  }
  /* The icon's gap, without one between the folder and what leads to it. */
  .fact {
    gap: 0;
  }
  .fact > :global(svg) {
    margin-inline-end: var(--space-3);
  }
  /* The branch keeps its room, up to a share that leaves the folder's name some. */
  .branch {
    flex: none;
    max-width: 40%;
  }
  .path {
    flex-shrink: 1000;
  }
  .who {
    display: grid;
    min-width: 0;
    line-height: 1.35;
  }
  .about {
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
</style>
