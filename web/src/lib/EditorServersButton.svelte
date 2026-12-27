<script lang="ts">
  import { mesh } from './pairing/mesh.svelte';
  import { sessionTarget } from './api/transport';
  import { untrack } from 'svelte';
  import { SvelteMap } from 'svelte/reactivity';
  import {
    getSession,
    signOutEditorServer,
    startEditorServerSignIn,
    type EditorServer,
    type LoginProvider,
  } from './api';
  import {
    availabilityLine,
    needsSignIn,
    place,
    signInLine,
    signInOffered,
    SignIns,
  } from './runtime/editor-servers';
  import { homePath } from './ui/format';
  import MenuButton from './MenuButton.svelte';
  import Icon from './ui/foundation/Icon.svelte';
  import Button from './ui/parts/Button.svelte';
  import { SignInFlow } from './settings/sign-in-flow.svelte';

  // The MCP servers an ACP session's editor supplied: a server icon, counting
  // those that need a sign-in, that lists each with its origin (never its
  // URL), why the daemon cannot use it, and where its sign-in stands and for
  // which workspace, and signs in to or out of one that offers it. Read again
  // when the session's work stops and when the list opens. Nothing shows for
  // a session the editor gave no server; another session starts clean.
  let {
    sessionId,
    acp,
    busy = false,
    up = false,
  }: {
    sessionId: string;
    acp: boolean;
    busy?: boolean;
    up?: boolean;
  } = $props();
  const machine = $derived(sessionTarget(sessionId).machine);
  let servers = $state.raw<EditorServer[] | null>(null);
  let failure = $state('');
  let notice = $state('');
  let trouble = $state('');
  let listed = $state(false);
  let reads = $state(0);
  let reading = $state(false);
  const signIns = new SignIns<SignInFlow>(new SvelteMap());
  const needing = $derived((servers ?? []).filter(needsSignIn).length);

  function leave() {
    servers = null;
    failure = notice = trouble = '';
    reading = listed = false;
  }

  $effect(() => {
    const id = sessionId;
    const editor = acp;
    if (untrack(() => signIns.enter(id, editor))) untrack(leave);
    if (!editor) return;
    void busy;
    void listed;
    void reads;
    const read = new AbortController();
    reading = true;
    getSession(id, read.signal)
      .then(
        (found) => {
          if (read.signal.aborted) return;
          servers = found.acp?.mcp_servers ?? [];
          signIns.refresh(servers);
          failure = '';
        },
        (error) => {
          if (!read.signal.aborted)
            failure = error instanceof Error ? error.message : String(error);
        },
      )
      .finally(() => {
        if (!read.signal.aborted) reading = false;
      });
    return () => read.abort();
  });

  // A sign-in left running when the session leaves the view closes the
  // daemon's callback listener.
  $effect(() => () => signIns.stopAll());

  const provider = (server: EditorServer): LoginProvider => ({
    id: `mcp-editor:${server.origin ?? ''}`,
    label: server.name,
    detail: 'MCP server from the editor',
    kind: 'service',
    flows: ['browser'],
    fields: [],
    terms: null,
  });

  function signIn(server: EditorServer) {
    notice = trouble = '';
    const flow = new SignInFlow(
      () => provider(server),
      () => {
        signIns.finish(server);
        notice = `Signed in to ${server.name}. Its tools join the session after its next turn.`;
        reads++;
      },
      () => startEditorServerSignIn(sessionId, server.name),
    );
    signIns.begin(server, flow);
    void flow.start();
  }

  function cancel(server: EditorServer) {
    signIns.get(server)?.stop();
    signIns.finish(server);
  }

  async function signOut(server: EditorServer, workspace: string) {
    const asked = sessionId;
    notice = trouble = '';
    try {
      await signOutEditorServer(asked, server.name);
      if (asked !== sessionId) return;
      notice = `Signed out of ${server.name} for ${homePath(workspace)}.`;
    } catch (error) {
      if (asked !== sessionId) return;
      trouble = `Could not sign out of ${server.name}: ${error instanceof Error ? error.message : String(error)}`;
    }
    reads++;
  }
