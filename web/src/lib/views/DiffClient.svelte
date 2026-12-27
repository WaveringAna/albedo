<script lang="ts">
  import type { SelectedLineRange } from '@pierre/diffs';
  import { untrack, type Component } from 'svelte';
  import { SvelteMap, SvelteSet } from 'svelte/reactivity';
  import {
    ApiError,
    readChanges,
    type CheckoutChanges,
    type HistoryEntry,
  } from '../api';
  import { sessionTarget } from '../api/transport';
  import { namer } from '../transcript/burst';
  import {
    FILE_CHANGE,
    fromCheckout,
    fromTurn,
    partChange,
    type ChangedFile,
    type Scope,
  } from '../transcript/changeset';
  import { busy } from '../transcript/live.svelte';
  import { prefs } from '../ui/prefs.svelte';
  import { readTurn, turnChanges } from '../transcript/review';
  import { sessions } from '../sessions/sessions.svelte';
  import FileTree from './FileTree.svelte';
  import { lazy } from '../ui/lazy';
  import Icon from '../ui/foundation/Icon.svelte';
  import Badge from '../ui/parts/Badge.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Checkbox from '../ui/parts/Checkbox.svelte';
  import Segmented from '../ui/parts/Segmented.svelte';
  import Sidebar from '../ui/parts/Sidebar.svelte';
  import SidebarToggle from '../ui/parts/SidebarToggle.svelte';
  import { sidebarShown } from '../ui/parts/sidebar-state.svelte';

  // The highlighter is large; it loads with the first diff.
  const DiffView = import('./DiffView.svelte').then((module) => module.default);
  const fileView = lazy(() => import('./FileView.svelte'));
  let View = $state.raw<
    Component<{
      key: string;
      path: string;
      change: number;
      diff: string;
      oncomment?: (range: SelectedLineRange) => void;
    }>
  >();

  // A session's diff client: one turn's changes, or the checkout's against
  // HEAD or its upstream, read top to bottom with the files beside them as
  // an index that follows the scroll; the project's tree on the other side
  // of that rail; and any file open in a tab of its own. Notes go out on the
  // canvas, as the window that holds this decides (`oncomment`).
  let {
    sessionId,
    workspace,
    turn,
    scope,
    onscope,
    jump,
    keyOf,
    oncomment,
    count = () => 0,
    onfiles,
  }: {
    sessionId: string;
    workspace: string;
    turn: { turnId: string; from: number } | null;
    scope: Scope;
    onscope: (scope: Scope) => void;
    jump?: { path: string; at: number };
    keyOf: (path: string, change: number) => string;
    oncomment?: (
      path: string,
      change: number,
      range: SelectedLineRange,
    ) => void;
    count?: (path: string) => number;
    onfiles?: (files: ChangedFile[]) => void;
  } = $props();

  const SCOPES: { scope: Scope; label: string }[] = [
    { scope: 'turn', label: 'this turn' },
    { scope: 'uncommitted', label: 'uncommitted' },
    { scope: 'upstream', label: 'vs upstream' },
  ];
  const LETTER: Record<ChangedFile['status'], string> = {
    modified: 'M',
    added: 'A',
    deleted: 'D',
    renamed: 'R',
    untracked: 'U',
  };
  const TONE: Record<ChangedFile['status'], 'accent' | 'success' | 'danger'> = {
    modified: 'accent',
    added: 'success',
    deleted: 'danger',
    renamed: 'accent',
    untracked: 'success',
  };
  const POLL_MS = 2500;

  let files = $state.raw<ChangedFile[] | null>(null);
  let checkout = $state.raw<CheckoutChanges | null>(null);
  let problem = $state('');
  let side = $state<'changes' | 'files'>('changes');
  let rail = $state(false);
  // Narrow, the list floats over the changes instead of taking their width.
  let across = $state(0);
  const narrow = $derived(across > 0 && across <= 720);
  const uid = $props.id();
  const sideId = `${uid}-files`;
  const listShown = $derived(sidebarShown('review', sideId));
  let tabs = $state<string[]>([]);
  let active = $state<string | null>(null);
  let inView = $state<string | null>(null);
  const read = new SvelteSet<string>();
  const rendered = new SvelteMap<string, boolean>();
  let stream = $state<HTMLElement>();

  const machine = $derived(sessionTarget(sessionId).machine);
  const root = $derived(checkout?.checkout.root ?? workspace);
  const name = $derived(namer(root));
  const working = $derived(busy(sessions.byId.get(sessionId)));
  const shown = $derived(files ?? []);
  const unread = $derived(shown.filter((file) => !read.has(file.path)).length);
  const totals = $derived(
    shown.reduce(
      (sum, file) => [sum[0] + file.added, sum[1] + file.removed],
      [0, 0],
    ),
  );
  const scopes = $derived(
    SCOPES.filter((item) => item.scope !== 'turn' || turn),
  );

  /** A path as the daemon's file routes take it: absolute, or under the checkout's root. */
  function absolute(path: string) {
    return path.startsWith('/') || /^[^/]+:/.test(path)
      ? path
      : `${root}/${path}`;
  }
  const marks = $derived(
    new Map(shown.map((file) => [absolute(file.path), LETTER[file.status]])),
  );
  const changedFile = $derived(
    new Map(shown.map((file) => [absolute(file.path), file])),
  );

  // What came after the entries already read, for a turn followed while it runs.
  let entries: HistoryEntry[] = [];
  const hydrated = new Map<string, HistoryEntry>();
  let etag = '';
  let reading: Promise<void> | null = null;
  // Which scope, turn and session a read is for: one that started before a
  // change of them must not land its results in the new one.
  let generation = 0;

  function refresh() {
    reading ??= (async () => {
      const asked = generation;
      try {
        if (scope === 'turn' && turn) {
          const after = entries.at(-1)?.position;
          const arrived = await (after === undefined
            ? readTurn(sessionId, turn.turnId, turn.from)
            : readTurn(sessionId, turn.turnId, after + 1, false));
          if (asked !== generation || (entries.length && !arrived.length))
            return;
          entries = [...entries, ...arrived];
          const [found, loaded] = await Promise.all([
            turnChanges(entries, hydrated),
            DiffView,
          ]);
          if (asked !== generation) return;
          View = loaded;
          checkout = null;
          files = fromTurn(found);
        } else if (scope !== 'turn') {
          const [got, loaded] = await Promise.all([
            readChanges(sessionId, scope, etag),
            DiffView,
          ]);
          if (asked !== generation) return;
          View = loaded;
          if (got) {
            etag = got.etag;
            checkout = got.changes;
            files = fromCheckout(got.changes);
          }
        }
        problem = '';
        onfiles?.(files ?? []);
      } catch (failure) {
        if (asked !== generation) return;
        problem =
          failure instanceof ApiError && failure.code === 'not_a_repository'
            ? "this folder isn't in a git or jj checkout"
            : failure instanceof ApiError && failure.code === 'no_upstream'
              ? `nothing to compare with: ${failure.message}`
              : String((failure as Error)?.message ?? failure);
      } finally {
        reading = null;
        if (asked !== generation) refresh();
      }
    })();
    return reading;
  }

  // A new scope, turn or session starts over. The window hands over a new
  // `turn` object whenever its data changes (a jump to another file), so
  // this follows the id, which only changes for another turn.
  const turnId = $derived(turn?.turnId);
  $effect(() => {
    sessionId;
    scope;
    turnId;
    untrack(() => {
      generation++;
      entries = [];
      hydrated.clear();
      etag = '';
      files = null;
      read.clear();
      refresh();
    });
  });

  // While the session works its changes may grow: read again every few
  // seconds, and once more when it stops.
  $effect(() => {
    if (!working) {
      untrack(refresh);
      return;
    }
    const timer = setInterval(refresh, POLL_MS);
    return () => clearInterval(timer);
  });

  /** Lands on a file in the stream, without drawing anything again. */
  function goto(path: string) {
    active = null;
    rail = false;
    inView = path;
    requestAnimationFrame(() => {
      const card = stream?.querySelector<HTMLElement>(
        `[data-file="${CSS.escape(path)}"]`,
      );
      if (card && stream)
        stream.scrollTo({ top: card.offsetTop, behavior: 'instant' });
    });
  }

  /** The file the top of the stream is in, for the index to light: read once a frame, not on every scroll event. */
  let following = 0;
  function follow() {
    if (following) return;
    following = requestAnimationFrame(() => {
      following = 0;
      if (!stream) return;
      const top = stream.scrollTop + 40;
      const card = [
        ...stream.querySelectorAll<HTMLElement>('[data-file]'),
      ].find((element) => element.offsetTop + element.offsetHeight > top);
      inView = card?.dataset.file ?? null;
    });
  }

  function open(path: string) {
    if (!tabs.includes(path)) tabs = [...tabs, path];
    active = path;
    rail = false;
    if (!rendered.has(path) && path.endsWith('.md')) rendered.set(path, true);
  }

  function close(path: string) {
    const at = tabs.indexOf(path);
    tabs = tabs.filter((tab) => tab !== path);
    if (active === path) active = tabs[Math.max(0, at - 1)] ?? null;
  }

  // Asked from a chat: bring that file into view once, in whatever scope holds it.
  let jumped: number | undefined;
  $effect(() => {
    const at = jump?.at;
    if (!jump || at === undefined || at === jumped || !files) return;
    // A chat names files as the session saw them, which may spell the
    // checkout's folder differently (/tmp against /private/tmp on a Mac).
    const wanted = absolute(jump.path);
    const file =
      files.find((item) => absolute(item.path) === wanted) ??
      files.find((item) => wanted.endsWith(`/${item.path}`));
    if (!file) return;
    jumped = at;
    untrack(() => goto(file.path));
  });

  function setScope(next: Scope) {
    if (next !== scope) onscope(next);
    active = null;
  }

  // Keys work while the client has focus (a press anywhere in it gives it focus),
  // and stop there, so the board's own shortcuts (n for a note) don't also fire.
  function keydown(event: KeyboardEvent) {
    if (
      event.metaKey ||
      event.ctrlKey ||
      event.altKey ||
      (event.target as HTMLElement).closest(
        'input, textarea, [contenteditable]',
      )
    )
      return;
    if (!act(event.key)) return;
    event.preventDefault();
    event.stopPropagation();
  }

  /** Does what `key` asks, and says whether the key is the client's. */
  function act(key: string): boolean {
    if (key === 'w') {
      prefs.wrapCode = !prefs.wrapCode;
      return true;
    }
    if (key === '[' || key === ']') {
      const order = [null, ...tabs];
      const at = order.indexOf(active);
      active =
        order[(at + (key === ']' ? 1 : order.length - 1)) % order.length];
      return true;
    }
    if (active !== null) {
      if (key !== 'Escape') return false;
      active = null;
      return true;
    }
    const at = shown.findIndex((file) => file.path === inView);
    const here = shown[Math.max(0, at)];
    if (key === 'j' || key === 'k') {
      const next =
        shown[
          Math.min(shown.length - 1, Math.max(0, at + (key === 'j' ? 1 : -1)))
        ];
      if (next) goto(next.path);
    } else if (key === 'n' || key === 'p') hunk(key === 'n' ? 1 : -1);
    else if (key === 'v' && here) {
      if (read.has(here.path)) read.delete(here.path);
      else read.add(here.path);
    } else if (key === 'o' && here && here.status !== 'deleted')
      open(absolute(here.path));
    else return 'jknpvo'.includes(key);
    return true;
  }

  /** Scrolls to the next or previous run of changed lines, across files. */
  function hunk(direction: 1 | -1) {
    if (!stream) return;
    // On a zoomed canvas the window is scaled: measure in its own pixels.
    const scale = stream.clientHeight
      ? stream.getBoundingClientRect().height / stream.clientHeight
      : 1;
    const origin = stream.getBoundingClientRect().top;
    const tops: number[] = [];
    for (const host of stream.querySelectorAll('diffs-container')) {
      let before = false;
      for (const row of host.shadowRoot?.querySelectorAll<HTMLElement>(
        '[data-line]',
      ) ?? []) {
        const changed = /addition|deletion/.test(row.dataset.lineType ?? '');
        if (changed && !before)
          tops.push(
            stream.scrollTop +
              (row.getBoundingClientRect().top - origin) / scale,
          );
        before = changed;
      }
    }
    // A diff far from the view has not mounted, so its changes are not rows
    // yet: its top stands in for them, and landing there mounts it.
    for (const waiting of stream.querySelectorAll<HTMLElement>(
      '.diff[data-waiting]',
    ))
      tops.push(
        stream.scrollTop +
          (waiting.getBoundingClientRect().top - origin) / scale,
      );
    tops.sort((a, b) => a - b);
    const from = stream.scrollTop + 60;
    const target =
      direction > 0
        ? tops.find((top) => top > from + 1)
        : tops.findLast((top) => top < from - 1);
    if (target !== undefined)
      stream.scrollTo({ top: target - 60, behavior: 'instant' });
  }

  /** The lines of a file this checkout changed, for marking a Markdown document's blocks. */
  function addedLines(path: string): Set<number> {
    const file = changedFile.get(path);
    const lines = new Set<number>();
    for (const part of file?.parts ?? []) {
      let next = 0;
      for (const line of part.diff.split('\n')) {
        const hunk = /^@@ -\d+(?:,\d+)? \+(\d+)/.exec(line);
        if (hunk) next = Number(hunk[1]);
        else if (line.startsWith('+') && !line.startsWith('+++'))
          lines.add(next++);
        else if (line.startsWith(' ')) next++;
      }
    }
    return lines;
  }
