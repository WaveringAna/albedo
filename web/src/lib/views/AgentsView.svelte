<script lang="ts">
  import { listArtifacts, type Artifact, type Session } from '../api';
  import { sessionTarget } from '../api/transport';
  import LiveFace from '../LiveFace.svelte';
  import { serviceEnabled } from '../runtime/services.svelte';
  import {
    markOf,
    pokeFamily,
    pokeStarted,
    sayingOf,
    stateOf,
    watchFamily,
    watchStarted,
  } from '../sessions/agents';
  import {
    gather,
    overviewGroups,
    type OverviewRow,
    type SessionState,
  } from '../sessions/overview';
  import { sessions } from '../sessions/sessions.svelte';
  import { descendants } from '../transcript/agentTree';
  import { ago } from '../ui/format';
  import { modelName } from '../ui/modelEffort';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Input from '../ui/parts/Input.svelte';

  // Everything one session started, in one list: its agents however deep, and
  // the sessions of their own it or a click began. Grouped by whether each is
  // working, idle or closed out, with what each is doing, its model and the
  // artifacts it made. The same list fills a board window, an undocked chip
  // and the phone's page.
  let {
    sessionId,
    onopen,
    onartifact,
  }: {
    sessionId: string;
    onopen: (session: Session) => void;
    onartifact: (artifact: Artifact) => void;
  } = $props();

  /** How many artifacts the strip shows before "all". */
  const STRIP = 4;

  const own = $derived(sessions.byId.get(sessionId));
  const rootId = $derived(own?.root_id ?? sessionId);
  let family = $state.raw<Session[] | null>(null);
  let started = $state.raw<Session[] | null>(null);
  let failed = $state(false);
  let artifacts = $state.raw<Artifact[]>([]);
  let query = $state('');
  let everyArtifact = $state(false);
  // Closed sessions wait folded; a search looks in every group.
  let folded = $state<Record<SessionState, boolean>>({
    working: false,
    idle: false,
    closed: true,
  });

  $effect(() => {
    if (!own && sessions.loaded) void sessions.ensure(sessionId);
  });
  $effect(() => {
    family = null;
    return watchFamily(rootId, (found) => {
      if (found) family = found;
      failed = !found;
    });
  });
  $effect(() => {
    started = null;
    return watchStarted(sessionId, (found) => {
      if (found) started = found;
      failed = !found;
    });
  });

  const listed = $derived(
    gather(descendants(family ?? [], sessionId), started ?? []),
  );
  /** The agent's own starter, so its overview leads back up. */
  const parent = $derived(
    own?.parent_id
      ? family?.find((session) => session.id === own.parent_id)
      : undefined,
  );

  // Artifacts are read when the list opens and whenever a session in it
  // starts or ends a turn, since a turn is what makes one.
  const artifactsOn = $derived(serviceEnabled('artifacts', sessionId));
  const turns = $derived(
    listed.map((session) => `${session.id}:${stateOf(session)}`).join(),
  );
  $effect(() => {
    if (!artifactsOn) {
      artifacts = [];
      return;
    }
    void turns;
    const reading = new AbortController();
    const { machine } = sessionTarget(sessionId);
    listArtifacts({ machine, signal: reading.signal }).then(
      (found) => {
        if (!reading.signal.aborted) artifacts = found;
      },
      () => {},
    );
    return () => reading.abort();
  });
  const made = $derived.by(() => {
    const ids = new Set([sessionId, ...listed.map((session) => session.id)]);
    return artifacts.filter((artifact) => ids.has(artifact.session_id));
  });

  // Under the pointer the order holds, so no row moves as it is clicked.
  let held = $state.raw<string[]>([]);
  const groups = $derived(
    overviewGroups(listed, { state: stateOf, query, artifacts: made, held }),
  );
  function hold() {
    held = groups.flatMap((group) => group.rows.map((row) => row.session.id));
  }

  async function archive(session: Session, archived: boolean) {
    await sessions.mark(session.id, { archived });
    pokeFamily(rootId);
    pokeStarted(sessionId);
  }

  const nameOf = (session: Session) => session.name || 'untitled session';
</script>

<!-- svelte-ignore a11y_no_static_element_interactions (only holds the order still; the rows are the controls) -->
<div
  class="overview nowheel"
  onpointerenter={hold}
  onpointerleave={() => (held = [])}
