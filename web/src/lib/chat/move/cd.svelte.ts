import {
  browse,
  finishMove,
  preflightMove,
  readMove,
  startMove,
  uuidv7,
  type GitHandoff,
  type Move,
  type MoveBinding,
  type TransferPreflight,
  type TransferRunsThere,
} from '../../api';
import { sessionTarget } from '../../api/transport';
import { bareHost, splitHost } from '../folderQuery';

// The one question a /cd to another host's folder asks (see
// cli/internal/tui/screens/pickers/folder/transfer): yes moves the whole session to that
// host's daemon, no moves only its kernel there, as /cd always did. Once
// the target is live the move waits in its checklist: every binding still
// armed here is listed, and finishing disarms them all; later leaves this
// copy live until /cd or the chat's banner opens the checklist again.

export const QUESTION =
  "Copy memory and move the agent to this machine's daemon?";
export const NOTE =
  "No runs only the model's python kernel remotely while its agent loop stays on this machine.";

const POLL_MS = 500;

/** A target's refusal of what this daemon sends, read for a person as the terminal reads it (robot-docs/workspaces.md, "Moves between versions"); empty for other codes, whose detail says it already. */
export function refusal(code: string | null | undefined, host: string): string {
  switch (code) {
    case 'transfer_target_older':
      return `The target daemon is older than this one and can't accept this session. Update albedo on ${host}.`;
    case 'transfer_unsupported':
      return `The daemon on ${host} can't carry this session's data. It may be older than this one, or one of its extensions failed to load there.`;
    case 'transfer_extension_unavailable':
      return `An extension this session uses isn't available on ${host}: it failed to load there.`;
  }
  return '';
}

export type Phase =
  'asking' | 'moving' | 'checklist' | 'finishing' | 'moved' | 'failed';

export class CdQuestion {
  checkpoint = $state.raw<GitHandoff | null>(null);
  target = $state('');
  preflight = $state<TransferPreflight | null>(null);
  /** Why the move failed, or why the preflight could not say. */
  failure = $state('');
  phase = $state<Phase>('asking');
  move = $state<Move | null>(null);
  /** The highlight; `touched` keeps it where a key put it before the preflight answered. */
  yes = $state(false);
  /** A profile line under yes holding the highlight, counted from 1 through every pick's lines; 0 when yes or no holds it. */
  option = $state(0);
  touched = false;
  /** The target profile picked for each session that needs one, sent with the move. */
  profiles = $state<Record<string, string>>({});
  /** Finishes without asking when nothing here still fires for the session. */
  #settles: boolean;
  /** Settles once the preflight answered or failed. */
  readonly checked: Promise<void>;
  /** Put away while the daemon goes on moving; the chat shows a status line instead. */
  hidden = $state(false);
  readonly #source: ReturnType<typeof sessionTarget>;
  readonly #alias: string;
  #transferId = '';
  #controller = new AbortController();

  /** With `transferId`, opens the checklist of a move already waiting on it instead of asking. */
  constructor(
    readonly sessionId: string,
    target: string,
    transferId?: string,
    /** What to call a target picked by name, and whether an empty checklist needs a person. */
    { name = '', settles = false } = {},
  ) {
    this.#settles = settles;
    this.#source = sessionTarget(sessionId);
    this.target = target;
    this.#alias = name || this.destination[0] || target;
    if (!transferId) {
      this.checked = this.#check();
      return;
    }
    this.checked = Promise.resolve();
    this.#transferId = transferId;
    this.phase = 'checklist';
    void this.#poll();
  }

  /** The source daemon resolves a paired alias to its full machine id. */
  get peerId(): string {
    const host = this.preflight?.target_daemon.host ?? '';
    return /^[0-9a-f]{64}$/.test(host) ? host : '';
  }

  get meshOnly(): boolean {
    return this.target.startsWith('iroh://');
  }

  get destination(): [string, string] {
    if (this.meshOnly) {
      const [host, ...parts] = this.target.slice('iroh://'.length).split('/');
      return [host, '/' + parts.join('/')];
    }
    const [host, path] = splitHost(this.target);
    return [bareHost(host ?? ''), path];
  }

