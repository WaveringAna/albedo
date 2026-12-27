import {
  approveExport,
  cancelExport,
  createExport,
  deleteExport,
  listExports,
  readExport,
  readExportFindings,
  readExportModel,
  readExportPreview,
  saveExport,
  uuidv7,
  type ExportCategory,
  type ExportFinding,
  type ExportJob,
  type ExportModel,
  type ExportOmissionKind,
  type ExportScope,
} from '../../api';
import { readable, type ReadableRow } from './export-rows';

// One export of each session: chosen, run on the daemon, checked and saved.
// A flow outlives its dialog, so closing the dialog leaves the export
// running and the app says when the copy is ready.

const POLL_MS = 1000;
/** Redactions read for one page at most; past it the page says some are not marked. */
const PAGE_FINDINGS = 1000;

export const CATEGORY: Record<ExportCategory, string> = {
  person: 'name',
  address: 'address',
  gov_id: 'government ID',
  email: 'email',
  financial: 'financial detail',
  phone: 'phone number',
  sensitive: 'sensitive detail',
  date_of_birth: 'date of birth',
  ip_address: 'IP address',
  secret_token: 'token',
  secret_password: 'password',
  secret_connection: 'connection string',
  secret_private_key: 'private key',
  opaque_blob: 'unreadable blob',
  known_secret: 'albedo credential',
};

const OMISSION: Record<ExportOmissionKind, [string, string]> = {
  encrypted_reasoning: ['encrypted thought', 'encrypted thoughts'],
  provider_opaque: ['provider item', 'provider items'],
  image: ['image', 'images'],
  attachment: ['attached file', 'attached files'],
  tool_output_truncated: ['shortened tool output', 'shortened tool outputs'],
  oversized_text: ['very long text', 'very long texts'],
  undecodable_row: ['unreadable row', 'unreadable rows'],
};

export function omission(kind: ExportOmissionKind, count: number): string {
  const words = OMISSION[kind];
  return `${count.toLocaleString()} ${words ? words[count === 1 ? 0 : 1] : kind}`;
}

/** Decimal megabytes, as downloads are quoted; never 0 for something. */
export function megabytes(bytes: number): number {
  return bytes > 0 ? Math.max(1, Math.round(bytes / 1e6)) : 0;
}

/** A duration as a person says it, never more exact than it is. */
export function duration(seconds: number): string {
  if (seconds < 55) return `${Math.max(5, Math.ceil(seconds / 5) * 5)} seconds`;
  const minutes = Math.round(seconds / 60);
  return minutes === 1 ? '1 minute' : `${minutes} minutes`;
}

/** Time left at the speed so far in one phase, or null until that is known. */
export class Pace {
  #phase: string | null = null;
  #from = { at: 0, done: 0 };

  left(phase: string | null, done: number, total: number, now: number) {
    if (phase !== this.#phase || done < this.#from.done) {
      this.#phase = phase;
      this.#from = { at: now, done };
      return null;
    }
    const seconds = (now - this.#from.at) / 1000;
    const moved = done - this.#from.done;
    if (seconds < 3 || moved <= 0 || total <= done) return null;
    return ((total - done) * seconds) / moved;
  }
}

export interface Row extends ReadableRow {
  line: number;
  offset: number;
  findings: ExportFinding[];
}

export type Step = 'choose' | 'running' | 'review' | 'saved' | 'failed';

const message = (error: unknown) =>
  error instanceof Error ? error.message : String(error);

export class ExportFlow {
  scope = $state<ExportScope>('session');
  model = $state.raw<ExportModel | null>(null);
  job = $state.raw<ExportJob | null>(null);
  /** Reading what the daemon already has, before anything is offered. */
  opening = $state(true);
  busy = $state<'' | 'start' | 'cancel' | 'approve' | 'save' | 'discard'>('');
  /** Why the last action failed; the flow stays where it was. */
  problem = $state('');
  /** Seconds left in this phase, once the speed is known. */
  left = $state<number | null>(null);
  reviewed = $state(false);
  category = $state<ExportCategory | null>(null);
  rows = $state.raw<Row[]>([]);
  page = $state(0);
  more = $state(false);
  /** Whether this page has more redactions than were read. */
  cut = $state(false);
  reading = $state(false);
  previewProblem = $state('');
  #cursors: (string | null)[] = [null];
  #etag = '';
  /** The id a start used, so trying again after a lost answer replays it. */
  #attempt: { id: string; scope: ExportScope } | null = null;
  #timer: ReturnType<typeof setTimeout> | undefined;
  #preview: AbortController | undefined;
  #pace = new Pace();

