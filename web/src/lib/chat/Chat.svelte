<script lang="ts" module>
  import type { Virtualizer } from '@tanstack/virtual-core';

  /**
   * Where each window's chat was read when it unmounted (a board switch
   * remounts the whole board): the key of the row at the top of the thread
   * and how far through it the reader was, as `reading` holds it. A chat
   * left at its end keeps no place.
   */
  const places = new Map<string, { block: string; share: number }>();

  /**
   * Each window's measured row heights by row key, so a chat that remounts
   * (a board switch) lays its rows out at their size instead of measuring
   * every one again. Rows that resize since are measured as they draw.
   */
  const heights = new Map<
    string,
    Virtualizer<HTMLElement, HTMLElement>['itemSizeCache']
  >();

  type Piece = { kind: 'text' | 'quote' | 'code'; text: string };
  /** Messages split by their text: the chat draws every bubble again for each token of a reply. */
  const pieced = new Map<string, Piece[]>();

  /**
   * A message as you wrote it, with the quotes and fenced code a sent note
   * carries (notes.ts `compose`) set apart from the words around them.
   */
  function pieces(text: string): Piece[] {
    const known = pieced.get(text);
    if (known) return known;
    const found: { kind: 'text' | 'quote' | 'code'; lines: string[] }[] = [];
    let fenced = false;
    for (const line of text.split('\n')) {
      if (line.startsWith('```')) {
        fenced = !fenced;
        if (fenced) found.push({ kind: 'code', lines: [] });
        continue;
      }
      const kind = fenced ? 'code' : /^> ?/.test(line) ? 'quote' : 'text';
      const body = kind === 'quote' ? line.replace(/^> ?/, '') : line;
      const last = found.at(-1);
      if (last?.kind === kind) last.lines.push(body);
      else found.push({ kind, lines: [body] });
    }
    const split = found
      .map(({ kind, lines }) => ({
        kind,
        text:
          kind === 'code'
            ? lines.join('\n')
            : lines.join('\n').replace(/^\n+|\s+$/g, ''),
      }))
      .filter((piece) => piece.text);
    if (pieced.size >= 1000) pieced.clear();
    pieced.set(text, split);
    return split;
  }

  /** A system note longer than a line folds behind its first sentence. */
  const folds = (text: string) => text.length > 160 || text.includes('\n');

  function firstSentence(text: string): string {
    const line = text.split('\n', 1)[0];
    return line.match(/^.*?[.!?](?=\s|$)/)?.[0] ?? line;
  }
</script>