</script>

{#if acp && (servers?.length || failure)}
  <MenuButton
    label="MCP servers from the editor"
    count={needing}
    live={needing > 0}
    {up}
    grow
    bind:open={listed}
  >
    {#snippet icon()}<Icon name="server" />{/snippet}
    <li class="state heading" aria-live="polite">
      {reading ? 'from the editor · reading…' : 'from the editor'}
    </li>
    {#if failure}
      <li class="state bad" role="alert">
        <span>Could not read the editor's servers: {failure}</span>
        <div class="act">
          <Button size="sm" onclick={() => reads++}>try again</Button>
        </div>
      </li>
    {/if}
    {#if notice}<li class="state good" role="status">{notice}</li>{/if}
    {#if trouble}<li class="state bad" role="alert">{trouble}</li>{/if}
    {#each servers ?? [] as server (server.name)}
      {@const flow = signIns.get(server)}
      {@const unusable = availabilityLine(server)}
      <li class="server">
        <span class="name">{server.name}</span>
        <span class="kind">{server.kind}</span>
        <span
          class="origin"
          class:local={server.kind === 'stdio'}
          title={place(server)}
        >
          {place(server)}
        </span>
        {#if unusable}<span class="line bad">{unusable}</span>{/if}
        <span class="line" class:warn={needsSignIn(server)}>
          {signInLine(server)}
        </span>
        {#if flow}
          <span class="line" class:bad={!!flow.problem} role="status">
            {flow.problem || flow.progress || flow.instructions}
          </span>
          <div class="act">
            {#if flow.problem}
              <Button size="sm" onclick={() => signIn(server)}>
                try again
              </Button>
            {:else if flow.url}
              <Button
                size="sm"
                href={flow.url}
                target="_blank"
                rel="noopener noreferrer"
              >
                open the sign-in page
              </Button>
            {/if}
            <Button size="sm" variant="ghost" onclick={() => cancel(server)}>
              cancel
            </Button>
          </div>
        {:else if signInOffered(server) && machine}
          <span class="line">manage sign-in on {mesh.label(machine)}</span>
        {:else if signInOffered(server)}
          {@const auth = server.auth}
          <div class="act">
            <Button
              size="sm"
              variant={needsSignIn(server) ? 'primary' : 'default'}
              onclick={() => signIn(server)}
            >
              {auth?.state === 'signed_in' ? 'sign in again' : 'sign in'}
            </Button>
            {#if auth?.stored}
              <Button
                size="sm"
                variant="ghost"
                onclick={() => signOut(server, auth.workspace)}
              >
                sign out
              </Button>
            {/if}
          </div>
        {/if}
      </li>
    {/each}
  </MenuButton>
{/if}

<style>
  .server {
    display: grid;
    grid-template-columns: minmax(0, 1fr) auto;
    gap: 2px var(--space-5);
    padding: var(--space-4);
    color: var(--text);
  }
  .server {
    position: relative;
  }
  .server + .server::before {
    position: absolute;
    top: 0;
    inset-inline: var(--space-3);
    height: 1px;
    background: var(--line);
    content: '';
  }
  .name {
    overflow: hidden;
    font-weight: var(--weight-medium);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .kind {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .origin {
    grid-column: 1 / -1;
    overflow: hidden;
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .origin.local {
    font-family: inherit;
  }
  .line {
    grid-column: 1 / -1;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    overflow-wrap: anywhere;
  }
  .state {
    display: grid;
    gap: var(--space-3);
    padding: 6px var(--space-4);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .warn {
    color: var(--warning);
  }
  .bad {
    color: var(--danger);
  }
  .good {
    color: var(--success);
  }
  .act {
    grid-column: 1 / -1;
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3);
    margin-top: var(--space-3);
  }
</style>
