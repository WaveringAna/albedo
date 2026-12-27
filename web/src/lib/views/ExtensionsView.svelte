<script lang="ts">
  import {
    choiceQuestion,
    displayName,
    globalOn,
    shelfOf,
    strategy,
  } from '../settings/extensionChoice';
  import { untrack, type Snippet } from 'svelte';
  import { sessionTarget } from '../api/transport';
  import { mesh } from '../pairing/mesh.svelte';
  import {
    ApiError,
    extensionChoices,
    selectExtensions,
    reloadSession,
    type CatalogCandidate,
    type ExtensionChoices,
  } from '../api';
  import Icon from '../ui/foundation/Icon.svelte';
  import Badge from '../ui/parts/Badge.svelte';
  import Button from '../ui/parts/Button.svelte';
  import InputGroup from '../ui/parts/InputGroup.svelte';
  import Select from '../ui/parts/Select.svelte';
  import Switch from '../ui/parts/Switch.svelte';

  // Without a session this is the global page (settings): one column of
  // defaults for new sessions, no overrides and no reload.
  // `below` is extra controls under the search row; settings puts its session picker there.
  let {
    sessionId,
    onbusy,
    below,
    ondefaults,
    configure,
  }: {
    sessionId?: string;
    onbusy?: (busy: boolean) => void;
    ondefaults?: () => void;
    configure?: (owner: string) => (() => void) | undefined;
    below?: Snippet;
  } = $props();
  const scoped = $derived(sessionId !== undefined);
  const machine = $derived(sessionTarget(sessionId ?? '').machine);
  const memoryOrder = [
    'rolling',
    'coding-lcm',
    'persistent-agent',
    'snapcompact',
    'notes',
  ];
  const shelves = [
    { id: 'memory' },
    { id: 'reach' },
    { id: 'channels' },
    { id: 'providers' },
    { id: 'builtins' },
  ];
  let data = $state<ExtensionChoices | null>(null);
  let loading = $state(true);
  let saving = $state(false);
  let error = $state('');
  let notice = $state('');
  let query = $state('');
  let folded = $state(new Set(['providers', 'builtins']));
  let detail = $state<string | null>(null);
  let scroller = $state<HTMLDivElement>();
  let pinned = $state<string | null>(null);
  let pinnedLift = $state(0);
  const pinnedShelf = $derived(shelves.find((shelf) => shelf.id === pinned));
  function trackShelf() {
    if (!scroller) return;
    const bounds = scroller.getBoundingClientRect();
    const scale = bounds.height / scroller.clientHeight || 1;
    const headings = [
      ...scroller.querySelectorAll<HTMLElement>('[data-shelf]'),
    ];
    const current = headings
      .filter((heading) => {
        const rect = heading.getBoundingClientRect();
        return rect.top <= bounds.top + rect.height;
      })
      .at(-1);
    pinned = current?.dataset.shelf ?? null;
    pinnedLift = current
      ? Math.max(0, (current.getBoundingClientRect().top - bounds.top) / scale)
      : 0;
  }
  $effect(() => {
    query;
    folded;
    data;
    queueMicrotask(trackShelf);
  });
  type Change = {
    name: string;
    scope: 'global' | 'session';
    choices: Record<string, boolean | null>;
    question: string;
  };
  let pending = $state<Change | null>(null);
  const items = $derived(data?.candidates ?? []);
  const own = $derived(
    items.filter((item) => item.session_override !== null).length,
  );
  const selected = $derived(items.find((item) => item.id === detail));
  const strategies = $derived(items.filter(strategy));
  const busy = $derived(loading || saving);
  $effect(() => {
    onbusy?.(saving);
  });
  const titles = $derived(
    new Map(items.map((item) => [item.id, displayName(item)])),
  );
  const matches = (item: CatalogCandidate) =>
    `${item.id} ${displayName(item)} ${item.extension?.summary ?? ''} ${item.description}`
      .toLowerCase()
      .includes(query.trim().toLowerCase());
  const count = (rows: CatalogCandidate[]) => {
    const on = rows.filter(globalOn).length;
    return on === rows.length ? 'all on' : `${on} on`;
  };
  const ownCount = (rows: CatalogCandidate[]) => {
    const n = rows.filter((item) => item.session_override !== null).length;
    return n ? `${n} own` : 'this session follows';
  };

  let reads = 0;
  async function refresh() {
    const read = ++reads;
    loading = true;
    pending = null;
    try {
      const next = await extensionChoices(sessionId);
      if (read === reads) data = next;
    } catch (cause) {
      if (read === reads)
        error = `couldn't read extensions: ${(cause as Error).message}`;
    } finally {
      if (read === reads) loading = false;
    }
  }
  // Reads on mount and again whenever the session changes, so the search and
  // folds stay as they are while the choices are replaced.
  $effect(() => {
    sessionId;
    untrack(() => {
      data = null;
      detail = null;
      error = '';
      notice = '';
      void refresh();
    });
  });

  function ask(
    item: CatalogCandidate,
    scope: 'global' | 'session',
    value: boolean | null,
  ) {
    error = '';
    notice = '';
    detail = item.id;
    const choices = { [item.id]: value };
    const question = choiceQuestion(item, scope, value, strategies);
    pending = { name: displayName(item), scope, choices, question };
  }

  function followMemory() {
    pending = {
      name: 'memory',
      scope: 'session',
      choices: Object.fromEntries(strategies.map((item) => [item.id, null])),
      question:
        'follow the all-sessions memory choice again? this reloads the session.',
    };
    error = '';
    notice = '';
  }

  async function save() {
    if (!pending || !data || busy) return;
    const change = pending;
    const target = sessionId;
    saving = true;
    error = '';
    notice = `saving ${change.name}…`;
    let saved = false;
    try {
      await selectExtensions(
        target,
        change.scope,
        change.choices,
        change.scope === 'global' ? data.globalETag : data.sessionETag,
      );
      saved = true;
      if (target !== sessionId) return;
      pending = null;
      if (change.scope === 'global') {
        ondefaults?.();
        notice = 'saved for all sessions. reload open sessions to apply it.';
      } else if (sessionId !== undefined) {
        notice = 'saved for this session. reloading it now…';
        const result = (await reloadSession(sessionId)).session;
        if (target !== sessionId) return;
        notice =
          result?.state === 'applied'
            ? `choice saved · session reloaded${result.restart_required ? ' · kernel restart required' : ''}`
            : `choice saved · reload ${result?.state ?? 'not confirmed'}`;
        if (result?.failure) error = result.failure.detail;
        if (result?.warnings.length)
          notice += ` · ${result.warnings.map((warning) => warning.detail).join(' · ')}`;
      }
    } catch (cause) {
      if (target !== sessionId) return;
      if (cause instanceof ApiError && cause.status === 412) {
        pending = null;
        notice = '';
        error =
          'the configuration changed. review the refreshed choices before saving.';
      } else {
        notice = '';
        error = `${saved ? "choice saved. couldn't reload this session" : "couldn't save the choice"}: ${(cause as Error).message}`;
      }
    } finally {
      if (target === sessionId) await refresh();
      saving = false;
    }
  }