  constructor(
    readonly sessionId: string,
    /** Called when a running export stops running. */
    readonly settled: (flow: ExportFlow) => void,
  ) {}

  get step(): Step {
    switch (this.job?.state) {
      case 'running':
        return 'running';
      case 'review':
        return 'review';
      case 'ready':
        return 'saved';
      case 'failed':
        return 'failed';
      default:
        return 'choose';
    }
  }

  /** How far the phase is, from 0 to 1, or null while it has no total. */
  get share(): number | null {
    const progress = this.job?.progress;
    return progress && progress.total > 0
      ? Math.min(1, progress.done / progress.total)
      : null;
  }

  /** Reads the model and picks up an export this session already has. */
  async open() {
    if (this.step === 'running' || this.step === 'review') return;
    if (this.step !== 'failed') this.#reset();
    this.opening = true;
    this.problem = '';
    try {
      const [model, jobs] = await Promise.all([
        readExportModel(undefined, this.sessionId),
        listExports(this.sessionId),
      ]);
      this.model = model;
      const held = jobs.find(
        (job) => job.state === 'running' || job.state === 'review',
      );
      if (held && !this.busy) {
        this.scope = held.scope;
        this.#adopt(held);
        await this.#read();
      }
    } catch (error) {
      this.problem = message(error);
    } finally {
      this.opening = false;
    }
  }

  start = () =>
    this.#act('start', async () => {
      if (this.#attempt?.scope !== this.scope)
        this.#attempt = { id: uuidv7(), scope: this.scope };
      const { id, scope } = this.#attempt;
      const job = await createExport(this.sessionId, id, scope);
      this.#attempt = null;
      this.#adopt(job);
      await this.#read();
    });

