<script lang="ts">
  import type { Session } from './api';
  import { flash } from './board/board.svelte';
  import Button from './ui/parts/Button.svelte';
  import InputGroup from './ui/parts/InputGroup.svelte';
  import Icon from './ui/foundation/Icon.svelte';
  import { boards } from './board/boards.svelte';
  import { sessionTarget } from './api/transport';
  import { ago, homePath, movedPath, sessionPlace } from './ui/format';
  import { layout } from './ui/layout.svelte';
  import { busy } from './transcript/live.svelte';
  import Ask from './Ask.svelte';
  import { notifications } from './sessions/notifications.svelte';
  import { triage } from './sessions/triage';
  import LiveFace from './LiveFace.svelte';
  import { tick } from 'svelte';
  import FilterChips from './FilterChips.svelte';
  import FilterMenu from './FilterMenu.svelte';
  import { FilterInput } from './sessions/filter-input.svelte';
  import FilterSuggest from './FilterSuggest.svelte';
  import SearchMatch from './SearchMatch.svelte';
  import { SessionSearch } from './sessions/session-search.svelte';
  import { pinOrder, sessions } from './sessions/sessions.svelte';

  let {
    search = $bindable(),
    onnew,
    onopen,
  }: {
    search?: HTMLInputElement;
    onnew?: () => void;
    /**
     * A session was opened from here: a rail sliding over the canvas goes,
     * and beside a docked chat it shows the session there.
     */
    onopen?: (session: Pick<Session, 'id'>) => void;
  } = $props();
  let query = $state('');

  const filter = new FilterInput({
    query: () => query,
    setQuery: (value) => (query = value),
    input: () => search,
    defaults: () => sessions.defaults,
  });
  const result = new SessionSearch(
    () => filter.activeTyped,
    () => filter.parsed.text,
  );
  const found = $derived(
    result.items.filter((s) => !sessions.mesh.copies.has(s.id)),
  );
  const copies = $derived(sessions.mesh.saved(query));

  function handleSearchKey(event: KeyboardEvent) {
    if (filter.handleKey(event, { arrows: true, enter: true, escape: true }))
      return;
    if (event.key === 'Escape') {
      if (query) query = '';
      else filter.clear();
      search?.blur();
    }
  }
  const visible = $derived(
    found.filter((session) => !session.preferences.archived),
  );
  const archived = $derived(
    found.filter((session) => session.preferences.archived),
  );
  const empty = $derived.by(() => {
    if (!sessions.loaded || result.loading || result.more) return false;
    if (visible.length || copies.length) return false;
    return !(query || filter.effective.archived) || !archived.length;
  });
  let showArchived = $state(false);
  // Where a finger is the pointer, what waits on you comes first with its
  // yes and no, as on the phone, and leaves the dated sections below.
  const needs = $derived(
    layout.coarse && !query && !filter.hasTyped
      ? triage(
          visible.filter((s) => !sessions.mesh.blocked(s.id)),
          notifications.unread,
        ).needs
      : [],
  );
  const waiting = $derived(new Set(needs.map(({ session }) => session.id)));
  // Grouped as the terminal groups them: pinned, then by when they last moved.
  const DAY = 86_400_000;
  const sections = $derived.by(() => {
    const midnight = new Date().setHours(0, 0, 0, 0);
    const when = (session: Session) =>
      Date.parse(session.activity_at ?? '') || 0;
    const named: [string, (session: Session) => boolean][] = [
      ['pinned', (session) => session.preferences.pinned],
      ['today', (session) => when(session) >= midnight],
      ['this week', (session) => when(session) >= midnight - 6 * DAY],
      ['earlier', () => true],
    ];
    const left = visible
      .filter((session) => !waiting.has(session.id))
      .sort(pinOrder);
    return named
      .map(([label, belongs]) => {
        const rows = left.filter(belongs);
        for (const row of rows) left.splice(left.indexOf(row), 1);
        return { label, rows };
      })
      .filter((section) => section.rows.length);
  });
  // The session whose chat is the board's selected window reads as current.
  const current = $derived.by(() => {
    const board = boards.board;
    const window = board?.selected ? board.windows[board.selected] : undefined;
    return window?.type === 'session' ? window.data.sessionId : null;
  });
  const onBoard = $derived(
    new Set(
      boards.board?.list.flatMap((node) =>
        node.type === 'note' || node.type === 'artifact'
          ? []
          : [node.data.sessionId],
      ),
    ),
  );

  // Pinned rows move among themselves: dragged, or with Alt and the arrow keys.
  let dragging = $state<string | null>(null);
  let over = $state<{ id: string; after: boolean } | null>(null);

  const reorderable = $derived(
    new Set(
      sessions.pins
        .filter((pin) => !sessions.mesh.blocked(pin.id))
        .map((pin) => pin.id),
    ),
  );

  function pointed(event: DragEvent, session: Session) {
    if (!dragging || dragging === session.id || !reorderable.has(session.id))
      return;
    if (sessionTarget(dragging).machine !== sessionTarget(session.id).machine) {
      over = null;
      return;
    }
    event.preventDefault();
    const box = (event.currentTarget as HTMLElement).getBoundingClientRect();
    over = { id: session.id, after: event.clientY > box.top + box.height / 2 };
  }

  function dropped() {
    if (dragging && over) {
      const rest = sessions
        .pinsFor(dragging)
        .map((pin) => pin.id)
        .filter((id) => id !== dragging);
      const at = rest.indexOf(over.id);
      sessions.movePin(dragging, over.after ? (rest[at + 1] ?? null) : over.id);
    }
    dragging = over = null;
  }

  async function nudge(event: KeyboardEvent, session: Session) {
    if (
      !event.altKey ||
      !reorderable.has(session.id) ||
      (event.key !== 'ArrowUp' && event.key !== 'ArrowDown')
    )
      return;
    event.preventDefault();
    const ids = sessions.pinsFor(session.id).map((pin) => pin.id);
    const at = ids.indexOf(session.id);
    const button = event.currentTarget as HTMLElement;
    if (event.key === 'ArrowUp' ? at > 0 : at < ids.length - 1) {
      await sessions.movePin(
        session.id,
        event.key === 'ArrowUp' ? ids[at - 1] : (ids[at + 2] ?? null),
      );
      await tick();
      button.focus();
    }
  }

  // The end of the list asks the daemon for more when it scrolls into view.
  function reaching(node: HTMLElement) {
    const watcher = new IntersectionObserver((entries) => {
      if (entries.some((entry) => entry.isIntersecting)) void result.load();
    });
    watcher.observe(node);
    return { destroy: () => watcher.disconnect() };
  }

  function submit(event: SubmitEvent) {
    event.preventDefault();
    const first =
      visible[0] ??
      (query || filter.hasTyped || filter.effective.archived
        ? archived[0]
        : undefined);
    if (first) open(first);
    else if (copies[0]) open(copies[0]);
  }

  // An open session's window is shown and selected, and pulses once, so it
  // can be found wherever it sits.
  function open(session: Pick<Session, 'id'>) {
    const id = `session:${session.id}`;
    const known = !!boards.board?.windows[id];
    boards.openSession(session);
    if (known && !layout.phone) flash(id);
    onopen?.(session);
  }

  function answer(session: Session, text: string) {
    focus(session);
    layout.queue(session.id, session.activity?.latest_answer?.message_id, text);
  }

  // Full screen is the session as a plain chat over the canvas; the window
  // opens on the board too, so it is there when the chat closes.
  function focus(session: Session) {
    boards.openSession(session);
    layout.focusSession(session.id);
    onopen?.(session);
  }