<script lang="ts">
  import { daemonMedia, mediaUrl } from './media';
  import { onMount, setContext, tick, untrack, type Snippet } from 'svelte';
  import { busy, clock } from '../transcript/live.svelte';
  import { boards } from '../board/boards.svelte';
  import { popped } from '../board/board.svelte';
  import {
    ApiError,
    browse,
    copyText,
    getSession,
    getShellCommand,
    interruptSession,
    moveWorkspace,
    readMove,
    sideQuestionsSupported,
    statsSupported,
    submitShellCommand,
    uuidv7,
    type HistoryEntry,
    type LoginTerms,
    type Session,
    type GitCopies,
  } from '../api';
  import { termsFor } from '../runtime/terms.svelte';
  import {
    pairedTransport,
    prioritizeHistory,
    sessionKey,
    sessionTarget,
  } from '../api/transport';
  import type { Usage } from '../transcript/context';
  import { watchFamily } from '../sessions/agents';
  import { workingBelow } from '../transcript/agentTree';
  import { notifications } from '../sessions/notifications.svelte';
  import SessionMarks from '../sessions/SessionMarks.svelte';
  import { sessions } from '../sessions/sessions.svelte';
  import { agentBubbleRole } from './mailRole';
  import { compose, drafts, finishNotes } from '../sessions/notes';
  import { draftOf } from './drafts';
  import {
    clipKind,
    filenameParts,
    formatSize,
    type Attached,
    type AttachedFile,
  } from './attachments';
  import { fullStamp, homePath, movedPath, stamp } from '../ui/format';
  import LiveFace from '../LiveFace.svelte';
  import {
    liveOutputAnswer,
    uiSettingsFor,
  } from '../settings/ui-settings.svelte';
  import { prefs } from '../ui/prefs.svelte';
  import { overlayScrollbars } from '../ui/scrollbars';
  import { face, formatElapsed } from '../transcript/moods';
  import {
    thumbnailSource,
    Transcript,
    type Displayed,
    type Group,
    type Made,
    type Picture,
  } from '../transcript/transcript.svelte';
  import { traceLink } from '../transcript/tracelink.svelte';
  import { defaultRangeExtractor } from '@tanstack/virtual-core';
  import { VirtualList } from './virtual.svelte';
  import { holdBy, placeOf, type Place } from './place';
  import { ScrollPin, type ScrollSample } from './scroll-pin';
  import {
    firstUnseen,
    landings,
    lastSeen,
    recordSeen,
    saveSeen,
    seenIn,
    type Seen,
  } from '../sessions/seen';
  import Composer from './Composer.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Separator from '../ui/parts/Separator.svelte';
  import QueuePanel from './QueuePanel.svelte';
  import Clips from './Clips.svelte';
  import ImageGallery from './ImageGallery.svelte';
  import Markdown from './Markdown.svelte';
  import Receipt from './Receipt.svelte';
  import WorkSteps from './WorkSteps.svelte';
  import StartedSessions from './StartedSessions.svelte';
  import { pokeStarted, watchStarted } from '../sessions/agents';
  import ShellCommand from './ShellCommand.svelte';
  import { pendingShell, resolveShell } from './shellAttempts';
  import type { Scope } from '../transcript/changeset';
  import AgentsButton from '../AgentsButton.svelte';
  import ArtifactsButton from '../ArtifactsButton.svelte';
  import SkillsButton from '../SkillsButton.svelte';
  import JobsButton from '../JobsButton.svelte';
  import ExportButton from '../sessions/export/ExportButton.svelte';
  import EditorServersButton from '../EditorServersButton.svelte';
  import { headline } from '../runtime/jobs.svelte';
  import BrowsersButton from '../BrowsersButton.svelte';
  import MenuButton from '../MenuButton.svelte';
  import ContextChip from './ContextChip.svelte';
  import ModelPicker from './ModelPicker.svelte';
  import {
    btwCommand,
    cdCommand,
    commandLoader,
    invoke,
    statsCommand,
    wrappedCommand,
    type Command,
  } from '../runtime/commands';
  import { openWrapped, recap } from '../usage/wrapped.svelte';
  import { SideQuestions } from '../runtime/side-questions.svelte';
  import { sessionExports } from '../sessions/export/exports.svelte';
  import { serviceEnabled } from '../runtime/services.svelte';
  import { SessionQuestions } from '../runtime/questions.svelte';
  import { layout } from '../ui/layout.svelte';
  import { asks } from '../sessions/triage';
  import SideQuestion from './SideQuestion.svelte';
  import QuestionDock from './QuestionDock.svelte';
  import { cdTarget, splitHost } from './folderQuery';
  import { CdQuestion } from './move/cd.svelte';
  import ArtifactTab from '../ArtifactTab.svelte';
  import { SessionMove, type Destination } from './move/move.svelte';
  import PlaceLine from './PlaceLine.svelte';
  import { lazy } from '../ui/lazy';
  // Panels a chat opens on request, loaded the first time.
  const artifactView = lazy(() => import('../views/ArtifactView.svelte'));
  const displayView = lazy(() => import('../views/DisplayView.svelte'));
  const diffClient = lazy(() => import('../views/DiffClient.svelte'));
  const terminalView = lazy(() => import('../views/TerminalView.svelte'));
  const shellCommandView = lazy(
    () => import('../views/ShellCommandView.svelte'),
  );
  const agentsView = lazy(() => import('../views/AgentsView.svelte'));
  const extensionsView = lazy(() => import('../views/ExtensionsView.svelte'));
  const cdDialog = lazy(() => import('./CdDialog.svelte'));
  const moveDialog = lazy(() => import('./move/MoveDialog.svelte'));
  const termsDialog = lazy(() => import('../TermsDialog.svelte'));
  import type { Panel } from './panel';

  // On the canvas a chat is a window, whose reviews, artifacts and notes open
  // beside it. `inline` is the phone's single chat: a review opens inside the
  // chat, under the line that asked for it, an artifact above the composer,
  // and there are no notes. `full` is the full-screen chat (FocusChat), inline
  // too: the model, artifacts, jobs and a terminal sit in the composer, and
  // reviews, artifacts and terminals go to `onopen`, beside the chat.
  let {
    sessionId,
    session,
    windowId,
    inline = false,
    full = false,
    handle,
    chips,
    glance,
    rests = false,
    onusage,
    onopen,
    onback,
  }: {
    sessionId: string;
    session: Session | undefined;
    windowId: string;
    inline?: boolean;
    full?: boolean;
    handle?: Snippet;
    /** The window's chips, to sit under the composer instead of in its title bar. */
    chips?: Snippet;
    glance?: Snippet;
    rests?: boolean;
    onusage?: (usage: Usage | null, entries: HistoryEntry[]) => void;
    onopen?: (panel: Panel) => void;
    /** The phone's way back to its session list, from the chat's header. */
    onback?: () => void;
  } = $props();

  // Each page's header, whose back button takes focus when the page opens.
  let extensionsHead = $state<HTMLElement>();
  let extensionsOpen = $state(false);
  $effect(() => {
    if (extensionsOpen)
      extensionsHead?.querySelector('button')?.focus({ preventScroll: true });
  });
  let agentsHead = $state<HTMLElement>();
  let agentsOpen = $state(false);
  $effect(() => {
    if (agentsOpen)
      agentsHead?.querySelector('button')?.focus({ preventScroll: true });
  });
  let sessionMenu = $state(false);
  function openExtensions() {
    history.pushState({ ...history.state, sheet: 'extensions' }, '');
    extensionsOpen = true;
    sessionMenu = false;
  }
  function closeExtensions() {
    if (history.state?.sheet === 'extensions') history.back();
    else extensionsOpen = false;
  }
  /** The overview of what this session started: a window on a board, a page over the chat elsewhere. */
  function openAgents() {
    sessionMenu = false;
    if (!inline && !full && !layout.phone) {
      boards.board?.openAgents(sessionId, windowId);
      return;
    }
    history.pushState({ ...history.state, sheet: 'agents' }, '');
    agentsOpen = true;
  }
  function closeAgents() {
    if (history.state?.sheet === 'agents') history.back();
    else agentsOpen = false;
  }
  function openAgent(agent: Session, replaceSheet = false) {
    sessions.adopt(agent);
    agentsOpen = false;
    if (full) {
      layout.focusSession(agent.id);
      return;
    }
    if (replaceSheet) {
      history.replaceState({ session: agent.id }, '');
      layout.session = agent.id;
    } else {
      layout.open(agent.id);
    }
  }

  /** The phone's diff client, open as a sheet over the chat. */
  let shown = $state<{
    at: string;
    turnId: string;
    from: number;
    scope: Scope;
    jump?: { path: string; at: number };
  } | null>(null);
  /** A job's output opened inside the phone's chat, where there is no canvas to put a window on. */
  let terminal = $state<{
    job: string;
    command: string;
    kind?: 'command' | 'cell';
  } | null>(null);
  /** Human command output opened in the phone's dock; its process outlives the view. */
  let commandPanel = $state<string | null>(null);
  function openShellCommand(commandId: string) {
    if (!inline) boards.board?.openShellCommand(sessionId, commandId, windowId);
    else if (onopen) onopen({ kind: 'command', commandId });
    else {
      terminal = null;
      artifact = null;
      displayed = null;
      commandPanel = commandId;
    }
  }
  /** An artifact opened inside the phone's chat. */
  let artifact = $state<Made | null>(null);
  /** A `display()` block opened inside the phone's chat. */
  let displayed = $state<Displayed | null>(null);

  function openArtifact(made: Made) {
    if (onopen) onopen({ kind: 'artifact', ...made });
    else if (inline) {
      commandPanel = null;
      displayed = null;
      artifact = made;
    } else
      boards.board?.openArtifact(made.id, sessionId, made.version, windowId);
  }

  function openDisplay(item: Displayed) {
    if (onopen) onopen({ kind: 'display', ...item });
    else if (inline) {
      commandPanel = null;
      terminal = null;
      artifact = null;
      displayed = item;
    } else
      boards.board?.openDisplay(
        sessionId,
        item.entryId,
        item.index,
        item.title,
        item.detail,
        windowId,
      );
  }

  /**
   * Opens the diff client on the turn's changes: beside the window, or over the
   * phone's chat, with `path` in view when a line of work asked about one file.
   */
  function review(at: string, turnId: string, from: number, path?: string) {
    if (!inline)
      return boards.board?.openReview(sessionId, turnId, from, windowId, path);
    const jump = path ? { path, at: Date.now() } : undefined;
    if (onopen)
      return onopen({ kind: 'review', turnId, from, scope: 'turn', jump });
    if (!shown) history.pushState({ ...history.state, sheet: 'changes' }, '');
    shown = { at, turnId, from, scope: 'turn', jump };
  }

  // The sheet is a page of its own to the browser: its back closes it, and
  // so does the close button, by going back.
  function closeSheet() {
    if (history.state?.sheet === 'changes') history.back();
    else shown = null;
  }
  $effect(() => {
    if (!inline) return;
    const back = () => {
      if (history.state?.sheet !== 'changes') shown = null;
      if (history.state?.sheet !== 'extensions') extensionsOpen = false;
      if (history.state?.sheet !== 'agents') agentsOpen = false;
    };
    addEventListener('popstate', back);
    return () => removeEventListener('popstate', back);
  });

  const initialSession = untrack(() => sessionId);
  const { machine } = sessionTarget(initialSession);
  setContext('chat-machine', machine);
  const terms = termsFor(machine);
  const uiSettings = uiSettingsFor(machine);
  const available = $derived(!sessions.mesh.blocked(initialSession));
  const sideQuestions = new SideQuestions(initialSession);
  const userQuestions = new SessionQuestions(initialSession);
  $effect(() => () => userQuestions.destroy());
  const transcript = new Transcript(
    initialSession,
    () => prefs.collapseTraces,
    sideQuestions,
    userQuestions,
  );
  $effect(() => {
    transcript.showHonchoRecall = prefs.showHonchoRecall;
  });
  // A reset can arrive before the daemon's inventory, or while a service
  // is disabled. Read the queue and question sets when either becomes available.
  const enabled = (service: string) => !!serviceEnabled(service, sessionId);
  const mailEnabled = $derived(enabled('mail'));
  const questionsEnabled = $derived(enabled('questions'));
  $effect(() => transcript.enableQueue(mailEnabled));
  $effect(() => userQuestions.setEnabled(questionsEnabled));

  // The stream's phase is fresher than the session list's; the list answers until the stream does.
  const view = $derived(
    session && transcript.phase
      ? { ...session, status: { ...session.status!, phase: transcript.phase } }
      : session,
  );
  const composerDraft = $derived(
    transcript.editing?.draft ?? draftOf(sessionId),
  );
  const running = $derived(busy(view));
  // Between the session going idle and its last text committing, the footer
  // keeps its place so the sign-off can take it without the thread jumping.
  const answering = $derived(transcript.live.some((item) => item.text.trim()));
  $effect(() => {
    transcript.running = running;
  });

  const rootId = $derived(session?.root_id ?? sessionId);
  const needsFamily = $derived(
    !!session &&
      transcript.blocks.some(
        (block) =>
          block.kind === 'user' &&
          block.mail?.senderId &&
          !block.mail.answer &&
          block.mail.senderId !== session.parent_id,
      ),
  );
  let family = $state.raw<Session[]>([]);
  $effect(() => {
    family = [];
    if (!available || !needsFamily) return;
    return watchFamily(rootId, (found) => {
      if (found) family = found;
    });
  });
  // The agents below this session with a turn in hand, from the family read
  // the title bar's agents button already shares, so this adds no request.
  let working = $state.raw<Session[]>([]);
  $effect(() => {
    const own = sessionId;
    working = [];
    if (!available) return;
    return watchFamily(rootId, (found) => {
      if (found) working = workingBelow(found, own, busy);
    });
  });
  const knownSessions = $derived.by(() => {
    if (!family.length) return sessions.byId;
    const merged = new Map(sessions.byId);
    for (const member of family) merged.set(member.id, member);
    return merged;
  });
  /** What the sender of a message is to this session; null for a person or an outside trigger. */
  const roleOf = (group: Extract<Group, { kind: 'user' }>) =>
    agentBubbleRole(group, sessionId, knownSessions);
  // Untracked: what the callback reads must not rerun this, or two chats of
  // one session (a window and the full-screen chat) overwrite each other forever.
  $effect(() => {
    const usage = transcript.usage;
    const entries = transcript.entries;
    untrack(() => onusage?.(usage, entries));
  });
  let copied = $state<string | null>(null);
  /** The failure row opened to all its error said. */
  let unfolded = $state<string | null>(null);

  async function copy(key: string, text: string) {
    await copyText(text);
    copied = key;
    setTimeout(() => copied === key && (copied = null), 1400);
  }

  /** Who wrote a reply, as its name plate says. */
  function replier(speaker: string | undefined): string {
    const own = uiSettings.name.trim() || 'albedo';
    return speaker === 'albedo'
      ? own
      : (speaker ?? session?.assistant_name ?? own);
  }
  /** A message's name for screen readers: who wrote it, and when if known. */
  function byline(who: string, at: number | undefined): string {
    return at ? `${who} · ${stamp(at)}` : who;
  }
  // The turn whose reply the pointer is over, by the key of its sign-off row,
  // which shows its actions (trace, copy) for the whole reply and not just
  // while the row itself is under the pointer. Found in the page when the
  // pointer moves: a reply's sign-off is the next one after it, before the
  // next message you sent.
  let hot = $state<string | null>(null);

  function hover(event: PointerEvent) {
    const start = (event.target as Element).closest('.assistant, [data-end]');
    let row = start?.closest('.row') ?? null;
    while (row && !row.querySelector(':scope > :is([data-end], .user)'))
      row = row.nextElementSibling;
    hot =
      row?.querySelector(':scope > [data-end]')?.getAttribute('data-end') ??
      null;
  }
  const last = $derived(
    transcript.groups.findLast(
      (group) =>
        // Sessions started by the work still going leave it the last thing said.
        group.kind !== 'started' &&
        (group.kind !== 'user' || group.state === 'seen'),
    ),
  );
  const activity = $derived(
    session?.activity?.lines
      .findLast((line) => line.text.trim())
      ?.text.trim() ?? '',
  );
  const compaction = $derived(
    view?.status?.phase === 'compacting'
      ? (transcript.compaction ?? view.status.compaction ?? null)
      : null,
  );
  // The end of the thread wears this session's own face while its turn runs,
  // unless a collapsed work line already shows it.
  const ownFace = $derived(
    (running || answering) &&
      (!!compaction || !(prefs.collapseTraces && last?.kind === 'work')),
  );
  const compactionElapsed = $derived.by(() => {
    clock.tick;
    const started = compaction ? Date.parse(compaction.started_at) : NaN;
    return Number.isFinite(started)
      ? formatElapsed(Math.max(0, Date.now() - started))
      : '';
  });
  const compactionLabel = $derived.by(() => {
    if (!compaction) return '';
    const stages = {
      preparing: 'preparing history',
      pre_compact_hook: 'running pre-compaction hooks',
      post_compact_hook: 'running post-compaction hooks',
      summarizing: 'summarizing chunks',
      merging: 'combining summaries',
      notes: 'rewriting notes',
    };
    const hookPhase: Partial<Record<typeof compaction.stage, string>> = {
      pre_compact_hook: 'pre-compaction hook',
      post_compact_hook: 'post-compaction hook',
    };
    const phase = hookPhase[compaction.stage];
    let stage = stages[compaction.stage];
    if (phase && compaction.hook)
      stage = compaction.asking
        ? `${phase} ${compaction.hook}: asking model`
        : `running ${phase} ${compaction.hook}`;
    const hasBatchCount =
      compaction.total !== null &&
      (compaction.stage === 'summarizing' || compaction.total > 1);
    let count = '';
    if (hasBatchCount)
      count = ` ${compaction.completed}/${compaction.total} completed`;
    else if (compaction.completed > 0)
      count = ` ${compaction.completed} completed`;
    const active =
      !compaction.asking && (compaction.active ?? 0) > 0
        ? ` · ${compaction.active} active`
        : '';
    const strategy = compaction.strategy ? ` · ${compaction.strategy}` : '';
    return `compacting${strategy} · ${stage}${count}${active}${compactionElapsed ? ` · ${compactionElapsed}` : ''}`;
  });
  $effect(() => {
    if (compaction) return clock.use();
  });

  let scroller = $state<HTMLElement>();
  // Parked desktop windows can keep receiving the same stream as a phone.
  transcript.frameEligible = () => !!scroller && !scroller.closest('[inert]');
  let thread = $state<HTMLElement>();
  let top = $state<HTMLElement>();
  let list = $state<HTMLElement>();
  let pinned = $state(true);
  let farFromBottom = $state(false);
  const scrollPin = new ScrollPin();
  let layoutBefore: ScrollSample | null = null;
  let dockHeight = $state(0);
  // The end of the chat as it was when the reader scrolled up from it, so a
  // new message or more of a reply below can be told from older ones loading
  // above.
  const end = $derived(
    `${transcript.groups.at(-1)?.key ?? ''}:${transcript.live.reduce((length, item) => length + item.text.length, 0)}`,
  );
  let leftAt = $state<string | null>(null);
  const unseen = $derived(!pinned && leftAt !== null && end !== leftAt);
  let settled = $state(false);
  let fillPreview = false;
  let olderFailed = $state(false);
  let readingKey = $state<string | null>(null);

  // Only the rows near the view are drawn: a long chat paged in whole would
  // hold tens of thousands of elements, and every one of them in memory.
  // Where the rows start in the scroller and the gap between them are read
  // off the page.
  let listBox = $state({ margin: 0, gap: 14 });
  function placeList() {
    if (!list) return;
    const margin = list.offsetTop;
    const gap = parseFloat(getComputedStyle(list).rowGap) || 0;
    if (margin !== listBox.margin || gap !== listBox.gap)
      listBox = { margin, gap };
  }

  /** About how tall a row of each kind draws, until it is measured. */
  function estimate(group: Group): number {
    if (group.kind === 'assistant') return 160;
    if (group.kind === 'user') return 72;
    if (group.kind === 'work') return 36;
    return 28;
  }

  // Rows a note on the board is tied to stay drawn, so its tie has
  // something to reach wherever the reader is.
  const tied = $derived.by(() => {
    const board = boards.board;
    if (inline || !board) return [];
    const entries = new Set(
      board.list.flatMap((node) => {
        const target = node.type === 'note' ? node.data.target : undefined;
        return target?.window === windowId && 'entry' in target && target.entry
          ? [target.entry]
          : [];
      }),
    );
    if (!entries.size) return [];
    return transcript.groups.flatMap((group, index) =>
      entries.has(group.key) ||
      (group.kind === 'work' &&
        group.steps.some((step) => entries.has(step.key)))
        ? [index]
        : [],
    );
  });

  // The rows a selection spans stay drawn too: a range whose rows unmount
  // loses its ends, and copying it then copies something else.
  let selected = $state<[string, string] | null>(null);
  $effect(() => {
    const select = () => {
      const chosen = getSelection();
      const ends = [chosen?.anchorNode, chosen?.focusNode].map((node) => {
        const row = (
          node instanceof Element ? node : node?.parentElement
        )?.closest<HTMLElement>('.row');
        return row && list?.contains(row) ? row.dataset.key! : null;
      });
      const [from, to] = ends;
      selected =
        chosen && !chosen.isCollapsed && from !== null && to !== null
          ? [from, to]
          : null;
    };
    document.addEventListener('selectionchange', select);
    return () => document.removeEventListener('selectionchange', select);
  });

  const rows = new VirtualList(() => {
    const groups = transcript.groups;
    const keep = [...tied];
    // A prepend can put the reader's row outside the estimated range.
    // Keep its element mounted until holdAt can use its measured position.
    if (!pinned && readingKey !== null) {
      const index = groups.findIndex((group) => group.key === readingKey);
      if (index >= 0) keep.push(index);
    }
    if (selected) {
      const [from, to] = selected.map((key) =>
        groups.findIndex((group) => group.key === key),
      );
      for (let index = Math.min(from, to); index <= Math.max(from, to); index++)
        if (index >= 0) keep.push(index);
    }
    return {
      scroller,
      list,
      count: groups.length,
      getItemKey: (index) => groups[index].key,
      estimateSize: (index) => estimate(groups[index]),
      overscan: 6,
      gap: listBox.gap,
      scrollMargin: listBox.margin,
      anchorTo: pinned ? 'end' : 'start',
      followOnAppend: true,
      scrollEndThreshold: 40,
      useAnimationFrameWithResizeObserver: true,
      scrollTo,
      beforeUpdate: () => {
        layoutBefore = pinned && scroller ? scrollSample(scroller) : null;
      },
      // Rows drawn or dropped above the reader move what they read: held again
      // before the page paints, not a frame later when the thread's size is seen.
      // A scroll since the place was read (its event not yet handled) wins.
      onUpdate: () => {
        const before = layoutBefore;
        layoutBefore = null;
        if (pinned && scroller && before) {
          // A commit can draw fewer rows for a flush and clamp scrollTop
          // before restoring the height; follow the end, not the clamp.
          scrollPin.layoutClamp(before, scrollSample(scroller));
        }
        if (
          pinned ||
          !scroller ||
          (!anchor && scroller.scrollTop !== reading?.top)
        )
          return;
        hold();
      },
      rangeExtractor: (range) => {
        const drawn = defaultRangeExtractor(range);
        if (!keep.length) return drawn;
        return [...new Set([...drawn, ...keep])]
          .filter((index) => index < groups.length)
          .sort((a, b) => a - b);
      },
    };
  });
  // The chat keeps the reader's place itself as rows resize (holdAt, from the
  // page as drawn); the list moving the scroll for them too moves it twice.
  rows.virtualizer.shouldAdjustScrollPositionOnItemSizeChange = () => false;
  const known = untrack(() => heights.get(windowId));
  if (known) rows.virtualizer.itemSizeCache = new Map(known);
  const drawn = $derived(
    rows.items.filter((item) => item.index < transcript.groups.length),
  );

  // A call picked in a trace whose row is not drawn: the row is brought in
  // and left to settle, then the pick is handed on to its steps, which open
  // and bring the call itself into view.
  $effect(() => {
    const entry = traceLink.reveal;
    if (!entry) return;
    untrack(() => {
      const index = transcript.groups.findIndex(
        (group) =>
          group.kind === 'work' &&
          group.steps.some((step) => step.key === entry),
      );
      if (index < 0 || drawn.some((item) => item.index === index)) return;
      traceLink.reveal = null;
      void settleOn(index).then(() => (traceLink.reveal = entry));
    });
  });

  // A note's target in a row (anchors.ts `showTarget`): the row is brought
  // in at once, as a long smooth scroll over rows not yet measured lands
  // short, then the event's own scroll shows the target.
  $effect(() => {
    const view = scroller;
    if (!view) return;
    const reveal = (event: Event) => {
      const row = (event.target as Element).closest<HTMLElement>('.row');
      if (!row || !list?.contains(row)) return;
      event.preventDefault();
      const show = (event as CustomEvent<() => void>).detail;
      void settleOn(Number(row.dataset.index)).then(show);
    };
    view.addEventListener('reveal', reveal);
    return () => view.removeEventListener('reveal', reveal);
  });

  // A trace header about to open or close (WorkSteps): it stays where it is,
  // even at the chat's end, where following the end would carry it away.
  $effect(() => {
    const view = scroller;
    if (!view) return;
    const held = (event: Event) => {
      const element = event.target as Element;
      anchor = { element, top: element.getBoundingClientRect().top };
      if (!pinned) return;
      pinned = false;
      farFromBottom = false;
      scrollPin.unpin();
      leftAt ??= end;
    };
    view.addEventListener('hold', held);
    return () => view.removeEventListener('hold', held);
  });

  /** Scrolls row `index` into view and waits until it is drawn and the scroll has stopped moving. */
  async function settleOn(index: number) {
    // The list scrolls through `scrollTo`, which the chat takes for its own
    // scroll. Nothing may hold against it, and the place is read where it lands.
    pinned = false;
    farFromBottom = false;
    scrollPin.unpin();
    anchor = null;
    reading = null;
    readingKey = null;
    rows.virtualizer.scrollToIndex(index, { align: 'center' });
    let last = NaN;
    for (let frame = 0; frame < 60; frame++) {
      await new Promise(requestAnimationFrame);
      const at = scroller?.scrollTop;
      if (at === last && drawn.some((item) => item.index === index)) break;
      last = at ?? NaN;
    }
    if (!scroller) return;
    const sample = scrollSample(scroller);
    pinned = scrollPin.settle(sample);
    farFromBottom = !pinned && scrollPin.isFar(sample);
    if (!pinned) {
      mark();
      leftAt ??= end;
    } else leftAt = null;
  }

  // What the agent makes while the chat is open opens as it arrives: beside
  // the chat on the canvas, inside it on a phone.
  let opened = 0;
  $effect(() => {
    const made = transcript.made;
    for (const item of made.slice(opened)) {
      if (inline) openArtifact(item);
      else
        boards.board?.artifactMade(item.id, sessionId, item.version, windowId);
    }
    opened = made.length;
  });

  let openedDisplays = 0;
  $effect(() => {
    const shown = transcript.displayed;
    for (const item of shown.slice(openedDisplays)) {
      if (inline) openDisplay(item);
      else
        boards.board?.displayShown(
          sessionId,
          item.entryId,
          item.index,
          item.title,
          item.detail,
          windowId,
        );
    }
    openedDisplays = shown.length;
  });

  // Full screen: a turn that changed files puts its changes on the desk as
  // it ends. The turn the chat opened on is only remembered.
  let ended: string | null = null;
  $effect(() => {
    if (!full || !settled) return;
    const end = transcript.groups.findLast((group) => group.kind === 'end');
    if (!end || end.kind !== 'end' || end.key === ended) return;
    const first = ended === null;
    ended = end.key;
    if (!first && end.changed.files && end.turnId)
      untrack(() => review(end.key, end.turnId!, end.from));
  });

  // What arrives while nobody looks at this chat goes under a "new" line. It
  // is looked at while its page has focus and it is on screen: not in another
  // tab of the board, behind a window that fills it or under the full-screen
  // chat.
  let onScreen = $state(false);
  $effect(() => {
    if (!scroller) return;
    const view = scroller;
    void boards.board?.expanded;
    const observer = new IntersectionObserver((seen) => {
      onScreen =
        seen.at(-1)!.isIntersecting &&
        view.checkVisibility({ visibilityProperty: true });
    });
    observer.observe(view);
    return () => observer.disconnect();
  });
  const watched = $derived(
    settled &&
      notifications.focused &&
      onScreen &&
      (full || layout.phone || layout.split || !layout.focus),
  );

  /** Where the reader had got to when they last looked away, while something came after it. */
  let left = $state.raw<Seen | null>(lastSeen(initialSession));
  const landed = $derived(landings(transcript.entries));
  // Keep the unread boundary until the page that contains it arrives.
  const beforeLoaded = $derived(
    !!left &&
      transcript.more &&
      transcript.entries[0]?.position > left.position,
  );
  const newFrom = $derived.by(() => {
    if (!left || !settled || beforeLoaded) return null;
    return firstUnseen(transcript.groups, landed, left);
  });

  // A hidden page stops its stream and its reads, so on the way back what
  // came meanwhile is still to arrive. It counts as unseen until the stream
  // and one read have caught up, and what comes after as seen.
  let caughtUp = $state(false);
  $effect(() => {
    if (!watched || caughtUp) return;
    let gone = false;
    const catchUp = async () => {
      await transcript.poll().catch(() => {});
      if (gone) return;
      // Another window may have shown this session since.
      left = lastSeen(initialSession);
      if (!beforeLoaded && newFrom === null) left = null;
      caughtUp = true;
    };
    const wait = setTimeout(catchUp, transcript.streaming ? 0 : 3000);
    return () => {
      gone = true;
      clearTimeout(wait);
    };
  });
  $effect(() => {
    if (caughtUp && watched) recordSeen(initialSession, seenIn(transcript));
  });
  $effect(() => {
    if (watched || !caughtUp) return;
    caughtUp = false;
    saveSeen(initialSession);
    left = lastSeen(initialSession);
  });
  $effect(() => () => saveSeen(initialSession));

  const lifetime = new AbortController();
  let historyStatus = $state<'loading' | 'ready' | 'failed'>('loading');
  onMount(() => {
    const release = places.has(windowId)
      ? undefined
      : prioritizeHistory(machine);
    let frame: number | undefined;
    transcript
      .load(!!release)
      .then(() => {
        if (lifetime.signal.aborted) return;
        historyStatus = transcript.error ? 'failed' : 'ready';
        // Fetch one normal page even when a split turn fills the viewport.
        fillPreview =
          !!release &&
          transcript.more &&
          (beforeLoaded ||
            (!transcript.restored && transcript.entries[0]?.kind !== 'user'));
        return restore();
      })
      .finally(() => {
        if (lifetime.signal.aborted) return;
        settled = true;
        // Restoring from disk has not used the connection. Keep the short
        // head start for replay and the first input, not just the cached paint.
        if (release && !transcript.restored)
          frame = requestAnimationFrame(release);
      });
    return () => {
      lifetime.abort();
      if (frame !== undefined) cancelAnimationFrame(frame);
      release?.();
      keep();
      heights.delete(windowId);
      heights.set(windowId, rows.virtualizer.itemSizeCache);
      if (heights.size > 64) heights.delete(heights.keys().next().value!);
    };
  });
  $effect(() => {
    if (!available) return;
    untrack(() => transcript.attach());
    return () => transcript.detach();
  });

  function keep() {
    // Unmounted before it got back to its place, it keeps the one it had.
    if (!settled) return;
    places.delete(windowId);
    const block = reading?.block.getAttribute('data-key');
    if (pinned || !reading || !block || !scroller) return;
    // Rows held by pixels since the place was read moved its share on.
    const rect = reading.block.getBoundingClientRect();
    const share = rect.height
      ? placeOf(rect, scroller.getBoundingClientRect().top, zoom(), 0).share
      : reading.share;
    places.set(windowId, { block, share });
    if (places.size > 64) places.delete(places.keys().next().value!);
  }

  async function loadOlder() {
    if (lifetime.signal.aborted) return false;
    try {
      await transcript.loadOlder(lifetime.signal);
      return true;
    } catch {
      if (!lifetime.signal.aborted) olderFailed = true;
      return false;
    }
  }

  /** Back to where the chat was read before it unmounted, reading earlier pages until that block is in; else its end. */
  async function restore() {
    const place = places.get(windowId);
    if (!place) return toBottom();
    const at = () =>
      transcript.groups.findIndex((group) => group.key === place.block);
    for (let pages = 0; at() < 0 && transcript.more && pages < 20; pages++)
      if (!(await loadOlder())) break;
    const index = at();
    if (index < 0 || !scroller) return toBottom();
    // Off its end while it goes back, or a resize sends it there and the
    // row it went to is no longer drawn.
    pinned = false;
    farFromBottom = false;
    scrollPin.unpin();
    readingKey = place.block;
    await tick();
    const block = list?.querySelector(
      `:scope > [data-key="${CSS.escape(place.block)}"]`,
    );
    if (!block) {
      pinNow();
      readingKey = null;
      return toBottom();
    }
    holdAt(block, place.share);
    mark();
    const sample = scrollSample(scroller);
    pinned = scrollPin.settle(sample);
    farFromBottom = !pinned && scrollPin.isFar(sample);
    if (!pinned) leftAt = end;
  }

  // The stream says when history grows. Polling is the fallback while it is
  // down, quick while the session works.
  $effect(() => {
    if (!available) return;
    const every = transcript.streaming
      ? 20_000
      : running || transcript.pending.length
        ? 1200
        : 5000;
    let stopped = false;
    let timer: ReturnType<typeof setTimeout>;
    const tickOnce = async () => {
      if (!document.hidden && !transcript.loading)
        await transcript.poll().catch(() => {});
      if (!stopped) timer = setTimeout(tickOnce, every);
    };
    timer = setTimeout(tickOnce, every);
    return () => {
      stopped = true;
      clearTimeout(timer);
    };
  });

  // Earlier pages load one at a time when the reader nears the top, keeping
  // their place. Watching starts once the first page sits at the bottom. A
  // reader can scroll through a page before the next arrives, so pages keep
  // loading while the top is still in reach.
  $effect(() => {
    if (!top || !scroller || !settled || !transcript.more || olderFailed)
      return;
    let older = false;
    const view = scroller;
    const edge = top;
    const near = () => view.scrollTop <= edge.offsetTop + 200;
    const observer = new IntersectionObserver(
      async ([entry]) => {
        if ((!entry.isIntersecting && !fillPreview) || older) return;
        older = true;
        try {
          while (transcript.more && (fillPreview || near())) {
            fillPreview = false;
            if (!(await loadOlder())) break;
            await new Promise(requestAnimationFrame);
          }
        } finally {
          older = false;
        }
      },
      { root: scroller, rootMargin: '200px 0px 0px 0px' },
    );
    observer.observe(top);
    return () => observer.disconnect();
  });

  // Stay at the bottom as messages arrive, unless the reader scrolled up.
  $effect(() => {
    transcript.groups;
    activity;
    transcript.live;
    if (pinned) toBottom();
  });

  // A chat at its end stays there as rows resize. One read further up keeps
  // the top edge as many pixels into the row at its top as it was, so a row
  // that grows or shrinks moves only what follows it. A reflow is different:
  // the thread's width changed and its text rewraps, so the edge stays as far
  // through the row as it was (`share`), which `places` also keeps by the
  // row's key. `width` is the thread's width when the place was read, `top`
  // the scroll it was read at.
  let reading: (Place & { block: Element; top: number }) | null = null;

  // A trace header the reader just opened or closed stays where they clicked
  // it until they scroll, however much the trace grows or shrinks under it.
  let anchor: { element: Element; top: number } | null = null;

  function mark() {
    const blocks = list?.children;
    if (!scroller || !blocks?.length) return;
    const edge = scroller.getBoundingClientRect().top;
    let low = 0;
    let high = blocks.length - 1;
    while (low < high) {
      const middle = (low + high + 1) >> 1;
      if (blocks[middle].getBoundingClientRect().top <= edge) low = middle;
      else high = middle - 1;
    }
    const block = blocks[low];
    const rect = block.getBoundingClientRect();
    reading = rect.height
      ? {
          block,
          ...placeOf(rect, edge, zoom(), thread?.offsetWidth ?? 0),
          top: scroller.scrollTop,
        }
      : null;
    readingKey = reading ? block.getAttribute('data-key') : null;
  }

  /** Keeps the reader's place as rows resize: the header they toggled, else the top row. */
  function hold() {
    if (!scroller) return;
    if (anchor?.element.isConnected) {
      const by =
        (anchor.element.getBoundingClientRect().top - anchor.top) / zoom();
      if (Math.abs(by) >= 0.5) scrollTo(scroller.scrollTop + by);
      return mark();
    }
    if (!reading?.block.isConnected) return;
    const width = thread?.offsetWidth ?? 0;
    const by = holdBy(
      reading,
      reading.block.getBoundingClientRect(),
      scroller.getBoundingClientRect().top,
      zoom(),
      width,
    );
    if (Math.abs(by) >= 0.5) scrollTo(scroller.scrollTop + by);
    // Read again at the new width, so the next resize holds from here.
    if (width !== reading.width) mark();
  }

  /** Scrolls the thread so its top edge is `share` of the way through `block`. */
  function holdAt(block: Element, share: number) {
    if (!scroller) return;
    const rect = block.getBoundingClientRect();
    const by =
      (rect.top + share * rect.height - scroller.getBoundingClientRect().top) /
      zoom();
    // Any write ends a smooth scroll under way, even one to where it already is.
    if (Math.abs(by) >= 0.5) scrollTo(scroller.scrollTop + by);
  }

  function scrollSample(view: HTMLElement): ScrollSample {
    return {
      scrollTop: view.scrollTop,
      scrollHeight: view.scrollHeight,
      clientHeight: view.clientHeight,
    };
  }

  function pinNow() {
    pinned = true;
    farFromBottom = false;
    leftAt = null;
    scrollPin.pin(scroller?.scrollTop ?? 0);
  }

  // The thread is watched as well as the view: maths, diagrams and images
  // draw after their message is in, and a chat at its end must follow them
  // rather than let scroll anchoring leave it short of the end.
  $effect(() => {
    if (!scroller || !thread) return;
    const view = scroller;
    const observer = new ResizeObserver(() => {
      placeList();
      if (pinned) {
        if (scrollPin.scrolledUp(scrollSample(view))) {
          scrolled();
          return;
        }
        return scrollTo(view.scrollHeight);
      }
      hold();
    });
    observer.observe(view);
    observer.observe(thread);
    return () => observer.disconnect();
  });

  /**
   * Screen pixels over the thread's own: a window's zoom and a canvas's.
   * Read off the whole thread, whose rounded height is off by far less than
   * the scroller's would be over a long jump.
   */
  function zoom() {
    return thread
      ? thread.getBoundingClientRect().height / thread.offsetHeight || 1
      : 1;
  }

  async function toBottom() {
    await tick();
    if (!pinned || !scroller) return;
    if (scrollPin.scrolledUp(scrollSample(scroller))) {
      scrolled();
      return;
    }
    scrollTo(scroller.scrollHeight);
  }

  /**
   * Scrolls the thread for the reader: the scroll event that lands where this
   * put it neither unpins nor moves where they are reading. A wheel that moves
   * it on in the same frame still counts as theirs.
   */
  function scrollTo(top: number) {
    if (!scroller) return;
    const before = scroller.scrollTop;
    scroller.scrollTop = top;
    const after = scroller.scrollTop;
    scrollPin.noteWrite(before, after);
    if (reading?.top === before) reading.top = after;
    rows.syncScroll(after);
  }

  // On a phone the composer floats over the thread, which scrolls on under it;
  // a draft growing taller must not bury the end of a chat that was there.
  $effect(() => {
    if (!inline) return;
    dockHeight;
    if (pinned) toBottom();
  });

  // Only the reader moving up leaves the end. The queue or composer growing
  // under a chat at its end widens the gap without moving the scroll, and a
  // zoomed scroll reads back a fraction off what was written.
  function scrolled() {
    if (!scroller) return;
    const was = pinned;
    const decision = scrollPin.onScroll(scrollSample(scroller));
    if (decision.automatic) return;
    anchor = null;
    pinned = decision.pinned;
    farFromBottom = decision.farFromBottom;
    if (decision.snapToBottom) return toBottom();
    if (!pinned) mark();
    if (was && !pinned) leftAt = end;
    else if (pinned) leftAt = null;
  }

  /** Back to the end at once. */
  function latest() {
    pinNow();
    anchor = null;
    reading = null;
    readingKey = null;
    rows.virtualizer.scrollToEnd();
  }

  // Notes tied to this chat or any window of its session go with the next
  // message, after what was typed, unless they are kept alone.
  const going = $derived(
    !inline && boards.board
      ? drafts(boards.board, sessionId).filter((note) => !note.data.alone)
      : [],
  );

  /** Moves the draft into a note beside the window, for writing at length. */
  function popout(text: string) {
    const board = boards.board;
    const frame = scroller?.closest('.window-slot')?.getBoundingClientRect();
    const spot = frame && board?.besideWindow(windowId, frame.bottom - 240);
    board?.addNote(
      spot ? { x: spot.x, y: spot.y } : { x: 0, y: 0 },
      { kind: 'window', window: windowId },
      text,
      spot?.canvas,
    );
  }

  /** Stops the turn; messages queued behind it were cancelled, so they come back to the composer. */
  async function stop() {
    const source = transcript;
    if (source.editPending || source.editing?.draft.reading) return;
    const id = source.sessionId;
    // An edit ends first, so the message it held comes back through the cancel path.
    transcript.cancelEdit();
    const cancelled = await interruptSession(id);
    const sends = source.take(cancelled);
    if (sends.length) draftOf(id).restore(sends);
  }

  // The first message on a profile whose sign-in breaks its provider's terms
  // waits behind the warning: send goes on and records it seen for every
  // client, edit puts the message back in the composer.
  type Held = {
    terms: LoginTerms;
    answerId?: string;
    text: string;
    images: Attached[];
    files: AttachedFile[];
  };
  let held = $state<Held | null>(null);
  $effect(() => {
    void sessionId;
    void terms.refresh();
  });

  function send(text: string, images: Attached[], files: AttachedFile[]) {
    const owed = terms.owed(session?.provider_profile);
    if (owed) held = { terms: owed, text, images, files };
    else deliver(text, images, files);
  }

  function sendHeld() {
    if (!held) return;
    const { terms: seen, answerId, text, images, files } = held;
    held = null;
    if (answerId) void sendQuick(text, answerId, seen);
    else {
      deliver(text, images, files);
      void terms.dismiss(seen.id);
    }
  }

  function editHeld() {
    if (!held) return;
    const { text, images, files } = held;
    held = null;
    draftOf(sessionId).restore([{ text, images, files }]);
  }

  let checkingReply = $state(false);

  const lastQuestion = $derived.by(() => {
    if (
      historyStatus !== 'ready' ||
      running ||
      answering ||
      transcript.pending.length ||
      session?.moved ||
      session?.move_pending ||
      session?.closed ||
      session?.status?.blocking_reason
    )
      return null;
    const last = transcript.blocks.findLast(
      (block) => block.kind === 'user' || block.kind === 'assistant',
    );
    return last?.kind === 'assistant' && asks(last.text) ? last.key : null;
  });

  async function sendQuick(
    text: string,
    answerId: string,
    accepted?: LoginTerms,
  ) {
    if (checkingReply) return;
    transcript.quickReplyFeedback = '';
    checkingReply = true;
    const signal = lifetime.signal;
    try {
      if (historyStatus !== 'ready') {
        transcript.quickReplyFeedback =
          'quick reply wasn’t sent because chat history could not load.';
        return;
      }
      const current = await getSession(sessionId, signal);
      if (signal.aborted) return;
      if (
        lastQuestion !== answerId ||
        current.activity.latest_answer?.message_id !== answerId ||
        current.status.phase !== 'idle' ||
        current.status.blocking_reason ||
        current.closed ||
        current.moved ||
        current.move_pending ||
        current.pending_inputs.length
      ) {
        transcript.quickReplyFeedback =
          'quick reply wasn’t sent because the chat changed.';
        return;
      }
      const owed = terms.owed(current.provider_profile);
      if (owed && owed.id !== accepted?.id) {
        held = { terms: owed, answerId, text, images: [], files: [] };
      } else {
        const sent = await deliver(text, [], [], answerId);
        if (sent && accepted) void terms.dismiss(accepted.id);
      }
    } catch {
      if (!signal.aborted)
        transcript.quickReplyFeedback =
          'quick reply wasn’t sent because the current chat could not be checked.';
    } finally {
      checkingReply = false;
    }
  }

  $effect(() => {
    if (
      !available ||
      !inline ||
      historyStatus === 'loading' ||
      transcript.sessionId !== sessionId ||
      layout.reply?.session !== sessionId
    )
      return;
    if (
      full
        ? layout.phone || layout.focus !== sessionId
        : !layout.phone || layout.session !== sessionId
    )
      return;
    const reply = layout.takeReply(sessionId, full ? 'focus' : 'phone');
    if (reply) untrack(() => void sendQuick(reply.text, reply.answerId));
  });

  function deliver(
    text: string,
    images: Attached[],
    files: AttachedFile[],
    observedAnswer?: string,
  ) {
    pinNow();
    left = null;
    const board = boards.board;
    if (!board || !going.length)
      return transcript.send(text, images, files, observedAnswer);
    const notes = going;
    const sending = transcript.send(
      compose(board, notes, text),
      images,
      files,
      observedAnswer,
    );
    if (observedAnswer === undefined) finishNotes(board, notes);
    else
      return sending.then((sent) => {
        if (sent) finishNotes(board, notes);
        return sent;
      });
    return sending;
  }

  /** Up arrow in an empty composer: edits the newest message still waiting. */
  function editLatest() {
    const id = transcript.latestOwn();
    if (id) void transcript.beginEdit(id);
  }

  // Slash commands: skills and command inputs join the transcript like a
  // message; reads and changes answer here, above the composer, until dismissed.
  let commands = $state<Command[]>([]);
  let answer = $state<{ name: string; text: string; failed: boolean } | null>(
    null,
  );
  const offered = $derived([
    ...commands,
    cdCommand,
    btwCommand,
    statsCommand,
    wrappedCommand,
  ]);
  const loadCommands = commandLoader(
    initialSession,
    lifetime.signal,
    (found) => {
      commands = found;
      if (answer?.name === 'commands') answer = null;
    },
    (error) => {
      answer = {
        name: 'commands',
        text: String((error as Error).message ?? error),
        failed: true,
      };
    },
  );

  // An empty chat needs the catalogue to offer the recent-work skill.
  const offerRecentWork = $derived(
    !transcript.loading &&
      !transcript.error &&
      !transcript.more &&
      !transcript.groups.length &&
      !session?.moved &&
      !running,
  );
  $effect(() => {
    if (available && (!pairedTransport() || offerRecentWork)) loadCommands();
  });
  const recentWork = $derived(
    offerRecentWork
      ? commands.find((item) => item.slash_name === '/recent-work')
      : undefined,
  );

  async function shell(commandText: string): Promise<boolean> {
    let attempt: ReturnType<typeof pendingShell>;
    try {
      attempt = pendingShell(sessionId, commandText);
    } catch (error) {
      answer = {
        name: '!',
        text: `${(error as Error).message ?? error}`,
        failed: true,
      };
      return false;
    }
    try {
      let result;
      try {
        result = await getShellCommand(sessionId, attempt.id);
      } catch (error) {
        if (!(error instanceof ApiError && error.status === 404)) throw error;
        result = await submitShellCommand(
          sessionId,
          attempt.id,
          attempt.command,
        );
      }
      pinNow();
      transcript.trackShell(result);
      try {
        resolveShell(attempt);
      } catch (error) {
        answer = {
          name: '!',
          text: `command was recorded, but its retry marker could not be cleared: ${(error as Error).message ?? error}`,
          failed: true,
        };
      }
      return true;
    } catch (error) {
      answer = {
        name: '!',
        text: String((error as Error).message ?? error),
        failed: true,
      };
      return false;
    }
  }

  async function command(chosen: Command, rest: string) {
    answer = null;
    if (chosen === btwCommand) return btw(rest);
    if (chosen === cdCommand) return cd(rest);
    // The catalogue's /export lists a session's exports; the dialog does the
    // whole job.
    if (chosen.slash_name === '/export') return sessionExports.open(sessionId);
    if (chosen === statsCommand || chosen === wrappedCommand)
      return recapCommand(chosen, rest);
    if (chosen.slash_name === '/questions') {
      await userQuestions.refresh(true);
      return;
    }
    try {
      const outcome = await invoke(sessionId, chosen, rest, uuidv7());
      if (outcome)
        answer = {
          name: chosen.slash_name,
          text:
            chosen.slash_name === '/live-output'
              ? liveOutputAnswer(outcome.result, uiSettings.liveOutput)
              : chosen.delivery === 'mutation'
                ? changed(outcome.result)
                : describe(outcome.result),
          failed: false,
        };
      else pinNow();
      if (chosen.delivery === 'mutation') sessions.refresh(machine);
    } catch (error) {
      answer = {
        name: chosen.slash_name,
        text: String((error as Error).message ?? error),
        failed: true,
      };
    }
  }

  // /stats and /wrapped as the client runs them: views of the whole daemon,
  // opened over the board, never inputs to this session.
  async function recapCommand(chosen: Command, rest: string) {
    const fail = (text: string) =>
      (answer = { name: chosen.slash_name, text, failed: true });
    if (machine)
      return fail(
        `open albedo web on ${sessions.mesh.label(machine)} for this command`,
      );
    if (!(await statsSupported()))
      return fail('this daemon is too old for stats; update it and try again');
    if (chosen === statsCommand) return recap.openStats();
    const year = rest ? Number(rest) : new Date().getFullYear();
    if (!Number.isInteger(year) || year < 2000)
      return fail(`${rest} is not a year`);
    openWrapped(year);
  }

  // /btw as the client runs it: the question goes to the side-question
  // resource and its card, never to the transcript or pending inputs.
  async function btw(rest: string) {
    if (!(await sideQuestionsSupported(machine))) {
      answer = {
        name: '/btw',
        text: 'side questions are unavailable. check the connection and daemon version.',
        failed: true,
      };
      return;
    }
    if (!rest) {
      if (!sideQuestions.reopen())
        answer = {
          name: '/btw',
          text: 'no side question yet; ask one with /btw followed by your question',
          failed: false,
        };
      return;
    }
    try {
      await sideQuestions.ask(rest);
    } catch (error) {
      answer = {
        name: '/btw',
        text: String((error as Error).message ?? error),
        failed: true,
      };
    }
  }

  /** Opens another session from this chat: in this view when it fills the screen, else beside it on the board. */
  function openBeside(id: string) {
    if (full) layout.focusSession(id);
    else if (layout.phone) layout.open(id);
    else boards.board?.openSession(id, windowId);
  }

  // A link to a session in a message (Markdown.svelte) opens it beside the chat.
  $effect(() => {
    const root = thread;
    const follow = (event: MouseEvent) => {
      const link = (event.target as Element | null)?.closest<HTMLElement>(
        'a[data-session]',
      );
      if (link) openBeside(sessionKey(machine, link.dataset.session!));
    };
    root?.addEventListener('click', follow);
    return () => root?.removeEventListener('click', follow);
  });

  // The sessions this one started, by an agent's call or a click alike. The
  // transcript places their rows; what each is doing comes with each read.
  let started = $state.raw(new Map<string, Session>());
  $effect(() =>
    available
      ? watchStarted(sessionId, (found) => {
          if (!found) return;
          started = new Map(found.map((session) => [session.id, session]));
          transcript.started = found.map((session) => ({
            id: session.id,
            at: Date.parse(session.created_at ?? '') || 0,
          }));
        })
      : undefined,
  );
  // They start during a turn or by a click, which the session list hears of.
  $effect(() => {
    void running;
    void sessions.revision;
    pokeStarted(sessionId);
  });

  /** Opens the session a side question continued in, the way any session opens here. */
  async function openContinued(id: string) {
    const draft = draftOf(id);
    draft.requestFocus();
    sessions.refresh(machine);
    openBeside(id);
    await tick();
    if (draft.focus) {
      draft.consumeFocusRequest();
      draft.focus();
    }
  }

  // /cd as the terminal runs it: a folder here moves the session at once; one
  // on another host asks whether the whole agent moves to that host's daemon.
  let question = $state<CdQuestion | null>(null);

  async function cd(typed: string) {
    if (!session) return;
    if (session.move_pending) return reviewChecklist();
    if (!typed) {
      answer = {
        name: '/cd',
        text: 'type a folder: /cd path, or /cd host:/path',
        failed: false,
      };
      return;
    }
    const target = cdTarget(session.workspace, typed);
    if (splitHost(target)[0]) {
      question?.close();
      question = new CdQuestion(sessionId, target);
      return;
    }
    await moveTo(target);
  }

  /** Moves the session to another folder on this daemon, its kernel where that folder is; a ~ folder is named by the daemon first. */
  async function moveTo(target: string) {
    try {
      const [host, path] = splitHost(target);
      await moveWorkspace(
        sessionId,
        host || path.startsWith('/')
          ? target
          : (await browse(target, machine)).directory,
      );
      sessions.refresh(machine);
    } catch (error) {
      answer = {
        name: '/cd',
        text: String((error as Error).message ?? error),
        failed: true,
      };
    }
  }

  /** Opens the checklist of the move waiting on it again, after a later. */
  function reviewChecklist() {
    const pending = session?.move_pending;
    if (
      question &&
      (question.phase === 'checklist' || question.phase === 'finishing')
    )
      question.hidden = false;
    else if (pending) {
      question?.close();
      question = new CdQuestion(sessionId, pending.host, pending.transfer_id);
    }
  }
  const pendingHost = $derived(
    session?.moved
      ? ''
      : question?.phase === 'checklist' || question?.phase === 'finishing'
        ? question.host
        : (session?.move_pending?.host ?? ''),
  );

  function closeQuestion() {
    move?.close();
    question?.close();
    question = null;
    move = null;
  }

  // A computer picked from the composer. The dialog asks what goes along; a
  // session nobody has spoken to has nothing to choose, so it just goes.
  let move = $state.raw<SessionMove | null>(null);

  /** The checklist of what still fires here is the /cd box's, however the move began. */
  const asksToDisarm = $derived(
    question?.phase === 'checklist' || question?.phase === 'finishing',
  );

  async function moveToComputer(to: Destination, copies: Promise<GitCopies>) {
    if (session?.move_pending) return reviewChecklist();
    closeQuestion();
    const picked = new SessionMove(sessionId, to, copies, session?.name ?? '');
    const fresh = !running && !transcript.entries.length;
    picked.question.hidden = fresh;
    move = picked;
    question = picked.question;
    if (!fresh) return;
    await Promise.all([picked.read, picked.question.checked]);
    if (move !== picked) return;
    const q = picked.question;
    if (picked.copy && picked.ready && !q.picks.length && !q.waiting) {
      picked.bring = 'context';
      picked.direct = true;
      await picked.go();
    } else q.hidden = false;
  }

  $effect(() => {
    if (running || !move) return;
    const waited = move;
    untrack(() => {
      if (waited.queued) void waited.resume();
      else if (waited.question.busy) void waited.question.recheck();
    });
  });

  /** The key of a linked computer's home a session moved to, by its id or its name; undefined when this client can't reach it. */
  function homeOf(host: string): string | undefined {
    const { mesh } = sessions;
    if (!host) return;
    if (host === mesh.localId || host === mesh.local) return '';
    for (const peer of mesh.peers.values())
      if (host === peer.id || host === peer.name)
        return peer.offline ? undefined : peer.id;
  }

  /** Opens the session where it lives now, in place of this copy of it. */
  function openMoved(home: string) {
    closeQuestion();
    sessions.refresh(home);
    const id = sessionKey(home, sessionTarget(sessionId).id);
    if (full || layout.phone) return openBeside(id);
    boards.board?.remove(windowId, { undoable: false });
    boards.board?.openSession(id);
  }

  /** No: the kernel alone goes to the folder's host, as /cd always did. */
  function answerNo() {
    const target = question!.target;
    closeQuestion();
    void moveTo(target);
  }

  // Nobody was asked about an untouched session, so nobody is told either.
  $effect(() => {
    if (!move?.direct || question?.phase !== 'moved') return;
    const home = homeOf(move.to.id);
    if (home !== undefined) untrack(() => openMoved(home));
  });

  onMount(() => closeQuestion);

  // The list learns the session moved, or waits on its checklist, as soon as the move does.
  $effect(() => {
    if (question?.phase === 'moved' || question?.phase === 'checklist')
      sessions.refresh(machine);
  });

  // A moved session's daemon home there, read from its move once.
  let movedHome = $state<string | null>(null);
  $effect(() => {
    const transfer = session?.moved?.transfer_id;
    movedHome = null;
    if (!transfer) return;
    const controller = new AbortController();
    readMove(transfer, controller.signal, machine)
      .then((move) => (movedHome = move.target_home))
      .catch(() => {});
    return () => controller.abort();
  });

  function changed(result: unknown): string {
    const message = (result as Record<string, unknown> | null)?.message;
    return typeof message === 'string' ? message : 'done';
  }

  /** A command's answer as text: its message when it has one, else the JSON. */
  function describe(result: unknown): string {
    if (typeof result === 'string') return result;
    const record = result as Record<string, unknown> | null;
    for (const key of ['text', 'message', 'summary'])
      if (typeof record?.[key] === 'string') return record[key] as string;
    return JSON.stringify(result, null, 2);
  }