>
  {#if parent}
    <button class="up" onclick={() => onopen(parent)}>
      <Icon name="arrow-up" size={16} />
      <span>started by {nameOf(parent)}</span>
    </button>
  {/if}

  {#if made.length}
    <section class="made" aria-label="artifacts">
      <h3>
        artifacts <span class="count">{made.length}</span>
        {#if made.length > STRIP}
          <Button
            variant="ghost"
            size="sm"
            aria-expanded={everyArtifact}
            onclick={() => (everyArtifact = !everyArtifact)}
          >
            {everyArtifact ? 'show fewer' : 'view all'}
          </Button>
        {/if}
      </h3>
      <div class="strip" class:every={everyArtifact}>
        {#each everyArtifact ? made : made.slice(0, STRIP) as artifact (artifact.id)}
          <button
            class="card"
            title={artifact.title}
            onclick={() => onartifact(artifact)}
          >
            <Icon name="trace-artifact" size={16} />
            <span>{artifact.title}</span>
          </button>
        {/each}
      </div>
    </section>
  {/if}

  {#if listed.length}
    <div class="find">
      <Input
        type="search"
        placeholder="find a session"
        aria-label="find a session"
        bind:value={query}
      />
    </div>
  {/if}

  {#each groups as group (group.state)}
    {@const open = !!query.trim() || !folded[group.state]}
    <section aria-label={group.state}>
      <button
        class="fold"
        aria-expanded={open}
        onclick={() => (folded[group.state] = !folded[group.state])}
      >
        <Icon name="chevron-right" size={16} />{group.state}
        <span class="count">{group.rows.length}</span>
      </button>
      {#if open}
        <ul>
          {#each group.rows as row (row.session.id)}{@render entry(row)}{/each}
        </ul>
      {/if}
    </section>
  {:else}
    {#if query.trim()}
      <p class="none">nothing matches</p>
    {:else if family && started}
      <p class="none">this session has not started any others</p>
    {:else if failed}
      <p class="none" role="alert">could not read the sessions; trying again</p>
    {:else}
      <p class="none" role="status">reading the sessions…</p>
    {/if}
  {/each}
  {#if sessions.problem}<p class="none" role="alert">{sessions.problem}</p>{/if}
</div>

{#snippet entry({ session, parent: above, artifacts: own }: OverviewRow)}
  {@const state = stateOf(session)}
  {@const blocked = !!session.status.blocking_reason}
  <li
    data-state={blocked ? 'blocked' : state}
    data-chip-target="session:{session.id}"
  >
    <button class="row" onclick={() => onopen(session)}>
      <Icon name={markOf(session)} size={16} />
      <span class="name" title={nameOf(session)}>{nameOf(session)}</span>
      <span class="live">
        {#if state === 'working' && !blocked}<LiveFace {session} />{/if}
      </span>
      <span class="when">{ago(session.activity_at)}</span>
      <span class="saying">{sayingOf(session)}</span>
      {#if session.model}<span class="model" title={session.model}>
          {modelName({ id: session.model })}
        </span>{/if}
      {#if above}<span class="above">under {nameOf(above)}</span>{/if}
    </button>
    {#if !session.closed && state !== 'working'}
      {@const archived = session.preferences.archived}
      <span class="act">
        <Button
          variant="ghost"
          size="sm"
          icon={archived ? 'archive' : 'check'}
          label="{archived ? 'unarchive' : 'archive'} {nameOf(session)}"
          title={archived ? 'unarchive' : 'archive'}
          onclick={() => archive(session, !archived)}
        />
      </span>
    {/if}
    {#each own as artifact (artifact.id)}
      <button
        class="product"
        title={artifact.title}
        onclick={() => onartifact(artifact)}
      >
        <Icon name="trace-artifact" size={16} />
        <span>{artifact.title}</span>
      </button>
    {/each}
  </li>
{/snippet}

<style>
  .overview {
    flex: 1 1 auto;
    min-height: 0;
    padding: var(--space-4);
    overflow-y: auto;
    overscroll-behavior: contain;
    font-size: calc(var(--type-xl) * var(--canvas-scale));
    line-height: 1.45;
    scrollbar-width: thin;
    scrollbar-color: var(--edge) transparent;
  }
  /* One size throughout, the chat's: weight and colour tell a heading, a name and a detail apart. */
  h3,
  .overview :global(.btn),
  .overview :global(.input) {
    font-size: inherit;
  }
  /* Undocked as a chip the list is as tall as itself, up to a cap. */
  :global(.window-slot[data-place='canvas'] .window.auto-height) .overview {
    max-height: 420px;
  }
  button:where(:not(:global(.btn))) {
    color: inherit;
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  button:where(:not(:global(.btn))):focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  @media (hover: hover) {
    :is(.row, .up, .product, .card):hover {
      background: var(--hover);
    }
    .fold:hover {
      color: var(--text);
    }
  }
  .up,
  .product,
  .card {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    min-width: 0;
  }
  :is(.up, .product, .card) > span,
  .name,
  .saying,
  .model,
  .above {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .up {
    width: 100%;
    padding: 6px var(--space-3);
  }
  .up,
  .product {
    color: var(--muted);
  }
  h3,
  .fold {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    margin: 0;
    padding: var(--space-4) var(--space-3) var(--space-2);
    color: var(--muted);
    font-weight: var(--weight-medium);
  }
  h3 :global(.btn) {
    margin-inline-start: auto;
  }
  .fold {
    width: 100%;
  }
  .fold > :global(.icon) {
    transition: transform var(--dur-quick) ease;
  }
  .fold[aria-expanded='true'] > :global(.icon) {
    transform: rotate(90deg);
  }
  .count {
    color: var(--faint);
    font-weight: var(--weight-regular);
    font-variant-numeric: tabular-nums;
  }
  .strip {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(140px, 1fr));
    gap: var(--space-3);
    padding: 0 var(--space-3) var(--space-3);
  }
  .card {
    padding: var(--space-3) var(--space-4);
    box-shadow: inset 0 0 0 1px var(--line);
  }
  .find {
    padding: var(--space-3) var(--space-3) 0;
  }
  ul {
    display: grid;
    gap: 1px;
    margin: 0;
    padding: 0;
    list-style: none;
  }
  li {
    position: relative;
    display: grid;
    min-width: 0;
  }
  /* Two lines on one edge: the name with when it moved, then what it is doing with its model. */
  .row {
    display: grid;
    grid-template-columns: auto minmax(0, max-content) minmax(0, 1fr) auto;
    align-items: baseline;
    column-gap: var(--space-3);
    min-width: 0;
    padding: 6px var(--space-3);
  }
  .row > :global(.icon) {
    align-self: center;
    color: var(--subagent);
  }
  .name {
    font-weight: var(--weight-medium);
  }
  .when,
  .saying,
  .model,
  .above {
    color: var(--muted);
  }
  .when {
    justify-self: end;
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .saying {
    grid-column: 2 / 4;
  }
  .model {
    grid-column: 4;
    max-width: 18ch;
  }
  .above {
    grid-column: 2 / -1;
  }
  /* The archive button takes the time's place while the row is pointed at. */
  .act {
    position: absolute;
    top: 4px;
    right: var(--space-2);
    opacity: 0;
  }
  li:focus-within .act {
    opacity: 1;
  }
  li:has(.act):focus-within .when {
    visibility: hidden;
  }
  @media (hover: hover) {
    li:hover .act {
      opacity: 1;
    }
    li:has(.act):hover .when {
      visibility: hidden;
    }
  }
  /* A finger has nothing to point with, so the button keeps a place of its own. */
  @media (hover: none) {
    .act {
      top: -1px;
      opacity: 1;
    }
    li:has(.act) .when {
      margin-inline-end: 30px;
    }
  }
  /* What it made hangs from the row by an elbow. */
  .product {
    position: relative;
    margin-inline-start: 26px;
    padding: 3px var(--space-3);
  }
  .product::before {
    position: absolute;
    top: 0;
    left: -10px;
    width: 8px;
    height: 50%;
    border: solid var(--edge);
    border-width: 0 0 1px 1px;
    border-end-start-radius: var(--r-sm);
    content: '';
  }
  [data-state='closed'] .name {
    color: var(--muted);
    text-decoration: line-through;
  }
  [data-state='closed'] .row > :global(.icon) {
    color: var(--muted);
  }
  [data-state='blocked'] :is(.saying, .row > :global(.icon)) {
    color: var(--warning);
  }
  .none {
    margin: 0;
    padding: var(--space-5) var(--space-3);
    color: var(--muted);
  }
</style>
