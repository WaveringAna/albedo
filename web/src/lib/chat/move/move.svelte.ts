import { SvelteSet } from 'svelte/reactivity';
import {
  browse,
  gitStatus,
  prepareGitHandoff,
  uuidv7,
  type GitCopies,
  type GitStatus,
} from '../../api';
import { CdQuestion, message } from './cd.svelte';

export type Bring = 'context' | 'repo';

/** A linked computer to move to: its full id, and the home the client reads it through. */
export type Destination = { id: string; name: string; machine: string };

/**
 * A move picked from the composer: what goes along, and where it lands. It
 * fills in every field itself; `question` then drives the move as /cd's does.
 */
export class SessionMove {
  readonly question: CdQuestion;
  /** What the person picked; until they do, `bring` follows what there is to lose. */
  #picked = $state<Bring>();
  status = $state.raw<GitStatus>();
  /** Why the repository can't go. */
  refusal = $state('');
  #computer = $state.raw<GitCopies['computers'][number]>();
  /** The folder for just the context, and the new checkout for the repository. */
  folder = $state('');
  checkout = $state('');
  branch = $state('');
  readonly selected = new SvelteSet<string>();
  pushing = $state(false);
  /** Confirmed during a turn: it goes when the turn ends. */
  queued = $state(false);
  /** It went without asking, so its window follows it without telling. */
  direct = $state(false);
  failure = $state('');
  readonly read: Promise<void>;
  readonly #controller = new AbortController();

  constructor(
    readonly sessionId: string,
    readonly to: Destination,
    copies: Promise<GitCopies>,
    name: string,
  ) {
    this.question = new CdQuestion(sessionId, `iroh://${to.id}/`, undefined, {
      name: to.name,
      settles: true,
    });
    this.read = this.#read(copies, name);
  }

  get copy() {
    return this.#computer?.copy ?? null;
  }

  get reading(): boolean {
    return !this.folder && !this.failure;
  }

  get canBring(): boolean {
    return !!this.status && !!this.#computer;
  }

  get bring(): Bring {
    if (!this.canBring) return 'context';
    const s = this.status!;
    const unsaved = s.unpushed + s.dirty.length + s.untracked.length > 0;
    return this.#picked ?? (unsaved ? 'repo' : 'context');
  }

  set bring(value: Bring) {
    this.#picked = value;
  }

  /** The changed files that can go; new ones only when picked. */
  get changed(): string[] {
    return this.#sendable(this.status?.dirty);
  }

  get added(): string[] {
    return this.#sendable(this.status?.untracked);
  }

  /** Whether every field reads as something the daemon takes. */
  get ready(): boolean {
    const { canMove, busy } = this.question;
    if (this.reading || !(canMove || busy)) return false;
    if (this.bring === 'context') return this.folder.startsWith('/');
    return (
      this.checkout.startsWith('/') && /^albedo\/[^\s:]+$/.test(this.branch)
    );
  }

  /** Pushes the checkpoint when the repository goes, then starts the move. */
  async go() {
    const q = this.question;
    this.queued = false;
    this.failure = '';
    if (this.bring === 'repo') {
      if (!q.checkpoint && !(await this.#push())) return;
    } else q.land(this.folder);
    if (!this.#controller.signal.aborted) await q.begin();
  }

  /**
   * The turn it waited for ended. What nobody has agreed to is asked about:
   * files that changed meanwhile, or a profile to pick there.
   */
  async resume() {
    const q = this.question;
    const agreed = this.status?.status_id;
    if (q.busy) await q.recheck();
    if (this.bring === 'repo') await this.#review();
    // Cancelled while it looked.
    if (!this.queued) return;
    if (this.bring === 'repo' && this.status?.status_id !== agreed)
      this.failure = 'the files changed during that turn. look again.';
    else if (q.canMove && !q.picks.length && !q.waiting) return this.go();
    this.queued = false;
  }

  close() {
    this.queued = false;
    this.#controller.abort();
    this.question.close();
  }

  #sendable(paths: string[] = []): string[] {
    const kept = new Set(this.status?.kept);
    return paths.filter((path) => !kept.has(path));
  }

  async #read(copies: Promise<GitCopies>, name: string) {
    const found = copies.then(
      (found) => found.computers.find(({ id }) => id === this.to.id),
      () => undefined,
    );
    await this.#review();
    const computer = await found;
    if (this.status && !computer)
      this.refusal = `${this.to.name} didn’t say whether it has this repository.`;
    const slug = `${slugOf(name)}-${uuidv7().slice(-4)}`;
    this.branch = `albedo/${slug}`;
    if (computer && this.status) {
      const repo = this.status.cwd.split('/').pop();
      this.checkout = computer.copy
        ? `${computer.copy.repo}-${slug}`
        : `${computer.parent}/${repo}`;
    }
    this.#computer = computer;
    try {
      this.folder =
        computer?.copy?.repo ?? (await browse('~', this.to.machine)).directory;
    } catch (error) {
      this.failure = `could not look at ${this.to.name}: ${message(error)}`;
    }
  }

  async #review() {
    try {
      const status = await gitStatus(
        this.sessionId,
        'origin',
        this.#controller.signal,
      );
      const same = status.status_id === this.status?.status_id;
      this.status = status;
      if (same) return;
      this.selected.clear();
      for (const path of this.changed) this.selected.add(path);
    } catch (error) {
      this.status = undefined;
      this.refusal = message(error);
    }
  }

  async #push(): Promise<boolean> {
    const { status, copy } = this;
    if (!status || this.pushing) return false;
    this.pushing = true;
    try {
      const pushed = await prepareGitHandoff(this.sessionId, {
        target: this.to.id,
        remote: status.remote,
        head: status.head,
        status_id: status.status_id,
        branch: this.branch,
        cwd: this.checkout,
        ...(copy ? { repo: copy.repo } : {}),
        paths: [...this.selected],
        consent: true,
      });
      this.question.land(pushed.cwd, pushed);
      return true;
    } catch (error) {
      this.failure = `${message(error)}. the session hasn’t moved.`;
      return false;
    } finally {
      this.pushing = false;
    }
  }
}

/** A name as a branch and a folder can carry it. */
export function slugOf(name: string): string {
  const words = name
    .normalize('NFKD')
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .slice(0, 40)
    .replace(/^-+|-+$/g, '');
  return words || 'session';
}
