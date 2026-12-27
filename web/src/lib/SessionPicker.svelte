<script lang="ts">
  import type { Session } from './api';
  import { boards } from './board/boards.svelte';
  import { ago, place, rank, sessionPlace } from './ui/format';
  import { busy } from './transcript/live.svelte';
  import { layout } from './ui/layout.svelte';
  import Ask from './Ask.svelte';
  import LiveFace from './LiveFace.svelte';
  import FilterChips from './FilterChips.svelte';
  import FilterMenu from './FilterMenu.svelte';
  import Button from './ui/parts/Button.svelte';
  import InputGroup from './ui/parts/InputGroup.svelte';
  import Icon from './ui/foundation/Icon.svelte';
  import { FilterInput } from './sessions/filter-input.svelte';
  import FilterSuggest from './FilterSuggest.svelte';
  import SearchMatch from './SearchMatch.svelte';
  import { withTranscriptMatches } from './sessions/search-match';
  import { SessionSearch } from './sessions/session-search.svelte';
  import { notifications } from './sessions/notifications.svelte';
  import { pinOrder, sessions } from './sessions/sessions.svelte';
  import { doing, triage } from './sessions/triage';

  // The phone's way to pick a session, and its way to check on them. First
  // what waits on you, with a question's own words and a yes or no to send
  // back from here; then what is at work, each with what it is doing now;
  // then the few you come back to as tiles (pinned, then the ones opened
  // most, then today's), and everything else as a list under them. The
  // search is at the bottom, where the thumb is. While searching it is all
  // list.
  let { onnew, onselect }: { onnew?: () => void; onselect?: () => void } =
    $props();
  let query = $state('');
  let input = $state<HTMLInputElement>();

  function select(session: Pick<Session, 'id'>) {
    boards.openSession(session);
    onselect?.();
  }

  // The daemon answers a search a page at a time; the end of the list asks
  // for the next one.
  function reaching(node: HTMLElement) {
    const watcher = new IntersectionObserver((entries) => {
      if (entries.some((entry) => entry.isIntersecting)) void result.load();
    });
    watcher.observe(node);
    return { destroy: () => watcher.disconnect() };
  }

  /** Opens the chat and sends `text` there, where it is seen to go. */
  function answer(session: Session, text: string) {
    if (layout.phone) layout.open(session.id);
    else {
      boards.openSession(session);
      layout.focusSession(session.id);
    }
    onselect?.();
    layout.queue(session.id, session.activity?.latest_answer?.message_id, text);
  }

  const TILES = 6;
  const OFTEN = 3;
  const filter = new FilterInput({
    query: () => query,
    setQuery: (value) => (query = value),
    input: () => input,
    defaults: () => sessions.defaults,
  });
  const result = new SessionSearch(
    () => filter.activeTyped,
    () => filter.parsed.text,
  );
  const copies = $derived(sessions.mesh.saved(query));
  const shown = $derived(
    result.items.filter((session) => {
      if (sessions.mesh.copies.has(session.id)) return false;
      return filter.effective.archived || !session.preferences.archived;
    }),
  );

  const sorted = $derived.by(() => {
    const live = triage(
      shown.filter((s) => !sessions.mesh.blocked(s.id)),
      notifications.unread,
    );
    live.rest.push(...shown.filter((s) => sessions.mesh.blocked(s.id)));
    return live;
  });
  const triaged = $derived(sorted.needs.length + sorted.working.length > 0);
  const found = $derived(
    query || filter.hasTyped
      ? withTranscriptMatches(
          rank(shown, filter.parsed.text, (session) => [
            session.name,
            place(session.workspace),
            session.id,
          ]),
          shown,
          filter.parsed.text,
          result.current,
        )
      : [],
  );
  const empty = $derived(!copies.length && !found.length);
  const quiet = $derived.by(() => {
    if (!sessions.loaded || sessions.link !== 'online') return false;
    if (!shown.length || triaged || copies.length) return false;
    return !shown.some((s) => sessions.mesh.blocked(s.id));
  });
  const tiles = $derived.by(() => {
    const midnight = new Date().setHours(0, 0, 0, 0);
    const shown = sorted.rest;
    const pinned = shown
      .filter((session) => session.preferences.pinned)
      .sort(pinOrder);
    const often = shown
      .filter((session) => (session.preferences.opens ?? 0) >= OFTEN)
      .sort((a, b) => (b.preferences.opens ?? 0) - (a.preferences.opens ?? 0));
    const today = shown.filter(
      (session) => (Date.parse(session.activity_at ?? '') || 0) >= midnight,
    );
    return [...new Set([...pinned, ...often, ...today])].slice(0, TILES);
  });
  const rest = $derived(
    sorted.rest.filter((session) => !tiles.includes(session)),
  );
</script>