</script>

<!-- svelte-ignore a11y_no_noninteractive_element_interactions (the client takes keys while focused) -->
<div
  class="client"
  bind:clientWidth={across}
  tabindex="-1"
  role="region"
  aria-label="changes"
  onkeydown={keydown}
>
  <Sidebar
    name="review"
    id={sideId}
    label="files"
    noun="files"
    fold="away"
    overlay={narrow}
    bind:open={rail}
  >
    {#snippet header()}
      <Segmented
        label="list"
        size="sm"
        options={[
          {
            value: 'changes',
            label: files ? `changes ${shown.length}` : 'changes',
          },
          { value: 'files', label: 'files' },
        ]}
        bind:value={side}
      />
    {/snippet}
    {#snippet children()}
      {#if side === 'files'}
        {#key `${machine}:${root}`}
          <FileTree {machine} {root} {marks} {active} onopen={open} />
        {/key}
      {:else}
        <div class="list">
          {#each shown as file (file.path)}
            <button
              class="row"
              class:read={read.has(file.path)}
              aria-current={active === null && inView === file.path
                ? 'true'
                : undefined}
              title={file.path}
              onclick={() => goto(file.path)}
            >
              <Badge tone={read.has(file.path) ? 'success' : TONE[file.status]}>
                {#if read.has(file.path)}<Icon name="check" />{:else}{LETTER[
                    file.status
                  ]}{/if}
              </Badge>
              <span class="fname">{file.path.split('/').pop()}</span>
              <span class="fdir">
                {name(absolute(file.path)).split('/').slice(0, -1).join('/')}
              </span>
              {#if count(file.path)}<span class="said">
                  {count(file.path)}<Icon name="pencil" />
                </span>{/if}
              <span class="counts">
                <span class="added">+{file.added}</span>
                <span class="removed">−{file.removed}</span>
              </span>
            </button>
          {/each}
        </div>
      {/if}
    {/snippet}
  </Sidebar>

  <section class="main">
    <nav class="tabs" aria-label="open files">
      {#if !listShown}
        <SidebarToggle name="review" controls={sideId} noun="files" />
      {/if}
      <div class="track" role="tablist" aria-label="open files">
        <button
          class="tab"
          role="tab"
          aria-selected={active === null}
          onclick={() => (active = null)}
        >
          changes {#if files}<span class="num">{shown.length}</span>{/if}
        </button>
        {#each tabs as tab (tab)}
          <div class="tab" class:on={active === tab}>
            <button
              class="tab-name"
              role="tab"
              aria-selected={active === tab}
              title={tab}
              onclick={() => (active = tab)}
            >
              {tab.split('/').pop()}
            </button>
            <button
              class="tab-close"
              aria-label="close {tab.split('/').pop()}"
              onclick={() => close(tab)}
            >
              <Icon name="x" />
            </button>
          </div>
        {/each}
      </div>
      <span class="grow"></span>
      <Button
        variant="ghost"
        size="sm"
        icon="wrap-text"
        pressed={prefs.wrapCode}
        title="wrap long lines (w)"
        onclick={() => (prefs.wrapCode = !prefs.wrapCode)}
      >
        wrap
      </Button>
    </nav>

    {#if active === null}
      <div class="toolbar">
        <Segmented
          label="which changes"
          size="sm"
          options={scopes.map((item) => ({
            value: item.scope,
            label: item.label,
          }))}
          bind:value={() => scope, setScope}
        />
        <span class="grow"></span>
        {#if checkout}<span class="quiet-label" title={checkout.checkout.root}>
            {checkout.checkout.branch ?? checkout.checkout.head ?? ''} · against
            {checkout.base.label}
          </span>{/if}
        {#if files?.length}<span class="quiet-label num">
            {shown.length - unread} of {shown.length} read
          </span>{/if}
      </div>
      <div class="stream nowheel" bind:this={stream} onscroll={follow}>
        {#if problem}
          <p class="quiet error">
            <span aria-hidden="true">(｡•︿•｡)</span> couldn't read the changes: {problem}
          </p>
        {:else if !files}
          <p class="quiet">
            <span aria-hidden="true">(・ω・)ﾉ</span> gathering the changes…
          </p>
        {:else if !files.length}
          <p class="quiet">
            (￣ω￣) nothing changed {scope === 'turn'
              ? 'in this turn'
              : `against ${checkout?.base.label ?? 'HEAD'}`}
          </p>
        {:else}
          {#each shown as file (file.path)}
            <section
              class="card"
              class:read={read.has(file.path)}
              data-file={file.path}
            >
              <header>
                <Badge tone={TONE[file.status]}>{LETTER[file.status]}</Badge>
                <span class="fname" title={file.path}>
                  {file.path.split('/').pop()}
                </span>
                <span class="fdir">
                  {file.oldPath
                    ? `from ${name(absolute(file.oldPath))}`
                    : name(absolute(file.path))
                        .split('/')
                        .slice(0, -1)
                        .join('/')}
                </span>
                <span class="grow"></span>
                {#if count(file.path)}<span class="said">
                    {count(file.path)}<Icon name="pencil" />
                  </span>{/if}
                <span class="counts">
                  <span class="added">+{file.added}</span>
                  <span class="removed">−{file.removed}</span>
                </span>
                {#if file.status !== 'deleted'}<Button
                    variant="ghost"
                    size="sm"
                    icon="external-link"
                    onclick={() => open(absolute(file.path))}
                  >
                    open
                  </Button>{/if}
                <span class="read-box">
                  <Checkbox
                    checked={read.has(file.path)}
                    onchange={(event) =>
                      event.currentTarget.checked
                        ? read.add(file.path)
                        : read.delete(file.path)}
                  >
                    read
                  </Checkbox>
                </span>
              </header>
              {#if !read.has(file.path)}
                {#each file.parts as part, index (index)}
                  {#if part.reason}
                    <p class="quiet">no diff to show: {part.reason}</p>
                  {:else if View}
                    <View
                      key={keyOf(file.path, partChange(scope, index))}
                      path={file.path}
                      change={partChange(scope, index)}
                      diff={part.diff}
                      oncomment={oncomment &&
                        ((range) =>
                          oncomment(
                            file.path,
                            partChange(scope, index),
                            range,
                          ))}
                    />
                  {/if}
                {/each}
              {/if}
            </section>
          {/each}
          {#if checkout?.truncated}<p class="quiet">
              more files changed than one read lists
            </p>{/if}
          {#if !unread}<p class="quiet">٩(ˊᗜˋ*)و every file read</p>{/if}
          <p class="keys">
            j k files · n p changes · v read · o open · [ ] tabs · w wrap
          </p>
        {/if}
      </div>
    {:else}
      {@const file = changedFile.get(active)}
      <div class="toolbar">
        <span class="path" title={active}>{name(active)}</span>
        <span class="grow"></span>
        {#if active.endsWith('.md')}
          <Segmented
            label="markdown view"
            size="sm"
            options={[
              { value: 'rendered', label: 'rendered' },
              { value: 'source', label: 'source' },
            ]}
            bind:value={
              () => (rendered.get(active!) ? 'rendered' : 'source'),
              (next) => rendered.set(active!, next === 'rendered')
            }
          />
        {/if}
        {#if file}<Button
            variant="ghost"
            size="sm"
            icon="git-compare"
            onclick={() => goto(file.path)}
          >
            its diff
          </Button>{/if}
      </div>
      <div class="stream nowheel">
        {#key `${sessionId}:${active}`}
          {#await fileView() then FileView}<FileView
              {sessionId}
              path={active}
              key={keyOf(active, FILE_CHANGE)}
              rendered={!!rendered.get(active)}
              changed={addedLines(active)}
              oncomment={oncomment &&
                ((range) => oncomment(active!, FILE_CHANGE, range))}
            />{/await}
        {/key}
      </div>
    {/if}
  </section>
</div>

<style>
  .client {
    container-type: inline-size;
    position: relative;
    display: flex;
    height: 100%;
    min-height: 0;
    font-size: calc(var(--type-md) * var(--canvas-scale));
  }
  .list {
    display: grid;
    gap: 1px;
  }
  .main {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-width: 0;
    min-height: 0;
  }
  /* A file: the rail's row, as the artifact's item. */
  .row {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    width: 100%;
    min-width: 0;
    min-height: 30px;
    /* A 20px badge centres where the part's 16px icons do, under the toggle. */
    padding: var(--space-2) var(--sidebar-row-px);
    padding-inline-start: calc(var(--sidebar-row-px) - 2px);
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  .row > :global(.badge) {
    justify-content: center;
    width: 20px;
    padding: 0;
  }
  .row:hover {
    background: var(--hover);
  }
  .row:focus-visible {
    outline-offset: -2px;
  }
  .row[aria-current='true'] {
    color: var(--accent);
    background: var(--accent-soft);
  }
  .row.read .fname {
    color: var(--muted);
  }
  .fname {
    flex: 0 1 auto;
    min-width: 4ch;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .fdir {
    flex: 1 1 0;
    min-width: 0;
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .counts,
  .num {
    font-variant-numeric: tabular-nums;
  }
  .counts {
    flex: none;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    white-space: nowrap;
  }
  .added {
    color: var(--success);
  }
  .removed {
    color: var(--danger);
  }
  .said {
    display: inline-flex;
    flex: none;
    align-items: center;
    gap: var(--space-1);
    color: var(--accent);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .said :global(.icon) {
    --icon: 12px;
  }
  /* The open files: a toolbar whose tabs share the segmented track. */
  /* The tabs row's middle is the list header's (8 down, 36 high), so the
     list's toggle sits at the same point whether the list is shown or not. */
  .tabs {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-3);
    height: calc(var(--space-4) + 36px + 1px);
    padding: var(--space-4) var(--space-6) 0;
    border-bottom: 1px solid var(--line);
  }
  .tabs > :global(.btn:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  .track {
    display: flex;
    flex: 0 1 auto;
    gap: var(--space-1);
    min-width: 0;
    height: var(--h-sm);
    padding: 2px;
    overflow-x: auto;
    background: var(--field);
    border-radius: var(--r-md);
    box-shadow: var(--sunk);
    scrollbar-width: none;
  }
  .tab {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-2);
    height: 100%;
    padding: 0 8px;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-weight: var(--weight-medium);
    white-space: nowrap;
    background: none;
    border: 0;
    border-radius: var(--r-xs);
    cursor: pointer;
    transition:
      color var(--dur-quick) ease,
      background-color var(--dur-quick) ease;
  }
  .tab:hover {
    color: var(--text);
  }
  .tab:is([aria-selected='true'], .on) {
    color: var(--text);
    background: var(--raised);
    box-shadow: var(--rise);
  }
  .tab:focus-visible,
  .tab-name:focus-visible,
  .tab-close:focus-visible {
    outline-offset: 0;
  }
  .tab-name {
    padding: 0;
    color: inherit;
    font: inherit;
    background: none;
    border: 0;
    cursor: pointer;
  }
  .tab-close {
    display: grid;
    place-items: center;
    width: 16px;
    height: 16px;
    margin-inline-end: -4px;
    padding: 0;
    color: var(--muted);
    background: none;
    border: 0;
    border-radius: var(--r-xs);
    cursor: pointer;
    opacity: 0;
  }
  .tab-close:hover {
    color: var(--text);
    background: var(--hover);
  }
  .tab-close :global(.icon) {
    --icon: 12px;
  }
  .tab:hover .tab-close,
  .tab.on .tab-close,
  .tab-close:focus-visible {
    opacity: 1;
  }
  /* At the list header's toggle: its 8px rail padding plus 6px header inset. */
  .tabs > :global(.toggle:first-child > .btn) {
    margin-inline-start: calc(var(--space-4) + var(--space-3) - var(--space-6));
  }
  .toolbar {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
    padding: var(--space-4) var(--space-6);
  }
  .grow {
    flex: 1;
  }
  .quiet-label {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    white-space: nowrap;
  }
  .path {
    min-width: 0;
    overflow: hidden;
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-weight: var(--weight-medium);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .stream {
    position: relative;
    flex: 1;
    min-height: 0;
    padding: 0 var(--space-6) var(--space-7);
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  .card + .card {
    margin-top: var(--space-5);
  }
  /* A changed file is a code block: its name in a header over the diff, in
     one sunk well. A card off screen skips layout and paint, so a diff
     mounting as it comes near lays out its own card rather than the whole
     stream again. */
  .card {
    overflow: clip;
    background: var(--well);
    border-radius: var(--r-lg);
    box-shadow: var(--sunk);
    content-visibility: auto;
    contain-intrinsic-size: auto 400px;
  }
  .card header {
    position: sticky;
    top: 0;
    z-index: 1;
    display: flex;
    align-items: center;
    gap: var(--space-4);
    height: 34px;
    padding: 0 12px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: var(--well);
  }
  .card header .fname {
    color: var(--text);
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-weight: var(--weight-medium);
  }
  .card.read header .fname {
    color: var(--muted);
  }
  .card :global(.diff + .diff) {
    border-top: 1px solid var(--line);
  }
  .read-box {
    display: inline-flex;
    flex: none;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .client:focus {
    outline: none;
  }
  .keys {
    margin: var(--space-7) 0 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    text-align: center;
  }
  @media (pointer: coarse) {
    .keys {
      display: none;
    }
  }
  .quiet {
    margin: var(--space-6) 0;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    text-align: center;
  }
  .card .quiet {
    margin: 0;
    padding: var(--space-5) 12px;
    text-align: start;
  }
  .error {
    color: var(--danger);
  }
  @container (max-width: 720px) {
    .card header .fdir {
      display: none;
    }
  }
</style>