  cancel = () =>
    this.#act('cancel', async () => {
      if (!this.job) return;
      try {
        await cancelExport(this.job);
        await this.again();
      } catch (error) {
        await this.#read();
        throw error;
      }
    });

  /** Approves the copy that was read, and saves it. */
  approve = () =>
    this.#act('approve', async () => {
      const job = this.job;
      if (job?.state !== 'review' || !this.reviewed) return;
      try {
        this.#adopt(await approveExport(job, this.#etag));
      } catch (error) {
        await this.#read();
        if (this.job && this.job.revision !== job.revision) {
          this.reviewed = false;
          throw new Error('This copy changed. Check it again, then approve.');
        }
        throw error;
      }
      await saveExport(job);
    });

  save = () =>
    this.#act('save', async () => {
      if (this.job?.state === 'ready') await saveExport(this.job);
    });

  /** Deletes the copy and starts over; the session is untouched. */
  discard = () =>
    this.#act('discard', async () => {
      if (!this.job) return;
      await deleteExport(this.job);
      await this.again();
    });

  /** Back to the choice, with what the daemon has of the model now. */
  async again() {
    this.#reset();
    this.model = await readExportModel(undefined, this.sessionId);
  }

  turn(by: 1 | -1) {
    const page = this.page + by;
    if (this.reading || page < 0 || (by > 0 && !this.more)) return;
    void this.#page(page);
  }

  retryPreview = () => void this.#page(this.page);

  close() {
    clearTimeout(this.#timer);
    this.#preview?.abort();
  }

  async #act(name: Exclude<typeof this.busy, ''>, run: () => Promise<void>) {
    if (this.busy) return;
    this.busy = name;
    this.problem = '';
    try {
      await run();
    } catch (error) {
      this.problem = message(error);
    } finally {
      this.busy = '';
    }
  }

  #reset() {
    this.close();
    this.job = null;
    this.left = null;
    this.reviewed = false;
    this.category = null;
    this.rows = [];
    this.page = 0;
    this.more = false;
    this.cut = false;
    this.previewProblem = '';
    this.#cursors = [null];
    this.#etag = '';
  }

  #adopt(next: ExportJob) {
    const before = this.job;
    this.job = next;
    if (before?.id !== next.id || before.revision !== next.revision)
      this.reviewed = false;
    const { done, total } = next.progress;
    this.left = this.#pace.left(next.phase, done, total, Date.now());
    clearTimeout(this.#timer);
    if (next.state === 'running')
      this.#timer = setTimeout(() => void this.#read(), POLL_MS);
    else if (before?.id === next.id && before.state === 'running')
      this.settled(this);
    if (
      next.state === 'review' &&
      (before?.id !== next.id || before.state !== 'review')
    )
      void this.#page(0);
  }

  async #read() {
    const current = this.job;
    if (!current) return;
    const { id } = current;
    try {
      const { job, etag } = await readExport(current);
      if (this.job?.id !== id) return;
      this.problem = '';
      this.#etag = etag;
      this.#adopt(job);
    } catch (error) {
      if (this.job?.id !== id) return;
      this.problem = message(error);
      if (this.job.state === 'running')
        this.#timer = setTimeout(() => void this.#read(), POLL_MS * 3);
    }
  }

  async #page(index: number) {
    const job = this.job;
    if (!job) return;
    this.#preview?.abort();
    const { signal } = (this.#preview = new AbortController());
    this.reading = true;
    this.previewProblem = '';
    try {
      const { items, next } = await readExportPreview(
        job,
        this.#cursors[index],
        signal,
      );
      const from = items[0]?.line ?? 1;
      const to = items.at(-1)?.line ?? 0;
      const found = await this.#findings(job, from, to, signal);
      if (signal.aborted) return;
      this.rows = items.map((piece) => {
        const findings = found.items.filter((one) => one.line === piece.line);
        const whole = piece.offset === 0 && piece.complete;
        return {
          line: piece.line,
          offset: piece.offset,
          findings,
          ...readable(piece.text, whole, findings),
        };
      });
      this.cut = found.cut;
      this.page = index;
      this.more = next !== null;
      this.#cursors[index + 1] = next;
    } catch (error) {
      if (!signal.aborted) this.previewProblem = message(error);
    } finally {
      if (!signal.aborted) this.reading = false;
    }
  }

  async #findings(
    job: ExportJob,
    from: number,
    to: number,
    signal: AbortSignal,
  ) {
    const items: ExportFinding[] = [];
    let next: string | null = null;
    do {
      const page = await readExportFindings(job, from, next, signal);
      for (const finding of page.items) {
        if (finding.line > to) return { items, cut: false };
        if (items.length === PAGE_FINDINGS) return { items, cut: true };
        items.push(finding);
      }
      next = page.next;
    } while (next);
    return { items, cut: false };
  }
}

class Exports {
  /** The flow whose dialog is open. */
  shown = $state.raw<ExportFlow | null>(null);
  /** A flow that finished out of sight, until its notice is dismissed. */
  told = $state.raw<ExportFlow | null>(null);
  #flows = $state.raw<ReadonlyMap<string, ExportFlow>>(new Map());

  /** The session's export, if this page has started or opened one. */
  of(sessionId: string): ExportFlow | undefined {
    return this.#flows.get(sessionId);
  }

  open(sessionId: string) {
    let flow = this.#flows.get(sessionId);
    if (!flow) {
      flow = new ExportFlow(sessionId, (settled) => {
        if (this.shown !== settled) this.told = settled;
      });
      this.#flows = new Map(this.#flows).set(sessionId, flow);
    }
    if (this.told === flow) this.told = null;
    this.shown = flow;
    void flow.open();
  }

  close = () => {
    this.shown = null;
  };
}

export const sessionExports = new Exports();