<div class="sessions">
  <div class="scroll">
    {#if copies.length}
      <section class="group" aria-label="saved copies">
        <h2>saved copies · read only</h2>
        {#each copies as copy (copy.id)}
          <button
            class="row"
            class:current={copy.id === layout.session}
            aria-current={copy.id === layout.session ? 'page' : undefined}
            onclick={() => select(copy)}
          >
            <span class="name">{sessions.mesh.title(copy.id, copy.name)}</span>
            <span class="when">
              {ago(new Date(copy.synced_at * 1000).toISOString())}
            </span>
          </button>
        {/each}
      </section>
    {/if}
    {#if query || filter.hasTyped}
      {#each found as session (session.id)}{@render row(session)}{/each}
      {#if result.more}
        {#key result.items}<div use:reaching class="more"></div>{/key}
      {/if}
      {#if result.failed}
        <div class="none">
          <p role="alert">could not search sessions</p>
          <Button
            size="lg"
            busy={result.loading}
            onclick={() => result.retry()}
          >
            try again
          </Button>
        </div>
      {:else if empty && !result.loading && !result.more}<p class="none">
          nothing matches <span aria-hidden="true">(・_・ )</span>
        </p>{/if}
    {:else}
      {#if quiet}
        <p class="calm" role="status">
          <span class="spark" aria-hidden="true">✦</span> all quiet: nothing needs
          you, nothing running
        </p>
      {/if}
      {#if sorted.needs.length}
        <section class="group" aria-labelledby="needs-you">
          <h2 id="needs-you">
            needs you <span class="count">{sorted.needs.length}</span>
          </h2>
          {#each sorted.needs as { session, need } (session.id)}
            <Ask
              {session}
              {need}
              current={session.id === layout.session}
              onopen={() => select(session)}
              onanswer={(text) => answer(session, text)}
            />
          {/each}
        </section>
      {/if}
      {#if sorted.working.length}
        <section class="group" aria-labelledby="working">
          <h2 id="working">
            working <span class="count">{sorted.working.length}</span>
          </h2>
          {#each sorted.working as session (session.id)}
            {@const now = doing(session)}
            <button
              class="row busy"
              class:current={session.id === layout.session}
              aria-current={session.id === layout.session ? 'page' : undefined}
              onclick={() => select(session)}
            >
              <span class="stack">
                <span class="name">
                  {sessions.mesh.title(session.id, session.name)}
                </span>
                {#if now}<span class="doing">{now}</span>{/if}
              </span>
              <LiveFace {session} />
            </button>
          {/each}
        </section>
      {/if}
      {#if triaged && (tiles.length || rest.length)}
        <h2 class="all">everything else</h2>
      {/if}
      {#if tiles.length}
        <div class="tiles">
          {#each tiles as session (session.id)}
            <button
              class="tile"
              class:current={session.id === layout.session}
              aria-current={session.id === layout.session ? 'page' : undefined}
              onclick={() => select(session)}
            >
              <span class="name">
                {sessions.mesh.title(session.id, session.name)}
              </span>
              <span class="foot">
                <span class="where">{sessionPlace(session)}</span>
                {#if busy(session)}<LiveFace {session} />{:else}<span
                    class="when"
                  >
                    {ago(session.activity_at)}
                  </span>{/if}
              </span>
            </button>
          {/each}
        </div>
      {/if}
      {#if tiles.length && rest.length}<hr class="dots" />{/if}
      {#each rest as session (session.id)}{@render row(session)}{/each}
      {#if sessions.loaded && !shown.length && !copies.length}<p class="none">
          no sessions yet <span aria-hidden="true">(・ω・)ﾉ</span>
        </p>{/if}
    {/if}
  </div>

  {#if filter.suggestions || filter.chips.length}
    <div class="filter-bar">
      {#if filter.suggestions}
        <FilterSuggest
          items={filter.suggestions.items}
          active={filter.activeIndex}
          up
          onhover={(index) => filter.setActive(index)}
          onpick={(token) => void filter.pick(token)}
        />
      {/if}
      <FilterChips
        chips={filter.chips}
        ontoggle={(chip) => void filter.flip(chip)}
      />
    </div>
  {/if}

  <div class="bottom">
    <InputGroup class="search">
      <Icon name="search" />
      <input
        bind:this={input}
        bind:value={query}
        placeholder="search sessions"
        aria-label="search sessions"
        spellcheck="false"
        autocomplete="off"
        enterkeyhint="go"
        oninput={filter.syncCursor}
        onclick={filter.syncCursor}
        onkeyup={filter.syncCursor}
        onkeydown={(event) => {
          if (
            filter.handleKey(event, { arrows: true, enter: true, escape: true })
          )
            return;
          const first = found[0] ?? copies[0];
          if (event.key === 'Enter' && first) select(first);
        }}
      />
      <FilterMenu {filter} up />
    </InputGroup>
    {#if onnew}
      <Button size="lg" icon="plus" label="new session" onclick={onnew} />
    {/if}
  </div>
</div>

{#snippet row(session: Session)}
  <button
    class="row"
    class:current={session.id === layout.session}
    aria-current={session.id === layout.session ? 'page' : undefined}
    onclick={() => select(session)}
  >
    <span class="stack">
      <span class="name">{sessions.mesh.title(session.id, session.name)}</span>
      {#if session.search_match}
        <SearchMatch match={session.search_match} query={result.text} />
      {/if}
    </span>
    {#if session.moved}<span class="when" title={sessionPlace(session)}>
        ↗ {session.moved.host}
      </span>{:else if session.move_pending}<span
        class="when"
        title={sessionPlace(session)}
      >
        moving to {session.move_pending.host} · checklist pending
      </span>{:else if busy(session)}<LiveFace {session} />{:else}<span
        class="when"
      >
        {ago(session.activity_at)}
      </span>{/if}
  </button>
{/snippet}

<style>
  .sessions {
    display: flex;
    flex: 1;
    min-height: 0;
    flex-direction: column;
  }
  .scroll {
    flex: 1;
    min-height: 0;
    padding: var(--space-2) var(--space-5) var(--space-5);
    overflow-y: auto;
    overscroll-behavior: contain;
  }
  .tiles {
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: var(--space-4);
    margin-bottom: var(--space-6);
  }
  /* The latest few, as the design system's cards: lifted, never outlined. */
  .tile {
    display: flex;
    flex-direction: column;
    justify-content: space-between;
    gap: var(--space-5);
    min-width: 0;
    min-height: 76px;
    padding: var(--space-6);
    color: var(--text);
    font: inherit;
    text-align: start;
    background: var(--raised);
    border: 0;
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
    cursor: pointer;
  }
  /* Pressing lays a step over the tile or row's own tone, so it never reads as a stripe. */
  .tile:active,
  .row:active {
    background-image: linear-gradient(var(--pressed), var(--pressed));
  }
  .tile:focus-visible,
  .row:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  .tile .name {
    display: -webkit-box;
    overflow: hidden;
    font-size: calc(var(--type-lg) * var(--ui-scale));
    line-height: 1.3;
    -webkit-line-clamp: 2;
    line-clamp: 2;
    -webkit-box-orient: vertical;
  }
  .foot {
    display: flex;
    align-items: baseline;
    justify-content: space-between;
    gap: var(--space-4);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .where {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .when {
    flex: none;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  /* The rest, as the design system's large rows. */
  .row {
    display: flex;
    align-items: baseline;
    gap: var(--space-5);
    width: 100%;
    min-height: 44px;
    padding: 10px var(--space-6);
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-xl) * var(--ui-scale));
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
  }
  /* Every other row on a step of the field's tone, so stripes don't read as
     tiles; three dots under the tiles. */
  .row:nth-of-type(odd) {
    background-color: color-mix(in oklab, var(--field) 55%, transparent);
  }
  /* The chat you are in, as the rail marks its current row. */
  .tile.current,
  .row.current {
    color: var(--accent-text);
    background-color: var(--accent-soft);
  }
  .dots {
    width: 36px;
    height: 6px;
    margin: 0 auto var(--space-6);
    background: radial-gradient(circle, var(--faint) 2.5px, transparent 3px) 0
      0 / 12px 6px repeat-x;
    border: 0;
    opacity: 0.6;
  }
  .row .name {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .none {
    margin: var(--space-7) 0;
    color: var(--muted);
    font-size: calc(var(--type-lg) * var(--ui-scale));
    text-align: center;
  }
  .none p {
    margin: 0 0 var(--space-4);
  }
  .filter-bar {
    position: relative;
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
    padding: var(--space-3) var(--space-5) var(--space-1);
  }
  /* The search sits on its own step of tone, so it never reads as one more row. */
  .bottom {
    display: flex;
    gap: var(--space-4);
    padding: 10px var(--space-5)
      calc(10px + env(safe-area-inset-bottom) * (1 - var(--keyboard, 0)));
    background: var(--ground);
    border-radius: 20px 20px 0 0;
  }
  /* The field's own width would push the new-session button off a cover
     screen as narrow as a Galaxy Z Fold's. */
  .bottom > :global(.search) {
    flex: 1;
    height: var(--h-lg);
  }
  /* The filter's ink as far in from the field's end as the search icon's from its start. */
  .bottom :global(.filter-menu) {
    margin-inline-end: -6px;
  }
  /* Below 16px, iOS zooms the page when the field takes focus. */
  .bottom input {
    font-size: max(16px, calc(var(--type-xl) * var(--ui-scale)));
  }
  /* What waits on you and what is at work, each under a quiet label. */
  .group {
    margin-bottom: var(--space-6);
  }
  h2 {
    display: flex;
    align-items: baseline;
    gap: var(--space-3);
    margin: var(--space-4) var(--space-6) var(--space-3);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .count {
    color: var(--muted);
    font-weight: var(--weight-regular);
  }
  .calm {
    margin: var(--space-4) var(--space-6) var(--space-6);
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .calm .spark {
    color: var(--brand-from);
  }
  /* A chat at work: its name, and under it what it is doing now. */
  .row.busy {
    align-items: center;
  }
  .stack {
    display: grid;
    flex: 1;
    min-width: 0;
    gap: var(--space-1);
  }
  .stack .name {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .doing {
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .all {
    margin-top: var(--space-2);
  }
</style>