</script>

{#if agentsOpen}
  <div class="extensions-page agents-page">
    <header class="bar" bind:this={agentsHead}>
      <Button
        variant="ghost"
        icon="chevron-left"
        label="back to chat"
        onclick={closeAgents}
      />
      <h1>started sessions</h1>
    </header>
    {#await agentsView() then AgentsView}<AgentsView
        {sessionId}
        onopen={(agent) => openAgent(agent, true)}
        onartifact={(found) => {
          closeAgents();
          openArtifact({
            id: found.id,
            version: found.version,
            title: found.title,
          });
        }}
      />{/await}
  </div>
{/if}

{#if extensionsOpen}
  <div class="extensions-page">
    <header bind:this={extensionsHead}>
      <Button
        variant="ghost"
        icon="chevron-left"
        aria-label="back to chat"
        onclick={closeExtensions}
      >
        back
      </Button>
      <h1>extensions</h1>
    </header>
    {#await extensionsView() then ExtensionsView}<ExtensionsView
        {sessionId}
      />{/await}
  </div>
{/if}

<div
  class="chat"
  inert={extensionsOpen || agentsOpen}
  class:inline
  class:full
  style:--dock={inline ? `${dockHeight}px` : undefined}
>
  <div class="file-drop" aria-hidden="true">
    <span>drop files here</span><small>
      {session?.location?.host
        ? 'images join your next message; files need a local workspace'
        : 'images and files join your next message'}
    </small>
  </div>
  {#if inline && !full}
    <header class="bar">
      {#if onback}
        <Button
          variant="ghost"
          icon="chevron-left"
          label="back to sessions"
          class="back"
          onclick={onback}
        />
      {/if}
      <h1>{sessions.mesh.title(sessionId, session?.name)}</h1>
      <MenuButton label="session menu" bind:open={sessionMenu}>
        {#snippet icon()}<Icon name="ellipsis" />{/snippet}
        <SessionMarks {session} close={() => (sessionMenu = false)} />
        {#if session?.parent_id}
          <li><button onclick={openAgents}>agents</button></li>
        {/if}
        <li><button onclick={openExtensions}>extensions</button></li>
        <li>
          <button
            onclick={() => {
              sessionMenu = false;
              copyText(sessionTarget(sessionId).id);
            }}
          >
            copy session id
          </button>
        </li>
        {#if enabled('export')}
          <li>
            <button
              onclick={() => {
                sessionMenu = false;
                sessionExports.open(sessionId);
              }}
            >
              export this session
            </button>
          </li>
        {/if}
      </MenuButton>
      <span class="top-tools">
        <AgentsButton {sessionId} {rootId} busy={running} onopen={openAgents} />
        <ArtifactsButton
          {sessionId}
          busy={running}
          onopen={(found) =>
            openArtifact({
              id: found.id,
              version: found.version,
              title: found.title,
            })}
        />
        <SkillsButton {sessionId} busy={running} />
        <EditorServersButton
          {sessionId}
          acp={session?.acp !== undefined}
          busy={running}
        />
        <JobsButton
          {sessionId}
          onopen={(job) => {
            commandPanel = null;
            displayed = null;
            terminal = { job, command: '' };
          }}
        />
      </span>
    </header>
  {/if}
  <!-- To a screen reader this is a log: a turn is read when it ends, and only
       while the log follows the end, since rows the list draws as you scroll
       back are not news. It takes focus so the keys scroll it. -->
  <!-- svelte-ignore a11y_no_noninteractive_tabindex (the keys scroll a focused log) -->
  <div
    class="scroller nowheel"
    class:following={pinned && running && overlayScrollbars}
    bind:this={scroller}
    onscroll={scrolled}
    role="log"
    aria-label="messages"
    aria-live={pinned ? 'polite' : 'off'}
    aria-busy={running}
    tabindex="0"
  >
    {#if !settled && !transcript.error}
      <!-- Shaped like the end of a typical chat, as measured at phone width:
           a work line, your message, more work, then the reply's last lines
           and its sign-off, sitting at the bottom where the chat will open. -->
      <div class="skeleton" aria-label="loading the chat" role="status">
        <span class="bar work"></span>
        <span class="bubble-shape"></span>
        <span class="bar work"></span>
        {#each [92, 100, 84, 96, 70, 88, 100, 60] as width, index (index)}<span
            class="bar line"
            style:width="{width}%"
          ></span>{/each}
        <span class="bar end"></span>
      </div>
    {/if}
    <div
      class="thread"
      class:waiting={!settled}
      bind:this={thread}
      onpointerover={hover}
      onpointerleave={() => (hot = null)}
      role="presentation"
    >
      <div bind:this={top}></div>
      {#if transcript.loading}
        <span></span>
      {:else if transcript.error}
        <p class="quiet error">
          <span aria-hidden="true">(｡•︿•｡)</span> couldn't read the transcript: {transcript.error}
        </p>
      {:else if olderFailed}
        <p class="quiet error">
          couldn't load earlier messages.
          <Button size="sm" onclick={() => (olderFailed = false)}>retry</Button>
        </p>
      {:else if transcript.groups.length === 0 && !transcript.more}
        <p class="quiet">
          <span aria-hidden="true">(˶ᵔ ᵕ ᵔ˶)</span> nothing here yet. say hi below
        </p>
        {#if recentWork}
          <p class="quiet">
            <Button
              icon="clock"
              onclick={() => recentWork && void command(recentWork, '')}
            >
              pick up recent work
            </Button>
          </p>
        {/if}
      {:else if transcript.more}
        <p class="quiet">earlier messages load as you scroll up</p>
      {/if}

      <div class="rows" bind:this={list}>
        {#each drawn as item (item.key)}
          {@const group = transcript.groups[item.index]}
          <div class="row" data-index={item.index} data-key={item.key}>
            {#if item.key === newFrom}
              <div class="new"><Separator label="new" /></div>
            {/if}
            {#if group.kind === 'user' && roleOf(group) === 'subagent'}
              <details
                class="note mail"
                data-entry={group.key}
                data-block={group.key}
              >
                <summary>
                  <Icon name="chevron-right" size={14} class="chev" />
                  <span>
                    received mail from <b>
                      {group.from?.trim() || 'a subagent'}
                    </b>
                  </span>
                </summary>
                <div class="user incoming subagent">
                  <div class="bubble">{@render words(group.text)}</div>
                  {#if group.at}
                    <span class="user-foot">{@render sent(group.at)}</span>
                  {/if}
                </div>
              </details>
            {:else if group.kind === 'user'}
              {@const unseen =
                group.state === 'sending' || group.state === 'sent'}
              {@const fromAgent = roleOf(group) !== null}
              {@const senderLabel =
                (group.from?.trim() || null) ?? (fromAgent ? 'agent' : null)}
              {@const pictures = group.images.filter(
                (picture) => !clipKind(picture.mime),
              )}
              {@const clips = group.images.filter((picture) =>
                clipKind(picture.mime),
              )}
              {@const number = (picture: Picture) =>
                group.images.indexOf(picture) + 1}
              <div
                class="user"
                role="article"
                aria-label={byline(senderLabel ?? 'you', group.at)}
                class:incoming={fromAgent}
                class:other-agent={fromAgent}
                class:failed={group.state === 'failed'}
                data-entry={group.key}
                data-block={group.key}
              >
                {#if senderLabel || group.gap}
                  <span
                    class="plate"
                    title={fromAgent ? `agent · ${senderLabel}` : undefined}
                  >
                    {#if fromAgent}<span class="sr-only">
                        mail from another agent,
                      </span>{/if}<span
                      class:you={!senderLabel}
                      class:other-agent={fromAgent}
                    >
                      {senderLabel ?? 'you'}
                    </span>{#if group.gap}<span class="meta">
                        {' · '}{group.gap}
                      </span>{/if}
                  </span>
                {/if}
                {#if pictures.length}
                  <div class="pictures" class:unseen>
                    <ImageGallery {pictures} label="Image">
                      {#snippet children(open)}
                        {#each pictures as picture, index (index)}
                          {@const thumb = thumbnailSource(picture)}
                          <a
                            href={mediaUrl(picture.src) ?? '#'}
                            onclick={(event) => open(event, index)}
                            onkeydown={(event) => {
                              if (event.key === 'Enter')
                                event.stopPropagation();
                            }}
                            target={mediaUrl(picture.src)
                              ? '_blank'
                              : undefined}
                            rel="noopener noreferrer"
                            title="Image #{number(picture)}"
                          >
                            <img
                              src={mediaUrl(thumb.src)}
                              srcset={mediaUrl(thumb.src)
                                ? thumb.srcset
                                : undefined}
                              {@attach daemonMedia(thumb.src)}
                              alt="Image #{number(picture)}"
                              width={picture.width}
                              height={picture.height}
                              loading="lazy"
                              decoding="async"
                            />
                          </a>
                        {/each}
                      {/snippet}
                    </ImageGallery>
                  </div>
                {/if}
                {#if clips.length}
                  <div class="clips" class:unseen>
                    <Clips
                      {clips}
                      label="Image"
                      numbers={clips.map(number)}
                      end
                    />
                  </div>
                {/if}
                {#if group.files.length}
                  <ul
                    class="attached-files"
                    class:unseen
                    aria-label="attached files"
                  >
                    {#each group.files as file, index (index)}
                      {@const name = filenameParts(file.name)}
                      <li title={file.name}>
                        <span class="thumb"><Icon name="file-text" /></span>
                        <span class="body">
                          <span class="attachment-name">
                            <span>{name.stem}</span><span>
                              {name.extension}
                            </span>
                          </span>
                          <span class="attachment-size">
                            {formatSize(file.size)}
                          </span>
                        </span>
                      </li>
                    {/each}
                  </ul>
                {/if}
                {#if group.text.trim()}
                  <div class="bubble" class:unseen>
                    {@render words(group.text)}
                  </div>
                {/if}
                {#if group.at || group.skill || (transcript.receipt === group.key && group.state !== 'failed')}
                  <span class="user-foot">
                    {#if group.skill}<span
                        class="skill"
                        title="loaded the {group.skill} skill"
                      >
                        skill · {group.skill}
                      </span>{/if}
                    {#if group.at}{@render sent(group.at)}{/if}
                    {#if transcript.receipt === group.key && group.state !== 'failed'}
                      <Receipt state={group.state} />
                    {/if}
                  </span>
                {/if}
                {#if group.state === 'failed'}
                  <span class="problem">
                    <Icon name="circle-alert" size={14} />
                    not sent: {group.error}
                    <Button
                      size="sm"
                      onclick={() =>
                        transcript.retry(group.key.slice('pending:'.length))}
                    >
                      retry
                    </Button>
                    <Button
                      variant="ghost"
                      size="sm"
                      onclick={() =>
                        transcript.discard(group.key.slice('pending:'.length))}
                    >
                      discard
                    </Button>
                  </span>
                {/if}
              </div>
            {:else if group.kind === 'assistant'}
              <div
                class="assistant"
                role="article"
                aria-label={byline(replier(group.speaker), group.at)}
                data-entry={group.key}
                data-block={group.key}
              >
                {#if group.plate}<span class="plate agent">
                    {replier(group.speaker)}
                  </span>{/if}
                <Markdown
                  text={group.text}
                  streaming={group.key.startsWith('live:')}
                  frame={group.frame}
                />
              </div>
            {:else if group.kind === 'shell'}
              <ShellCommand
                {sessionId}
                command={group.command}
                onopen={() => openShellCommand(group.command.id)}
                openLabel={inline
                  ? 'Open command output'
                  : 'Open command on canvas'}
              />
            {:else if group.kind === 'work'}
              <WorkSteps
                block={group.key}
                steps={group.steps}
                live={running &&
                  (group === last ||
                    group.steps.some(
                      (step) =>
                        step.kind === 'progress' ||
                        step.key.startsWith('live:') ||
                        (step.kind === 'tool' && !step.done),
                    ))}
                {transcript}
                session={view}
                onreview={(turnId, from, path) =>
                  review(group.key, turnId, from, path)}
                onartifact={openArtifact}
                ondisplay={openDisplay}
              />
            {:else if group.kind === 'started'}
              <StartedSessions
                block={group.key}
                sessions={group.ids.flatMap((id) => started.get(id) ?? [])}
                onopen={(session) => {
                  sessions.adopt(session);
                  openBeside(session.id);
                }}
              />
            {:else if group.kind === 'end'}
              {@const metaText = [
                group.elapsedMs >= 1000 ? formatElapsed(group.elapsedMs) : '',
                group.tools
                  ? `${group.tools} ${group.tools === 1 ? 'tool' : 'tools'}`
                  : '',
              ]
                .filter(Boolean)
                .join(' · ')}
              {@const hasReview = !!(group.changed.files && group.turnId)}
              <p
                class="end"
                class:hot={hot === group.key}
                data-end={group.key}
                data-block={group.key}
              >
                <span
                  class="face kaomoji"
                  title={group.mood}
                  aria-hidden="true"
                >
                  {face(group.mood, group.seed)}
                </span>
                {#if metaText}
                  <span class="meta">{metaText}</span>
                {/if}
                {#if hasReview}
                  <button
                    class="review"
                    title="review this turn's changes"
                    aria-expanded={inline ? shown?.at === group.key : undefined}
                    onclick={() => review(group.key, group.turnId!, group.from)}
                  >
                    <Icon name="git-compare" size={14} />
                    review {group.changed.files}
                    {group.changed.files === 1 ? 'file' : 'files'}
                    {#if group.changed.added || group.changed.removed}<span
                        class="added"
                      >
                        +{group.changed.added}
                      </span>
                      <span class="removed">−{group.changed.removed}</span>{/if}
                  </button>
                {/if}
                {#if group.seed}
                  <time
                    class="stamp"
                    datetime={new Date(group.seed).toISOString()}
                    title={fullStamp(group.seed)}
                  >
                    {metaText && !hasReview
                      ? `· ${stamp(group.seed)}`
                      : stamp(group.seed)}
                  </time>
                {/if}
                {#if (group.turnId && group.tools && !inline) || group.text}
                  <span class="actions">
                    {#if group.turnId && group.tools && !inline}
                      <Button
                        variant="ghost"
                        size="sm"
                        icon="activity"
                        title="trace this turn and its agents on a timeline"
                        label="trace this turn"
                        onclick={() =>
                          boards.board?.openTrace(
                            sessionId,
                            group.from,
                            windowId,
                          )}
                      />
                    {/if}
                    {#if group.text}
                      <Button
                        variant="ghost"
                        size="sm"
                        icon={copied === group.key ? 'check' : 'copy'}
                        title={copied === group.key
                          ? 'copied'
                          : 'copy this reply'}
                        label={copied === group.key ? 'copied' : 'copy'}
                        onclick={() => copy(group.key, group.text)}
                      />
                    {/if}
                  </span>
                {/if}
              </p>
            {:else if group.kind === 'note'}
              {@const text = group.text.trim()}
              {#if group.jobSummary}
                <details class="note job-note" data-block={group.key}>
                  <summary>
                    <Icon name="chevron-right" size={14} class="chev" />
                    <span>{group.jobSummary}</span>
                  </summary>
                  <p>{text}</p>
                </details>
              {:else if group.title || folds(text)}
                <details class="note" data-block={group.key}>
                  <summary>
                    <Icon name="chevron-right" size={14} class="chev" />
                    <span>{group.title ?? firstSentence(text)}</span>
                  </summary>
                  <p>{text}</p>
                </details>
              {:else}
                <p class="note" data-block={group.key}>{text}</p>
              {/if}
            {:else if group.kind === 'failure'}
              {@const open = unfolded === group.key}
              <button
                class="failure"
                class:open
                data-block={group.key}
                aria-expanded={open}
                title={open ? undefined : group.detail}
                onclick={() => (unfolded = open ? null : group.key)}
              >
                <span class="kaomoji">(｡•︿•｡)</span>
                <span class="why">
                  this turn failed: {group.text}{#if open && group.detail !== group.text}<code>
                      {group.detail}
                    </code>{/if}
                </span>
              </button>
            {:else if group.kind === 'compaction'}
              <p class="note" data-block={group.key}>
                {'(>_<)'} earlier context was compacted here
              </p>
            {/if}
          </div>
        {/each}
      </div>

      {#if ownFace || working.length}
        <p
          class="live"
          class:settling={!running && !working.length}
          class:compacting={!!compactionLabel}
        >
          {#if ownFace}<LiveFace
              session={view}
              label={!compactionLabel}
            />{#if compactionLabel}<span class="activity">
                {compactionLabel}
              </span>{:else if !transcript.streaming && activity}<span
                class="activity"
              >
                {activity}
              </span>{/if}{:else if !running}<LiveFace
              session={working[0]}
            />{/if}{#if working.length}<button
              class="agents-working"
              title={working
                .map((agent) => agent.name || 'untitled session')
                .join('\n')}
              onclick={openAgents}
            >
              {running ? '' : 'waiting on '}{working.length}
              {working.length === 1 ? 'agent' : 'agents'}{running
                ? ' working'
                : ''}
            </button>{/if}
        </p>
      {/if}
    </div>
  </div>

  <div class="dock" bind:offsetHeight={dockHeight}>
    {#if settled && !pinned && (farFromBottom || unseen)}
      <button class="latest" onclick={latest}>
        <Icon name="arrow-down" />
        {unseen ? 'see new messages' : 'back to latest'}
      </button>
    {/if}
    {@render handle?.()}
    {#if answer}
      <section class="answer" class:failed={answer.failed} aria-live="polite">
        <header>
          <span>{answer.name}</span><Button
            variant="ghost"
            size="sm"
            icon="x"
            label="dismiss side question answer"
            onclick={() => (answer = null)}
          />
        </header>
        <pre class="nowheel holds-wheel">{answer.text}</pre>
      </section>
    {/if}
    {#if inline}
      {#if artifact}
        <section class="inline-artifact" aria-label="artifact">
          <header>
            <span title={artifact.title}>{artifact.title}</span>
            <ArtifactTab {artifact} />
            <Button
              variant="ghost"
              size="sm"
              onclick={() => (artifact = null)}
              aria-label="close the artifact"
            >
              close
            </Button>
          </header>
          {#key artifact.id}
            {#await artifactView() then ArtifactView}<ArtifactView
                artifactId={artifact.id}
                {sessionId}
                latest={artifact.version}
                inline
              />{/await}
          {/key}
        </section>
      {/if}
      {#if displayed}
        <section class="inline-terminal" aria-label="display">
          <header>
            <span title={displayed.title}>{displayed.title}</span>
            <Button
              variant="ghost"
              size="sm"
              onclick={() => (displayed = null)}
              aria-label="close the display"
            >
              close
            </Button>
          </header>
          {#key `${displayed.entryId}:${displayed.index}`}
            {#await displayView() then DisplayView}<DisplayView
                {sessionId}
                entryId={displayed.entryId}
                index={displayed.index}
                title={displayed.title}
                description={displayed.description}
                detail={displayed.detail}
                toolbar
              />{/await}
          {/key}
        </section>
      {/if}
      {#if commandPanel}
        <section class="inline-terminal" aria-label="Shell command">
          <header>
            <span>shell command output</span><Button
              variant="ghost"
              size="sm"
              onclick={() => (commandPanel = null)}
              aria-label="Close command output"
            >
              close
            </Button>
          </header>
          {#key commandPanel}{#await shellCommandView() then ShellCommandView}<ShellCommandView
                {sessionId}
                commandId={commandPanel}
              />{/await}{/key}
        </section>
      {/if}
      {#if terminal}
        <section class="inline-terminal" aria-label="terminal">
          <header>
            <span title={terminal.command}>
              {terminal.command
                ? headline(terminal.command, terminal.kind)
                : 'terminal'}
            </span>
            <Button
              variant="ghost"
              size="sm"
              onclick={() => (terminal = null)}
              aria-label="close the terminal"
            >
              close
            </Button>
          </header>
          {#key terminal.job}
            {#await terminalView() then TerminalView}<TerminalView
                {sessionId}
                jobId={terminal.job}
                onjob={(found) =>
                  terminal &&
                  ((terminal.command = found.command),
                  (terminal.kind = found.kind))}
              />{/await}
          {/key}
        </section>
      {/if}
    {/if}
    {#if session?.moved}
      {@const moved = session.moved}
      <section class="moved" aria-label="moved session">
        <p>
          <span class="arrow" aria-hidden="true">↗</span> moved to {moved.host} ·
          <span class="where">{homePath(movedPath(moved.workspace))}</span>
        </p>
        <p class="faint">
          {#if homeOf(moved.host) !== undefined}
            <Button size="sm" onclick={() => openMoved(homeOf(moved.host)!)}>
              open it there
            </Button>
          {:else}
            open it there: <code>albedo web</code> on {moved.host}{movedHome
              ? ` (albedo home ${movedHome})`
              : ''}
          {/if}
        </p>
      </section>
    {:else if pendingHost && (!question || question.hidden)}
      <section class="moving" role="status">
        <span>
          moving to {pendingHost} · checklist pending
          <span class="faint">· this copy stays live here</span>
        </span>
        <Button variant="ghost" size="sm" onclick={reviewChecklist}>
          review
        </Button>
      </section>
    {:else if move?.queued}
      <section class="moving" role="status">
        <span>moves to {move.to.name} after this turn</span>
        <Button variant="ghost" size="sm" onclick={closeQuestion}>
          cancel
        </Button>
      </section>
    {:else if question?.hidden}
      <section class="moving" role="status">
        <span>moving to {question.host} · {question.progress}</span>
        <Button
          variant="ghost"
          size="sm"
          onclick={() => question && (question.hidden = false)}
        >
          show
        </Button>
      </section>
    {/if}
    <SideQuestion questions={sideQuestions} onopen={openContinued} />
    <QuestionDock questions={userQuestions} />
    <QueuePanel {sessionId} {transcript} />
    {#if transcript.quickReplyFeedback}
      <p role="status">{transcript.quickReplyFeedback}</p>
    {/if}
    {#if (inline || layout.coarse) && lastQuestion}
      {@const answerId = lastQuestion}
      <div class="quick" role="group" aria-label="quick answers">
        <button
          disabled={checkingReply}
          onclick={() => void sendQuick('yes', answerId)}
        >
          yes
        </button>
        <button
          disabled={checkingReply}
          onclick={() => void sendQuick('no', answerId)}
        >
          no
        </button>
      </div>
    {/if}
    {#if session && available && !session.moved && !rests}
      <PlaceLine {session} {running} onpick={moveToComputer} />
    {/if}
    {#key composerDraft}
      <Composer
        remote={!!session?.location?.host}
        tools={full ? tools : inline ? phoneLine : chips}
        {glance}
        {rests}
        draft={composerDraft}
        onsend={send}
        onsaveedit={transcript.editing
          ? (text, images, files) =>
              void transcript.saveEdit(text, images, files)
          : undefined}
        editPending={transcript.editPending}
        onedit={editLatest}
        oncanceledit={() => transcript.cancelEdit()}
        busy={running}
        commands={offered}
        locked={!available
          ? 'machine unavailable'
          : session?.moved
            ? `this session moved to ${session.moved.host}; new messages go to it there`
            : ''}
        oncommands={loadCommands}
        oncommand={command}
        onshell={shell}
        compact={inline}
        onpopout={inline || popped || transcript.editing ? undefined : popout}
        onstop={stop}
        attached={going.length}
        placeholder={going.length
          ? 'add a message, or just send the notes…'
          : session?.assistant_name
            ? `message ${session.assistant_name}…`
            : undefined}
      />
    {/key}
  </div>
  {#if inline && shown}
    {@const open = shown}
    <section class="review-sheet" aria-label="changes">
      <header>
        <span>changes</span>
        <Button
          variant="ghost"
          size="sm"
          onclick={closeSheet}
          aria-label="close the changes"
        >
          close
        </Button>
      </header>
      {#await diffClient() then DiffClient}
        <DiffClient
          {sessionId}
          workspace={session?.workspace ?? ''}
          turn={{ turnId: open.turnId, from: open.from }}
          scope={open.scope}
          onscope={(scope) => (shown = { ...open, scope })}
          jump={open.jump}
          keyOf={(path, change) => `${windowId}#${path}#${change}`}
        />
      {/await}
    </section>
  {/if}
</div>

{#if available && move && question && !asksToDisarm}
  {#if !question.hidden && !move.queued}
    {#await moveDialog() then MoveDialog}<MoveDialog
        {move}
        {running}
        from={sessions.mesh.label(machine)}
        onopen={homeOf(move.to.id) === undefined
          ? undefined
          : () => openMoved(homeOf(move!.to.id)!)}
        onclose={closeQuestion}
      />{/await}
  {/if}
{:else if available && question}
  {#await cdDialog() then CdDialog}<CdDialog
      {question}
      picked={!!move}
      onclose={closeQuestion}
      onno={answerNo}
    />{/await}
{/if}

{#if available && held}
  {#await termsDialog() then TermsDialog}<TermsDialog
      terms={held.terms}
      title="first message"
      back="edit"
      proceed="send"
      once
      onback={editHeld}
      onproceed={sendHeld}
    />{/await}
{/if}

{#snippet words(text: string)}
  {#each pieces(text) as piece, index (index)}{#if piece.kind === 'quote'}<blockquote>
        {piece.text}
      </blockquote>{:else if piece.kind === 'code'}<pre>{piece.text}</pre>{:else}<p>
        {piece.text}
      </p>{/if}{/each}
{/snippet}
{#snippet sent(at: number)}
  <time
    class="stamp"
    datetime={new Date(at).toISOString()}
    title={fullStamp(at)}
  >
    {stamp(at)}
  </time>
{/snippet}
{#snippet runLine()}
  {#if session}
    <ContextChip
      {session}
      usage={transcript.usage}
      entries={transcript.entries}
    />
    <ModelPicker {session} />
  {/if}
{/snippet}

{#snippet phoneLine()}
  {@render runLine()}
  <ExportButton {sessionId} />
{/snippet}

{#snippet tools()}
  {@render runLine()}
  <ArtifactsButton
    {sessionId}
    busy={running}
    up
    onopen={(found) =>
      openArtifact({
        id: found.id,
        version: found.version,
        title: found.title,
      })}
  />
  <BrowsersButton
    {sessionId}
    up
    onopen={({ browserId, targetId }) =>
      onopen?.({ kind: 'browser', browserId, targetId })}
  />
  <EditorServersButton
    {sessionId}
    acp={session?.acp !== undefined}
    busy={running}
    up
  />
  <ExportButton {sessionId} start />
  <JobsButton {sessionId} up onopen={(job) => onopen?.({ kind: 'job', job })} />
  <Button
    variant="ghost"
    size="sm"
    icon="terminal"
    label="open a terminal"
    title="open a terminal{session ? ` in ${session.workspace}` : ''}"
    onclick={() => onopen?.({ kind: 'terminal' })}
  />
{/snippet}

<style>
  .extensions-page {
    position: absolute;
    inset: 0;
    z-index: 40;
    display: flex;
    flex-direction: column;
    background: var(--surface);
  }
  /* The back glyph's ink meets the page's 12px edge, its word stands 8px
     from it and the title 16px on. */
  .extensions-page header {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    padding: var(--space-5);
  }
  .extensions-page header > :global(.btn:first-child) {
    margin-inline-start: calc(-1 * var(--inset) - 5.1px);
  }
  .extensions-page header > :global(.btn:first-child > .icon) {
    margin-inline-end: -3.68px;
  }
  .extensions-page h1 {
    margin: 0;
    font-size: var(--type-xl);
    font-weight: var(--weight-strong);
  }
  .agents-page {
    padding-top: env(safe-area-inset-top);
    padding-bottom: env(safe-area-inset-bottom);
  }

  .chat {
    position: relative;
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
  }
  /* The drop zone: the chat veiled, ringed in the accent. */
  .file-drop {
    position: absolute;
    z-index: 30;
    inset: var(--space-4);
    display: flex;
    align-items: center;
    justify-content: center;
    flex-direction: column;
    gap: var(--space-3);
    padding: 18px;
    color: var(--accent);
    font-weight: var(--weight-medium);
    text-align: center;
    background: color-mix(in oklab, var(--surface) 88%, transparent);
    border-radius: var(--r-xl);
    box-shadow: inset 0 0 0 2px var(--accent);
    opacity: 0;
    visibility: hidden;
    pointer-events: none;
  }
  .file-drop span {
    font-size: calc(var(--type-xl) * var(--canvas-scale));
  }
  .file-drop small {
    color: var(--muted);
    font-weight: var(--weight-regular);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .chat:global(.file-dragging) .file-drop {
    opacity: 1;
    visibility: visible;
  }
  /* On a phone the chat is the whole screen, and the room at the sides is
     given back to the text. The thread ends clear of the floating composer
     and handle. */
  .inline .thread {
    gap: var(--space-5);
    padding: 14px var(--space-6) calc(var(--dock, 0px) + 16px);
  }
  /* Nothing floats over the top of the full-screen chat; the thread starts near it. */
  .full .thread {
    padding-top: 28px;
  }
  .full.inline .latest {
    margin-bottom: 10px;
  }
  /* The phone's chat says which session it is and leads back to the list. */
  .bar {
    position: relative;
    z-index: 10;
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-3);
    height: 46px;
    padding: 0 var(--space-6);
    box-shadow: 0 1px 0 var(--line);
  }
  /* The bar's glyphs keep the thread's 16px inset by their ink: the back
     chevron's ink starts 5.1px into its 16px icon, the menu's dots end 3px
     before theirs, and each button pads its icon by half its spare height. */
  .bar > :global(.back) {
    margin-inline-start: calc(8px - var(--h-md) / 2 - 5.1px);
  }
  .bar:not(:has(.top-tools > *)) > :global(.menu) {
    margin-inline-end: calc(8px - var(--h-sm) / 2 - 3px);
  }
  .bar h1 {
    flex: 1;
    min-width: 0;
    margin: 0;
    overflow: hidden;
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  /* The title stands 16px from the back chevron's ink. */
  .bar > h1:not(:first-child) {
    margin-inline-start: calc(12.4px - var(--h-md) / 2);
  }
  .top-tools {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-2);
  }
  .top-tools:not(:has(> *)) {
    display: none;
  }
  .inline .dock {
    position: absolute;
    right: 0;
    bottom: 0;
    left: 0;
    padding: 0 10px calc(8px * (1 - var(--keyboard, 0)));
  }
  /* A band of the chat's ground under the handle and the composer, so the
     thread fades out behind them instead of showing between them. */
  .inline:not(.full) .dock {
    background: linear-gradient(transparent, var(--surface) 16px);
  }
  /* The yes and no a question invites, on the side your own messages take,
     in their bubble's tone: the reply as it would read once sent. They step
     aside while you type one of your own. */
  .quick {
    display: flex;
    justify-content: flex-end;
    gap: var(--space-4);
    padding: var(--space-3) var(--space-1) var(--space-4);
  }
  .quick button {
    min-width: 72px;
    height: var(--h-lg);
    padding: 0 20px;
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-xl) * var(--ui-scale));
    background: var(--tint);
    border: 0;
    border-radius: var(--r-full);
    box-shadow: var(--rise);
    cursor: pointer;
    transition: transform var(--dur-quick) var(--ease-out);
  }
  .quick button:active:not(:disabled) {
    transform: var(--press);
  }
  .quick button:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }
  .dock:has(:global(.composer:focus-within)) .quick {
    display: none;
  }
  /* Floats over the end of the thread while it is scrolled up, in the
     composer's tone; on a phone, above the drawer's handle. */
  .latest {
    position: absolute;
    bottom: 100%;
    margin-bottom: var(--space-4);
    left: 50%;
    z-index: 2;
    display: flex;
    align-items: center;
    /* The arrow's ink sits 3.5px inside its icon: 12px of ink inset on
       both ends, 8px from the arrow to the words. */
    gap: 4.5px;
    height: var(--h-md);
    padding: 0 12px 0 8.5px;
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
    white-space: nowrap;
    background: var(--raised);
    border: 0;
    border-radius: var(--r-full);
    box-shadow: var(--float);
    cursor: pointer;
    transform: translateX(-50%);
  }
  .latest:hover {
    background: color-mix(in oklab, var(--raised), var(--text) 4%);
  }
  /* Until the first page is in and scrolled to its end, the thread stays
     unseen and the skeleton holds its place, so it never shows its top and
     then jumps. */
  .thread.waiting {
    visibility: hidden;
  }
  /* Rows lay out as the thread's own children did, so a row measures what
     its block draws. */
  .rows,
  .row {
    display: flex;
    flex-direction: column;
  }
  .rows {
    gap: inherit;
  }
  .new {
    margin-block: var(--space-4) var(--space-6);
  }
  .skeleton {
    position: absolute;
    inset: 0;
    display: flex;
    flex-direction: column;
    justify-content: flex-end;
    gap: var(--space-5);
    max-width: 720px;
    margin: 0 auto;
    padding: 20px var(--space-7) var(--space-7);
    overflow: hidden;
    pointer-events: none;
  }
  .inline .skeleton {
    padding: 12px var(--space-6) calc(var(--dock, 0px) + 32px);
  }
  .skeleton > * {
    flex: none;
    border-radius: var(--r-md);
    background: var(--field);
    animation: pulse 1.6s ease-in-out infinite;
  }
  .skeleton .work {
    width: 58%;
    height: 14px;
    margin: 4px 0;
  }
  .skeleton .bubble-shape {
    align-self: flex-end;
    width: 64%;
    height: 72px;
    border-radius: 18px 18px 6px 18px;
    background: var(--tint);
  }
  .skeleton .line {
    height: 14px;
    margin: 0;
  }
  .skeleton .line + .line {
    margin-top: -2px;
  }
  .skeleton .end {
    width: 30%;
    height: 12px;
  }
  @keyframes pulse {
    50% {
      opacity: 0.55;
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .skeleton > * {
      animation: none;
    }
  }
  /* The virtual list keeps the place of rows that resize above the view;
     the browser's scroll anchoring would move it a second time. */
  .scroller {
    position: relative;
    isolation: isolate;
    flex: 1;
    min-height: 0;
    overflow-y: auto;
    overflow-anchor: none;
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  /* A floating scrollbar fades in and out on every streamed line, a dozen
     frames a second; following the end, there is nothing to show. */
  .scroller.following {
    scrollbar-width: none;
  }
  /* The window clips what falls outside it, so the ring sits inside. */
  .scroller:focus-visible {
    outline-offset: -2px;
  }
  /* The chat's reading size; what the thread holds sizes from it. */
  .thread {
    display: flex;
    flex-direction: column;
    gap: var(--space-6);
    max-width: 720px;
    margin: 0 auto;
    padding: 20px var(--space-7) var(--space-7);
    font-size: calc(var(--type-xl) * var(--canvas-scale));
    line-height: 1.6;
  }
  .quiet {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    text-align: center;
  }
  .error {
    color: var(--danger);
  }
  .user {
    display: flex;
    flex-direction: column;
    align-items: flex-end;
    gap: var(--space-2);
    margin-top: var(--space-3);
  }
  .plate {
    display: inline-flex;
    align-items: center;
    gap: var(--space-2);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-weight: var(--weight-strong);
  }
  .plate .meta {
    font-weight: var(--weight-regular);
  }
  .user-foot {
    display: inline-flex;
    align-items: center;
    gap: var(--space-3);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .user-foot .skill {
    color: var(--muted);
    white-space: nowrap;
  }
  .stamp {
    color: var(--muted);
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .you {
    color: var(--you);
  }
  .plate .other-agent {
    color: var(--peer);
  }
  .user.incoming {
    align-items: flex-start;
  }
  .user.incoming .attached-files,
  .user.incoming .pictures {
    justify-content: flex-start;
  }
  .user.incoming .bubble {
    border-radius: 18px 18px 18px 6px;
  }
  .user.subagent {
    --bubble-accent: var(--subagent);
  }
  .user.subagent .bubble {
    background: color-mix(in oklab, var(--field), var(--subagent) 14%);
  }
  .user.other-agent {
    --bubble-accent: var(--peer);
  }
  .user.other-agent .bubble {
    background: color-mix(in oklab, var(--field), var(--peer) 14%);
  }
  .agent {
    display: block;
    margin-bottom: 2px;
    color: var(--agent);
  }
  /* The turn's foot: the face, what changed, when, and its actions. */
  .end {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
    min-height: 24px;
    margin: -4px 0 4px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .end .face {
    color: var(--agent);
    font-size: calc(var(--type-lg) * var(--canvas-scale));
  }
  .review {
    display: inline-flex;
    align-items: center;
    gap: var(--space-2);
    height: 22px;
    padding: 0 var(--space-4);
    color: var(--text);
    font: inherit;
    font-variant-numeric: tabular-nums;
    background: var(--field);
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  .review:hover,
  .review[aria-expanded='true'] {
    background: color-mix(in oklab, var(--field), var(--text) 6%);
  }
  .review .added {
    color: var(--success);
  }
  .review .removed {
    color: var(--danger);
  }
  /* The actions are one group: its buttons abut, so their glyphs stand
     12px apart, and the group keeps 16px from the words. They show while the
     foot is pointed at or focused. */
  .end .actions {
    display: inline-flex;
    align-self: center;
    margin-inline-start: 2px;
    opacity: 0;
    transition: opacity var(--dur-quick) ease;
  }
  .end:is(.hot, :hover, :focus-within) .actions {
    opacity: 1;
  }
  @media (hover: none) {
    .end .actions {
      opacity: 1;
    }
  }
  /* The phone's diff client covers the whole chat, its header and composer too. */
  .review-sheet {
    position: absolute;
    inset: 0;
    z-index: 11;
    display: flex;
    flex-direction: column;
    padding: env(safe-area-inset-top) env(safe-area-inset-right)
      env(safe-area-inset-bottom) env(safe-area-inset-left);
    background: var(--surface);
  }
  .review-sheet header {
    display: flex;
    flex: none;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 10px 10px 10px 16px;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--canvas-scale));
  }
  .review-sheet header span {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .inline-terminal,
  .inline-artifact {
    display: flex;
    flex-direction: column;
    height: min(45vh, 360px);
    margin: 0 0 var(--space-4);
    overflow: hidden;
    background: var(--well);
    border-radius: var(--r-lg);
    box-shadow: var(--sunk);
  }
  /* An artifact takes the height of its page, up to most of the screen. */
  .inline-artifact {
    height: auto;
    max-height: 70vh;
  }
  .inline-terminal header,
  .inline-artifact header {
    display: flex;
    flex: none;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-4);
    height: 34px;
    padding: 0 var(--space-2) 0 var(--space-5);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    box-shadow: 0 1px 0 var(--line);
  }
  .inline-artifact header > span {
    flex: 1;
  }
  .inline-terminal header span,
  .inline-artifact header span {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .inline-terminal header span {
    font-family: var(--mono);
  }
  .bubble {
    max-width: min(80%, 60ch);
    padding: 8px 14px;
    white-space: pre-wrap;
    overflow-wrap: anywhere;
    background: var(--tint);
    border-radius: 18px 18px 6px 18px;
  }
  .bubble > * {
    margin: 0;
  }
  .bubble > * + * {
    margin-top: 8px;
  }
  .bubble blockquote {
    padding-left: 10px;
    color: var(--muted);
    border-left: 2px solid
      color-mix(in oklab, var(--bubble-accent, var(--accent)) 45%, transparent);
  }
  .bubble pre {
    overflow-x: auto;
    font-family: var(--mono);
    font-size: 0.85em;
    white-space: pre;
  }
  .bubble.unseen,
  .pictures.unseen,
  .clips.unseen,
  .attached-files.unseen {
    opacity: 0.6;
  }
  .attached-files {
    display: flex;
    flex-wrap: wrap;
    justify-content: flex-end;
    gap: var(--space-3);
    max-width: 85%;
    margin: 0;
    padding: 0;
    list-style: none;
  }
  /* Each file is an attachment: a lifted chip with its kind and size. */
  .attached-files li {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    min-width: 0;
    max-width: 240px;
    height: 44px;
    padding: 4px var(--space-5) 4px 4px;
    line-height: 1.3;
    background: var(--raised);
    border-radius: var(--r-md);
    box-shadow: var(--rise);
  }
  .attached-files .thumb {
    display: grid;
    flex: none;
    place-items: center;
    width: 36px;
    height: 36px;
    color: var(--muted);
    background: var(--field);
    border-radius: var(--r-sm);
  }
  .attached-files .thumb :global(.icon) {
    --icon: 18px;
  }
  .attached-files .body {
    display: grid;
    min-width: 0;
  }
  .attachment-name {
    display: flex;
    min-width: 0;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-weight: var(--weight-medium);
  }
  .attachment-name > :first-child {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .attachment-name > :last-child {
    flex: none;
  }
  .attachment-size {
    flex: none;
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
  }
  .pictures {
    display: flex;
    flex-wrap: wrap;
    justify-content: flex-end;
    gap: 6px;
    max-width: 85%;
  }
  .pictures a {
    display: block;
    line-height: 0;
  }
  .pictures img {
    width: auto;
    max-width: 220px;
    height: auto;
    max-height: 160px;
    object-fit: cover;
    border-radius: var(--r-lg);
  }
  .failed .bubble {
    box-shadow: inset 0 0 0 1.5px var(--danger);
  }
  .problem {
    display: inline-flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: flex-end;
    gap: var(--space-3);
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .note {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    white-space: pre-wrap;
    overflow-wrap: anywhere;
  }
  details.note {
    white-space: normal;
  }
  details.job-note {
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
  }
  /* A folded note is a folded line like a trace's: the same chevron, the
     same 8px from its ink to the words, the same size and wash, so every
     folded row's words start in one column. */
  details.note summary {
    display: flex;
    align-items: baseline;
    gap: var(--space-4);
    width: fit-content;
    max-width: calc(100% + 12px);
    margin-inline: -6px;
    padding: 3px 6px;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    line-height: 1.45;
    list-style: none;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  details.note summary::-webkit-details-marker {
    display: none;
  }
  details.note summary:hover {
    color: var(--text);
    background: var(--hover);
  }
  details.note summary > span {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  details.note :global(.chev) {
    align-self: center;
    margin-inline-end: -4.27px;
    translate: 0 0.075em;
    transition:
      transform var(--dur-base) var(--ease-out),
      margin var(--dur-base) var(--ease-out);
  }
  details.note[open] > summary :global(.chev) {
    margin-inline-end: -2.64px;
    transform: rotate(90deg);
  }
  .mail summary b {
    color: var(--subagent);
    font-weight: var(--weight-strong);
  }
  .mail .bubble {
    color: var(--text);
    font-size: calc(var(--type-xl) * var(--canvas-scale));
  }
  details.note > p {
    max-height: 40vh;
    margin: var(--space-2) 0 0 calc(14px - 2.64px + var(--space-4));
    overflow: auto;
    color: var(--muted);
    white-space: pre-wrap;
  }
  .failure {
    display: flex;
    gap: 8px;
    align-items: baseline;
    min-width: 0;
    margin: -4px 0 4px;
    padding: 0;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    text-align: left;
    background: none;
    border: 0;
    cursor: pointer;
  }
  .failure .kaomoji {
    flex: none;
    color: var(--danger);
  }
  .failure .why {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .failure.open .why {
    white-space: pre-wrap;
    overflow-wrap: anywhere;
  }
  .failure code {
    display: block;
    margin-top: 4px;
    color: var(--faint);
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
  }
  .live {
    display: flex;
    gap: 8px;
    min-width: 0;
    margin: 0;
    font-size: calc(var(--type-md) * var(--canvas-scale));
  }
  .live.settling {
    visibility: hidden;
  }
  .live.compacting {
    flex-wrap: wrap;
  }
  .live.compacting .activity {
    flex: 1 1 100%;
    overflow: visible;
    overflow-wrap: anywhere;
    white-space: normal;
  }
  .agents-working {
    flex: none;
    padding: 0;
    color: var(--accent);
    font: inherit;
    white-space: nowrap;
    background: none;
    border: 0;
    cursor: pointer;
  }
  .agents-working:hover {
    text-decoration: underline;
  }
  .activity {
    min-width: 0;
    overflow: hidden;
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  /* Notices above the composer, as a neutral alert. */
  .moved,
  .moving {
    margin-bottom: var(--space-4);
    padding: 10px 12px;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    background: var(--field);
    border-radius: var(--r-lg);
  }
  .moved p {
    margin: 0;
    overflow-wrap: anywhere;
  }
  .moved .arrow {
    color: var(--accent);
  }
  .moved .where,
  .moved code {
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .moved .faint {
    margin-top: 2px;
    color: var(--faint);
  }
  .moving {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    padding-block: 4px;
    color: var(--muted);
  }
  .moving > span {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .moving .faint {
    color: var(--faint);
  }
  .answer {
    margin-bottom: var(--space-4);
    padding: 4px 4px 10px 12px;
    background: var(--field);
    border-radius: var(--r-lg);
  }
  .answer header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .answer pre {
    max-height: 220px;
    margin: 2px 8px 0 0;
    overflow: auto;
    overscroll-behavior: contain;
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    white-space: pre-wrap;
    overflow-wrap: anywhere;
  }
  .answer.failed pre {
    color: var(--danger);
  }
  .dock {
    position: relative;
    display: flex;
    flex-direction: column;
    flex: none;
    width: 100%;
    max-width: 720px;
    margin: 0 auto;
    padding: 0 var(--space-5) var(--space-5);
  }
</style>