</script>

<aside>
  <div class="search-wrap">
    <div class="top">
      <form class="search" onsubmit={submit}>
        <InputGroup>
          <Icon name="search" />
          <input
            bind:this={search}
            bind:value={query}
            placeholder="filter sessions"
            aria-label="filter sessions"
            spellcheck="false"
            oninput={filter.syncCursor}
            onclick={filter.syncCursor}
            onkeyup={filter.syncCursor}
            onkeydown={handleSearchKey}
          />
          <kbd>/</kbd>
          <FilterMenu {filter} />
        </InputGroup>
      </form>
      {#if onnew}
        <Button
          icon="plus"
          label="new session"
          title="new session (S)"
          onclick={onnew}
        >
          <kbd>S</kbd>
        </Button>
      {/if}
    </div>
    {#if filter.suggestions}
      <FilterSuggest
        items={filter.suggestions.items}
        active={filter.activeIndex}
        onhover={(index) => filter.setActive(index)}
        onpick={(token) => void filter.pick(token)}
      />
    {/if}
  </div>
  {#if filter.chips.length}
    <div class="chips-wrap">
      <FilterChips
        chips={filter.chips}
        ontoggle={(chip) => void filter.flip(chip)}
      />
    </div>
  {/if}

  <nav aria-label="sessions">
    {#if needs.length}
      <h3>needs you<span class="count">{needs.length}</span></h3>
      <div class="needs" role="group" aria-label="needs you">
        {#each needs as { session, need } (session.id)}
          <Ask
            {session}
            {need}
            dense
            current={current === session.id}
            onopen={() => open(session)}
            onanswer={(text) => answer(session, text)}
          />
        {/each}
      </div>
    {/if}
    {#each sections as section (section.label)}
      <h3>{section.label}<span class="count">{section.rows.length}</span></h3>
      <div class="rows" role="group" aria-label={section.label}>
        {#each section.rows as session (session.id)}{@render row(
            session,
          )}{/each}
      </div>
    {/each}
    {#if archived.length}
      <button
        class="fold"
        aria-expanded={showArchived || !!query || !!filter.effective.archived}
        onclick={() => (showArchived = !showArchived)}
      >
        <Icon name="chevron-right" size={14} />archived<span class="count">
          {archived.length}
        </span>
      </button>
      {#if showArchived || query || filter.effective.archived}
        <div class="rows" role="group" aria-label="archived">
          {#each archived as session (session.id)}{@render row(session)}{/each}
        </div>
      {/if}
    {/if}
    {#if copies.length}
      <h3>
        saved copies · read only<span class="count">{copies.length}</span>
      </h3>
      <div class="rows" role="group" aria-label="saved copies">
        {#each copies as copy (copy.id)}
          <div
            class="row"
            class:open={onBoard.has(copy.id)}
            class:current={current === copy.id}
          >
            <button
              class="main"
              aria-current={current === copy.id ? 'page' : undefined}
              onclick={() => open(copy)}
            >
              <span class="name">{copy.name || copy.session}</span>
              <span class="when">
                {ago(new Date(copy.synced_at * 1000).toISOString())}
              </span>
              <span class="where">
                {sessions.mesh.label(sessionTarget(copy.id).machine)}
              </span>
            </button>
          </div>
        {/each}
      </div>
    {/if}
    {#if sessions.problem}<p class="none" role="alert">
        {sessions.problem}
      </p>{/if}
    {#if result.failed}
      <div class="none">
        <p role="alert">could not search sessions</p>
        <Button busy={result.loading} onclick={() => result.retry()}>
          try again
        </Button>
      </div>
    {:else if empty}
      <p class="none">
        {query || filter.hasTyped ? 'nothing matches' : 'no sessions yet'}
        <span aria-hidden="true">
          {query || filter.hasTyped ? '(・_・ )' : '(・ω・)ﾉ'}
        </span>
      </p>
    {:else if !copies.length && !sessions.loaded && sessions.link === 'connecting'}
      {#each { length: 6 } as _}<div class="ghost"></div>{/each}
    {/if}
    {#if result.more}
      {#key result.items}<div class="more" use:reaching></div>{/key}
    {/if}
  </nav>
</aside>

{#snippet row(session: Session)}
  {@const machine = sessionTarget(session.id).machine}
  {@const label = sessions.mesh.label(machine)}
  <div
    class="row"
    class:open={onBoard.has(session.id)}
    class:current={current === session.id}
    class:archived={session.preferences.archived}
    class:dragging={dragging === session.id}
    class:before={over?.id === session.id && !over.after}
    class:after={over?.id === session.id && over.after}
    draggable={reorderable.has(session.id)}
    role="presentation"
    ondragstart={() => {
      if (reorderable.has(session.id)) dragging = session.id;
    }}
    ondragover={(event) => pointed(event, session)}
    ondrop={dropped}
    ondragend={() => (dragging = over = null)}
  >
    <button
      class="main"
      aria-current={current === session.id ? 'page' : undefined}
      onclick={() => open(session)}
      onkeydown={(event) => nudge(event, session)}
      title="{session.name}\n{session.moved
        ? `moved to ${session.moved.host}:${movedPath(session.moved.workspace)}`
        : session.move_pending
          ? `${homePath(session.workspace)}\nmoving to ${session.move_pending.host} · checklist pending`
          : homePath(session.workspace)}{reorderable.has(session.id)
        ? '\nmove: drag, or Alt + ↑ ↓'
        : ''}"
    >
      <span class="name">
        {#if session.acp}<span class="kind" aria-label="ACP agent">
            <Icon name="bot" size={14} />
          </span>{/if}
        {#if session.preferences.pinned}<span class="star" aria-label="pinned">
            ★
          </span>{/if}{session.name || 'untitled session'}
      </span>
      {#if busy(session)}
        <span class="when"><LiveFace {session} /></span>
      {:else}
        <span class="when">{ago(session.activity_at)}</span>
      {/if}
      <span class="where">
        {label ? `${label} · ` : ''}{sessionPlace(session)}
      </span>
      {#if session.search_match}
        <span class="matched">
          <SearchMatch match={session.search_match} query={result.text} />
        </span>
      {/if}
    </button>
    {#if !sessions.mesh.blocked(session.id)}
      <span class="actions">
        <Button
          variant="ghost"
          size="sm"
          icon="maximize-corners"
          label="open full screen"
          title="open full screen"
          onclick={() => focus(session)}
        />
        {#if !session.preferences.archived}
          <Button
            variant="ghost"
            size="sm"
            icon="pin"
            label={session.preferences.pinned ? 'unpin' : 'pin'}
            title={session.preferences.pinned ? 'unpin' : 'pin'}
            pressed={session.preferences.pinned}
            onclick={() =>
              sessions.mark(session.id, {
                pinned: !session.preferences.pinned,
              })}
          />
        {/if}
        <Button
          variant="ghost"
          size="sm"
          icon="archive"
          label={session.preferences.archived ? 'unarchive' : 'archive'}
          title={session.preferences.archived ? 'unarchive' : 'archive'}
          onclick={() =>
            sessions.mark(session.id, {
              archived: !session.preferences.archived,
            })}
        />
      </span>
    {/if}
  </div>
{/snippet}

<style>
  /* The rail: sessions grouped by when they last moved, as the design
     system's sidebar draws them. */
  aside {
    position: relative;
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    min-height: 0;
    padding: var(--space-4) var(--space-4) 0;
    background: var(--rail);
  }
  /* The filter, and beside it a new session. */
  .search-wrap {
    position: relative;
  }
  .top {
    display: flex;
    gap: var(--space-3);
    margin-bottom: var(--space-2);
  }
  .search {
    display: flex;
    flex: 1;
    min-width: 0;
  }
  .search > :global(.input-group) {
    flex: 1;
    /* the placeholder has to fit beside the key and filter button */
    gap: var(--space-2);
    padding-inline: 8px 2px;
  }
  .search:focus-within kbd {
    display: none;
  }
  .chips-wrap {
    margin-bottom: var(--space-2);
  }
  .more {
    height: 1px;
  }
  nav {
    flex: 1;
    min-height: 0;
    padding-bottom: var(--space-5);
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
    scrollbar-color: var(--edge) transparent;
  }
  /* A group's heading: quiet and small, with its count. */
  h3,
  .fold {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    margin: var(--space-5) 0 0;
    padding: var(--space-4) var(--space-4) var(--space-2);
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  nav > h3:first-child {
    margin-top: 0;
  }
  .rows {
    display: grid;
    gap: 1px;
  }
  .needs {
    padding: 0 var(--space-2);
  }
  .count {
    color: var(--faint);
    font-weight: var(--weight-regular);
  }
  .star {
    margin-right: 5px;
    color: var(--agent);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .row {
    --row: var(--rail);
    position: relative;
    border-radius: var(--r-md);
    background-color: var(--row);
    transition: background-color var(--dur-quick) ease;
  }
  .main {
    display: grid;
    grid-template-columns: 1fr auto;
    grid-template-areas: 'name when' 'where where' 'match match';
    align-items: baseline;
    gap: 0 var(--space-5);
    width: 100%;
    min-height: 30px;
    padding: var(--space-3) var(--space-4);
    color: var(--text);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: inherit;
    cursor: pointer;
  }
  .main:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  .archived .main {
    opacity: 0.65;
  }
  .row.dragging {
    opacity: 0.45;
  }
  /* Where a dragged pin would land: a line in the accent on that side of the row. */
  .row.before {
    box-shadow: 0 -2px 0 var(--accent);
  }
  .row.after {
    box-shadow: 0 2px 0 var(--accent);
  }
  /* Open, pin and archive sit over the time while the row is pointed at or
     has focus within, on the row's own tone. */
  .actions {
    position: absolute;
    top: var(--space-1);
    right: var(--space-1);
    display: none;
    gap: var(--space-1);
    background-color: var(--row);
    background-image: inherit;
    border-radius: var(--r-sm);
  }
  .row:hover .actions,
  .row:focus-within .actions {
    display: flex;
  }
  /* On a touch screen: rows a finger hits, and with no keyboard or trackpad
     (keyboard.ts), no keys to press. */
  @media (pointer: coarse) {
    .main {
      min-height: 44px;
      padding: var(--space-4) var(--space-5);
    }
  }
  :global(html[data-touch]) .top kbd {
    display: none;
  }
  .fold {
    width: 100%;
    margin-bottom: var(--space-2);
    font-family: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
  }
  .fold:hover {
    color: var(--text);
  }
  .fold:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  .fold > :global(.icon) {
    margin-inline-start: -2px;
    transition: transform var(--dur-quick) ease;
  }
  .fold[aria-expanded='true'] > :global(.icon) {
    transform: rotate(90deg);
  }
  .row:hover {
    background-image: linear-gradient(var(--hover), var(--hover));
  }
  /* Open on the board: a half step of the selection's tint, the selected
     window's session the full step in the accent's ink, opaque so a run of
     open rows reads as one block, its meeting corners squared. Hover still
     lays its step over it. */
  .rows > .row.open {
    --row: color-mix(in oklab, var(--rail), var(--accent-soft) 60%);
  }
  .rows > .row.current {
    --row: var(--accent-soft);
  }
  .row.current .main {
    color: var(--accent-text);
  }
  .row.open:has(+ .row.open) {
    border-bottom-right-radius: 0;
    border-bottom-left-radius: 0;
  }
  /* The rows sit at fractional heights, so the edges the two meet on come out
     half covered; a pixel of the tint over the join closes it. */
  .row.open + .row.open {
    border-top-left-radius: 0;
    border-top-right-radius: 0;
    box-shadow: 0 -1px 0 var(--row);
  }
  /* An ACP agent's session carries a small mark before its name, like the pinned star. */
  .kind {
    display: inline-flex;
    margin-inline-end: var(--space-2);
    vertical-align: -2px;
    color: var(--muted);
  }
  .row.current .kind {
    color: var(--accent-text);
  }
  .name {
    grid-area: name;
    overflow: hidden;
    font-size: calc(var(--type-md) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .when {
    grid-area: when;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .where {
    grid-area: where;
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .matched {
    grid-area: match;
    min-width: 0;
    margin-top: var(--space-1);
  }
  .none {
    margin: var(--space-6) var(--space-4);
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .none p {
    margin: 0 0 var(--space-4);
  }
  /* While the list loads: rows' shapes, shimmering. */
  .ghost {
    height: 38px;
    margin: var(--space-1) 0 var(--space-3);
    background: linear-gradient(
        90deg,
        var(--field) 30%,
        color-mix(in oklab, var(--field), var(--surface) 60%) 50%,
        var(--field) 70%
      )
      0 0 / 300% 100%;
    border-radius: var(--r-md);
    animation: shimmer 1.6s linear infinite;
  }
  @keyframes shimmer {
    from {
      background-position: 100% 0;
    }
    to {
      background-position: 0 0;
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .ghost,
    .fold > :global(.icon) {
      animation: none;
      transition: none;
    }
  }
</style>