</script>

{#snippet heading(
  shelf: (typeof shelves)[number],
  all: CatalogCandidate[],
  open: boolean,
)}
  <div class="shelf grid">
    <button
      class="shelf-toggle"
      aria-expanded={open}
      onclick={() => {
        const next = new Set(folded);
        if (next.has(shelf.id)) next.delete(shelf.id);
        else next.add(shelf.id);
        folded = next;
      }}
    >
      <Icon name="chevron-right" class={open ? 'chev open' : 'chev'} />
      <strong>{shelf.id}</strong><span class="count">{all.length}</span>
    </button>
    <span class="column">all sessions</span>{#if scoped}<span class="column">
        this session
      </span>{/if}
  </div>
{/snippet}

<div
  class="extensions nowheel holds-wheel"
  class:global={!scoped}
  aria-busy={busy}
>
  <div class="toolbar">
    <InputGroup class="search">
      <Icon name="search" />
      <input
        type="search"
        aria-label="search extensions"
        placeholder="search extensions"
        bind:value={query}
      />
    </InputGroup>
    {#if scoped && own}<Badge tone="accent">
        {own} own {own === 1 ? 'choice' : 'choices'} here
      </Badge>{/if}
    <Button
      icon="refresh-cw"
      disabled={busy}
      onclick={() => {
        error = '';
        notice = '';
        void refresh();
      }}
    >
      refresh
    </Button>
  </div>
  {#if below}<div class="below">{@render below()}</div>{/if}
  <div class="feedback" aria-live="polite">
    {#if error}<p class="error">
        <span aria-hidden="true">(｡•︿•｡)</span>
        {error}
      </p>{/if}
    {#if notice}<p>{notice}</p>{/if}
    {#if pending}
      <div class="confirm">
        <Icon name="circle-help" />
        <p>{machine ? `${mesh.label(machine)} · ` : ''}{pending.question}</p>
        <span class="actions">
          <Button
            variant="ghost"
            size="sm"
            disabled={busy}
            onclick={() => (pending = null)}
          >
            cancel
          </Button>
          <Button
            variant="primary"
            size="sm"
            disabled={busy && !saving}
            busy={saving}
            onclick={save}
          >
            confirm
          </Button>
        </span>
      </div>
    {/if}
  </div>
  <div class="scroll" bind:this={scroller} onscroll={trackShelf}>
    <div class="pinned">
      {#if pinnedShelf}
        {@render heading(
          pinnedShelf,
          items.filter((item) => shelfOf(item) === pinnedShelf.id),
          !!query.trim() || !folded.has(pinnedShelf.id),
        )}
      {/if}
    </div>
    {#if loading && !data}<p class="empty" role="status">
        <span aria-hidden="true">(・ω・)</span> reading extensions…
      </p>
    {:else if data && !items.some(matches)}<p class="empty">
        <span aria-hidden="true">(・_・)</span> no extensions match this search
      </p>{/if}
    {#each shelves as shelf (shelf.id)}
      {@const all = items
        .filter((item) => shelfOf(item) === shelf.id)
        .sort((a, b) =>
          shelf.id === 'memory'
            ? memoryOrder.indexOf(a.id) - memoryOrder.indexOf(b.id)
            : 0,
        )}
      {@const rows = all.filter(matches)}
      {@const open = !!query.trim() || !folded.has(shelf.id)}
      {#if rows.length}
        <section aria-label={shelf.id}>
          <div
            data-shelf={shelf.id}
            style:visibility={pinned === shelf.id ? 'hidden' : undefined}
            style:margin-bottom={pinned === shelf.id
              ? `${-pinnedLift}px`
              : undefined}
            inert={pinned === shelf.id}
          >
            {@render heading(shelf, all, open)}
          </div>
          {#if !open}
            <div class="fold-summary grid">
              <span></span><span>{count(all)}</span>{#if scoped}<span>
                  {ownCount(all)}
                </span>{/if}
            </div>
          {:else}
            {#if shelf.id === 'builtins'}<p class="warning">
                turning a builtin off also turns off what needs it.
              </p>{/if}
            {#if shelf.id === 'memory'}<div class="memory-follow">
                <span>
                  one memory strategy, with notes as a layer
                </span>{#if scoped}<Button
                    size="sm"
                    disabled={busy ||
                      !strategies.some(
                        (item) => item.session_override !== null,
                      )}
                    onclick={followMemory}
                  >
                    follow all sessions
                  </Button>{/if}
              </div>{/if}
            {#each rows as item (item.id)}
              {@const memory = strategy(item)}
              <div class="row grid" class:own={item.session_override !== null}>
                <button
                  class="identity"
                  aria-expanded={detail === item.id}
                  onclick={() => (detail = detail === item.id ? null : item.id)}
                >
                  <strong>
                    {item.id === 'notes'
                      ? `+ ${displayName(item)}`
                      : displayName(item)}
                  </strong><span>
                    {item.extension?.summary ?? item.description}
                  </span>
                </button>
                <div class="control">
                  <span class="phone-label">all sessions</span>
                  {#if memory}<input
                      class="radio"
                      type="radio"
                      name="memory-global-{sessionId ?? 'all'}"
                      aria-label="{displayName(item)} for all sessions"
                      checked={globalOn(item)}
                      disabled={busy}
                      onclick={(event) => {
                        event.preventDefault();
                        ask(item, 'global', true);
                      }}
                    />
                  {:else}<Switch
                      checked={globalOn(item)}
                      aria-label="{displayName(item)} for all sessions"
                      disabled={busy}
                      onclick={(event) => {
                        event.preventDefault();
                        ask(item, 'global', !globalOn(item));
                      }}
                    />{/if}
                </div>
                {#if scoped}<div class="control">
                    <span class="phone-label">this session</span>
                    {#if memory}<input
                        class="radio"
                        type="radio"
                        name="memory-session-{sessionId}"
                        aria-label="{displayName(item)} for this session"
                        checked={item.session_override === true}
                        disabled={busy}
                        onclick={(event) => {
                          event.preventDefault();
                          ask(item, 'session', true);
                        }}
                      />
                    {:else}<div
                        class="segments"
                        role="group"
                        aria-label="{displayName(item)} for this session"
                      >
                        {#each [{ label: 'follow', value: null }, { label: 'on', value: true }, { label: 'off', value: false }] as choice (choice.label)}
                          <button
                            aria-label="{choice.label} {displayName(
                              item,
                            )} for this session"
                            aria-pressed={item.session_override ===
                              choice.value}
                            disabled={busy}
                            onclick={() => ask(item, 'session', choice.value)}
                          >
                            {choice.label}
                          </button>
                        {/each}
                      </div>
                      <Select
                        size="sm"
                        class="phone-select"
                        aria-label="{displayName(item)} for this session"
                        value={item.session_override === null
                          ? 'follow'
                          : item.session_override
                            ? 'on'
                            : 'off'}
                        disabled={busy}
                        onchange={(event) => {
                          const value = event.currentTarget.value;
                          event.currentTarget.value =
                            item.session_override === null
                              ? 'follow'
                              : item.session_override
                                ? 'on'
                                : 'off';
                          ask(
                            item,
                            'session',
                            value === 'follow' ? null : value === 'on',
                          );
                        }}
                      >
                        <option value="follow">follow</option><option
                          value="on"
                        >
                          on
                        </option><option value="off">off</option>
                      </Select>{/if}
                  </div>{/if}
              </div>
              {#if selected?.id === item.id}
                {@const openSettings = machine
                  ? undefined
                  : configure?.(item.id)}
                <div class="detail">
                  <p>{selected.description}</p>
                  {#if openSettings}<Button
                      size="sm"
                      icon="settings"
                      onclick={openSettings}
                    >
                      open settings
                    </Button>{/if}
                  <dl>
                    {#if scoped}<dt>this session</dt>
                      <dd>
                        {selected.session_override === null
                          ? 'follows all sessions'
                          : selected.session_override
                            ? "on, this session's own choice"
                            : "off, this session's own choice"}
                      </dd>{/if}
                    {#if selected.dependencies.length}<dt>needs</dt>
                      <dd>
                        {selected.dependencies
                          .map((id) => titles.get(id) ?? id)
                          .join(', ')}
                      </dd>{/if}
                    {#if selected.extension?.tools.length || selected.extension?.python_modules.length}<dt>
                        provides
                      </dt>
                      <dd>
                        {[
                          ...(selected.extension?.tools ?? []),
                          ...(selected.extension?.python_modules ?? []),
                        ].join(', ')}
                      </dd>{/if}
                  </dl>
                  {#if selected.quarantined}<p class="error">
                      quarantined: {selected.diagnostic?.detail ??
                        'unavailable'}
                    </p>{/if}
                </div>{/if}
            {/each}
          {/if}
        </section>
      {/if}
    {/each}
  </div>
  <footer>
    {items.length} extensions · {items.filter(
      scoped ? (item) => item.effective_enabled : globalOn,
    ).length} on{scoped ? ' here' : ''}
  </footer>
</div>

<style>
  .extensions {
    display: flex;
    flex-direction: column;
    height: 100%;
    min-height: 0;
    min-width: 0;
    overflow: clip;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    container-type: inline-size;
  }
  .toolbar {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: var(--space-4);
    padding: var(--space-6) var(--space-6) var(--space-5);
  }
  .toolbar :global(.search) {
    flex: 1;
    min-width: 130px;
  }
  .toolbar :global(.search input::-webkit-search-cancel-button) {
    display: none;
  }
  .below {
    padding: 0 var(--space-6) var(--space-5);
  }
  .feedback {
    flex: none;
    padding: 0 var(--space-6);
  }
  .feedback p {
    margin: 0 0 var(--space-5);
  }
  .error {
    color: var(--danger);
  }
  /* A question before a change: the artifact's neutral alert, its actions at the end. */
  .confirm {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    margin-bottom: var(--space-5);
    padding: 10px 12px;
    background: var(--field);
    border-radius: var(--r-lg);
  }
  .confirm > :global(.icon) {
    color: var(--muted);
  }
  .feedback .confirm p {
    flex: 1;
    margin: 0;
  }
  .confirm .actions {
    display: flex;
    gap: var(--space-3);
  }
  .scroll {
    flex: 1;
    min-height: 0;
    padding: 0 var(--space-6) var(--space-7);
    overflow: auto;
  }
  section {
    display: contents;
  }
  .grid {
    display: grid;
    grid-template-columns: minmax(0, 1fr) 100px 130px;
    gap: var(--space-5);
    align-items: center;
  }
  .global .grid {
    grid-template-columns: minmax(0, 1fr) 100px;
  }
  .pinned {
    position: sticky;
    top: 0;
    height: 0;
    z-index: 2;
  }
  /* A shelf's heading: the artifact table's header row, over its rows. */
  .shelf {
    padding: var(--space-6) 12px var(--space-3);
    background: var(--surface);
    border-bottom: 1px solid var(--line);
  }
  .shelf-toggle {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    width: fit-content;
    min-width: 0;
    margin: 0 -6px;
    padding: 4px 6px;
    color: var(--text);
    font: inherit;
    font-weight: var(--weight-medium);
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
  }
  .shelf-toggle:hover {
    background: var(--hover);
  }
  .shelf-toggle strong {
    font-weight: var(--weight-medium);
  }
  .shelf-toggle :global(.chev) {
    --icon: 14px;
    color: var(--muted);
    transition: transform var(--dur-base) var(--ease-out);
  }
  .shelf-toggle :global(.chev.open) {
    transform: rotate(90deg);
  }
  .count,
  .column {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-weight: var(--weight-medium);
  }
  .count {
    font-variant-numeric: tabular-nums;
  }
  .column {
    text-align: center;
  }
  .row {
    min-height: 40px;
    padding: var(--space-3) 12px;
    border-bottom: 1px solid var(--line);
    transition: background-color var(--dur-quick) ease;
  }
  .row:hover {
    background: var(--hover);
  }
  .row.own {
    background: color-mix(in oklab, var(--accent) 8%, transparent);
  }
  .identity {
    display: flex;
    flex-direction: column;
    gap: var(--space-1);
    min-width: 0;
    padding: 0;
    color: var(--text);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-xs);
    cursor: pointer;
  }
  .identity strong {
    font-weight: var(--weight-medium);
  }
  .identity span {
    max-width: 100%;
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .control {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: var(--space-3);
  }
  /* The artifact's radio. */
  .radio {
    display: inline-grid;
    flex: none;
    place-items: center;
    width: 16px;
    height: 16px;
    margin: 0;
    background: var(--raised);
    border-radius: 50%;
    box-shadow: inset 0 0 0 1.5px var(--edge);
    cursor: pointer;
    appearance: none;
    transition:
      background-color var(--dur-quick) ease,
      box-shadow var(--dur-quick) ease;
  }
  .radio:checked {
    background: var(--on-accent);
    box-shadow: inset 0 0 0 5px var(--accent);
  }
  .radio:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }
  @media (forced-colors: active) {
    .radio {
      forced-color-adjust: none;
      background: Canvas;
      box-shadow: inset 0 0 0 1px CanvasText;
    }
    .radio:checked {
      background: HighlightText;
      box-shadow: inset 0 0 0 5px Highlight;
    }
  }
  /* follow, on or off: a small segmented track. */
  .segments {
    display: flex;
    gap: var(--space-1);
    height: var(--h-sm);
    padding: 2px;
    background: var(--field);
    border-radius: var(--r-md);
    box-shadow: var(--sunk);
  }
  .segments button {
    padding: 0 6px;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-weight: var(--weight-medium);
    background: none;
    border: 0;
    border-radius: var(--r-xs);
    cursor: pointer;
    transition:
      color var(--dur-quick) ease,
      background-color var(--dur-quick) ease;
  }
  .segments button:hover:not(:disabled) {
    color: var(--text);
  }
  .segments button:focus-visible {
    outline-offset: 0;
  }
  .segments button:disabled {
    cursor: not-allowed;
  }
  .segments button[aria-pressed='true'] {
    color: var(--text);
    background: var(--raised);
    box-shadow: var(--rise);
  }
  .segments button[aria-pressed='true']:not(:first-child) {
    color: var(--accent);
  }
  .control :global(.phone-select) {
    display: none;
    width: auto;
  }
  .fold-summary {
    padding: var(--space-4) 12px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .fold-summary span:not(:first-child) {
    text-align: center;
  }
  .memory-follow {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-5);
    padding: var(--space-4) 12px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .warning {
    margin: 0;
    padding: var(--space-4) 12px 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  /* What an extension is, under its row: the artifact's sunk card. */
  .detail {
    display: grid;
    gap: var(--space-4);
    justify-items: start;
    margin: var(--space-4) 0 var(--space-5);
    padding: var(--space-6);
    overflow-wrap: anywhere;
    background: var(--well);
    border-radius: var(--r-lg);
    box-shadow: var(--sunk);
  }
  .detail p {
    margin: 0;
    line-height: 1.5;
  }
  dl {
    display: grid;
    grid-template-columns: 90px 1fr;
    gap: var(--space-3) var(--space-5);
    margin: 0;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  dt {
    color: var(--muted);
  }
  dd {
    margin: 0;
  }
  footer {
    flex: none;
    padding: var(--space-5) var(--space-6);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
    border-top: 1px solid var(--line);
  }
  .empty {
    padding: var(--space-6) 0;
    color: var(--muted);
  }
  .phone-label {
    display: none;
  }
  @container (max-width: 540px) {
    .toolbar {
      gap: var(--space-4);
      padding: var(--space-5);
    }
    .scroll {
      padding: 0 var(--space-5) var(--space-6);
    }
    .shelf {
      display: block;
      padding: var(--space-5) 0 var(--space-3);
    }
    .column,
    .segments {
      display: none;
    }
    .control :global(.phone-select) {
      display: flex;
    }
    /* Narrow, each extension is a card of its own. */
    .row {
      display: flex;
      flex-wrap: wrap;
      gap: var(--space-5);
      margin-top: var(--space-4);
      padding: var(--space-6);
      background: var(--raised);
      border-bottom: 0;
      border-radius: var(--r-lg);
      box-shadow: var(--rise);
    }
    .row.own {
      background: color-mix(in oklab, var(--raised), var(--accent) 8%);
    }
    .identity {
      flex-basis: 100%;
    }
    .identity span {
      white-space: normal;
      line-height: 1.4;
    }
    .control {
      flex-basis: 100%;
      justify-content: space-between;
      gap: var(--space-4);
    }
    .control .radio {
      margin-left: auto;
    }
    .phone-label {
      display: inline;
      color: var(--muted);
      font-size: calc(var(--type-sm) * var(--canvas-scale));
    }
    .fold-summary {
      display: flex;
      flex-wrap: wrap;
      padding: var(--space-4) 0;
    }
    .fold-summary span:first-child {
      flex-basis: 100%;
    }
    .memory-follow {
      padding: var(--space-4) 0 0;
    }
    .memory-follow > span {
      display: none;
    }
  }
</style>