  get host(): string {
    if (this.meshOnly || this.peerId) {
      return /^[0-9a-f]{64}$/.test(this.#alias)
        ? this.#alias.slice(0, 12)
        : this.#alias;
    }
    return this.preflight?.target_daemon.host || this.#alias;
  }

  /** Where the picked computer opens the session, and the checkpoint already waiting there. */
  land(cwd: string, checkpoint = this.checkpoint) {
    this.checkpoint = checkpoint;
    this.target = `iroh://${this.destination[0]}${cwd}`;
  }

  /** A checkpoint only prepares the folder. The move still needs confirmation. */
  reviewCheckpoint(checkpoint = this.checkpoint) {
    if (!checkpoint || this.#controller.signal.aborted) return;
    this.checkpoint = checkpoint;
    this.target = `iroh://${checkpoint.target}${checkpoint.cwd}`;
    this.touched = false;
    this.yes = false;
    this.option = 0;
    void this.recheck();
  }

  /** Asks the target again, such as once the turn that kept it from answering ends. */
  recheck(): Promise<void> {
    this.preflight = null;
    this.failure = '';
    return this.#check();
  }

  /** A turn is all that keeps the session here, so the target has not been asked yet. */
  get busy(): boolean {
    return this.preflight?.code === 'session_busy';
  }

  get checking(): boolean {
    return !this.preflight && !this.failure && this.phase === 'asking';
  }

  get canMove(): boolean {
    return !!this.preflight?.available;
  }

  /** The moving sessions that run on the target only on another of its profiles, each to pick one for. */
  get picks(): TransferRunsThere[] {
    if (!this.canMove) return [];
    return this.preflight!.runs_there.filter(
      (r) => !r.ok && r.alternatives.length > 0,
    );
  }

  /** Why moving sessions the target can't run yet have to wait there, or '' when none do. */
  get waiting(): string {
    if (!this.canMove) return '';
    const reasons = new Set(
      this.preflight!.runs_there.filter(
        (r) => !r.ok && !r.alternatives.length,
      ).map((r) => r.reason),
    );
    if (!reasons.size) return '';
    return `${[...reasons].join('; ')}. Sign in there or choose another model with /model after the move.`;
  }

  /** Every pick's profile lines, in the order the box shows them. */
  get options(): { session: string; profile: string }[] {
    return this.picks.flatMap((r) =>
      r.alternatives.map((profile) => ({ session: r.session_id, profile })),
    );
  }

  /** Why yes cannot be chosen, once that is known. */
  get unavailable(): string {
    const reason = this.preflight?.reason;
    const read = refusal(this.preflight?.code, this.host);
    if (reason && read) return read;
    // The daemon's reason starts with the blocking session's own.
    const blocking = this.preflight?.runs_there.find(
      (r) => !r.ok && !r.alternatives.length && reason?.startsWith(r.reason!),
    );
    if (reason && blocking && blocking.session_id !== this.#source.id)
      return `${blocking.name}: ${reason}`;
    return (
      reason || this.failure || `no albedo daemon answered on ${this.host}`
    );
  }

  /** The daemon's own words under `unavailable` or `failure` when those are a reading of them: what the target lacks. */
  get words(): string {
    const p = this.preflight;
    if (this.phase === 'asking' && p && refusal(p.code, this.host))
      return p.reason ?? '';
    const error = this.move?.error;
    if (this.phase === 'failed' && error && refusal(error.code, this.host))
      return error.detail;
    return '';
  }

  /** What yes moves: the sessions and where they land. */
  get facts(): string {
    const p = this.preflight!;
    const count = Math.max(1, p.sessions.length);
    const sessions = `${count} ${count === 1 ? 'session' : 'sessions'}`;
    const home = p.target_daemon.home ? ` (${p.target_daemon.home})` : '';
    return `${sessions} with memory and work items move to ${this.host}'s daemon${home}; this machine keeps a read-only record.`;
  }

  /** What the checklist disarms, each with its status once a finish has tried it. */
  get bindings(): MoveBinding[] {
    return this.move?.bindings ?? [];
  }

  get progress(): string {
    const m = this.move;
    let state: string = !m || m.state === 'checking' ? 'checking' : m.state;
    if (m?.state === 'copying' && m.progress.bytes_total > 0)
      state = `copying ${size(m.progress.bytes_done)} of ${size(m.progress.bytes_total)}`;
    return m?.reason ? `${state} · ${m.reason}` : state;
  }

  /** The share of the bytes copied, while the copy is under way. */
  get share(): number | null {
    const p = this.move?.progress;
    if (!p || !p.bytes_total) return null;
    return this.move!.state === 'activating'
      ? 1
      : Math.min(1, p.bytes_done / p.bytes_total);
  }

  /** Moves the highlight by delta through yes, the profile lines and no, wrapping round; it stays on no while yes is unavailable. */
  step(delta: number) {
    this.touched = true;
    if (!this.canMove) return;
    const n = this.options.length + 2;
    const at =
      ((((this.option || (this.yes ? 0 : n - 1)) + delta) % n) + n) % n;
    this.yes = at === 0;
    this.option = at > 0 && at < n - 1 ? at : 0;
  }

  /** Runs `session` there on `profile`, and leaves the highlight on that line. */
  pick(session: string, profile: string) {
    this.touched = true;
    this.profiles[session] = profile;
    this.yes = false;
    this.option =
      this.options.findIndex(
        (o) => o.session === session && o.profile === profile,
      ) + 1;
  }

  /** Starts the move, or follows it again after a failure: a failed move takes a new transfer id, a failed request asks again under the same one. */
  async begin() {
    if (!this.#transferId || this.move?.state === 'failed') {
      this.#transferId = uuidv7();
      this.move = null;
    }
    this.phase = 'moving';
    this.failure = '';
    try {
      this.#took(
        await startMove(
          this.sessionId,
          this.#transferId,
          this.target,
          this.profiles,
        ),
      );
    } catch (error) {
      this.#failed(`could not move this session: ${message(error)}`);
    }
  }

  /** Disarms every binding here and finishes the move; what failed stays listed for a retry. */
  async finish() {
    this.phase = 'finishing';
    this.failure = '';
    try {
      const move = await finishMove(this.#transferId, this.#source.machine);
      if (this.#controller.signal.aborted) return;
      this.move = move;
      this.phase = move.state === 'active' ? 'moved' : 'checklist';
      if (move.state !== 'active')
        this.failure =
          move.error?.detail ||
          move.error?.code ||
          "couldn't disarm every binding. review the checklist, then try again.";
    } catch (error) {
      if (this.#controller.signal.aborted) return;
      this.phase = 'checklist';
      this.failure = `could not finish the move: ${message(error)}`;
    }
    this.hidden = false;
  }

  /** Reads the checklist again after reading it failed. */
  reread() {
    this.failure = '';
    void this.#poll();
  }

  close() {
    this.#controller.abort();
  }

  async #check() {
    const signal = AbortSignal.any([
      this.#controller.signal,
      AbortSignal.timeout(30_000),
    ]);
    try {
      const [host, path] = splitHost(this.target);
      if (!path.startsWith('/')) {
        const listed = await browse(this.target, this.#source.machine);
        this.target = splitHost(listed.directory)[0]
          ? listed.directory
          : `${host}:${listed.directory}`;
      }
      const preflight = await preflightMove(
        this.sessionId,
        this.target,
        signal,
      );
      this.preflight = preflight;
      this.yes = preflight.available && (this.yes || !this.touched);
      this.option = 0;
      this.profiles = Object.fromEntries(
        this.picks.map((r) => [r.session_id, r.alternatives[0]]),
      );
    } catch (error) {
      if (this.#controller.signal.aborted) return;
      this.failure = `could not check ${this.host}: ${message(error)}`;
      this.yes = false;
    }
  }

  #took(move: Move) {
    if (this.#controller.signal.aborted) return;
    this.move = move;
    this.target = move.target;
    if (move.state === 'failed')
      return this.#failed(
        refusal(move.error?.code, this.host) ||
          move.error?.detail ||
          move.error?.code ||
          'the move failed',
      );
    if (move.state === 'checklist' && this.#settles && !move.bindings.length) {
      this.#settles = false;
      void this.finish();
      return;
    }
    if (move.state === 'active' || move.state === 'checklist') {
      this.phase = move.state === 'active' ? 'moved' : 'checklist';
      this.hidden = false;
      return;
    }
    setTimeout(() => this.#poll(), POLL_MS);
  }

  async #poll() {
    if (
      this.#controller.signal.aborted ||
      (this.phase !== 'moving' && this.phase !== 'checklist')
    )
      return;
    try {
      this.#took(
        await readMove(
          this.#transferId,
          this.#controller.signal,
          this.#source.machine,
        ),
      );
    } catch (error) {
      if (this.#controller.signal.aborted) return;
      if (this.phase === 'checklist')
        this.failure = `could not read the checklist: ${message(error)}`;
      else this.#failed(`could not move this session: ${message(error)}`);
    }
  }

  #failed(text: string) {
    this.phase = 'failed';
    this.hidden = false;
    this.failure = text;
  }
}

export function message(error: unknown): string {
  return String((error as Error)?.message ?? error);
}

/** A byte count as a person reads it, as the terminal writes it. */
export function size(n: number): string {
  if (n < 1024) return `${n} B`;
  let value = n / 1024;
  let suffix = 'KiB';
  for (const next of ['MiB', 'GiB', 'TiB']) {
    if (value < 1024) break;
    value /= 1024;
    suffix = next;
  }
  return `${value.toFixed(1)} ${suffix}`;
}
