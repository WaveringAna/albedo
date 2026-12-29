// What the computers settings show, and when they look again. Linking takes
// two computers, so half of each step happens on the other one: this page
// learns of it only by reading again, quickly while something is under way.
import {
  ApiError,
  acceptComputer,
  inviteComputer,
  joinComputer,
  readMembership,
  removeComputer,
  type Membership,
  type MeshInvitation,
  type MeshJoin,
} from '../api';

const quick = 1500;
const idle = 10_000;
/** How long the other computer has to accept, as the daemon counts it. */
const waits = 300_000;

export class ComputersStore {
  membership = $state.raw<Membership>();
  error = $state('');
  readOnly = $state(false);
  /** The change under way: its name, or the id of the computer it is about. */
  busy = $state('');
  invitation = $state.raw<MeshInvitation>();
  /** A join this computer asked for, until the other one accepts it. */
  joining = $state.raw<MeshJoin & { until: number }>();
  /** The id of the computer that just linked. */
  #fresh = $state('');
  /** Called after the set of linked computers changes. */
  readonly #changed: () => void;
  #timer: ReturnType<typeof setTimeout> | undefined;
  #reading: AbortController | undefined;
  #stopped = false;
  /** `error` says the page could not load, so loading clears it. */
  #unread = false;

  constructor(changed: () => void = () => {}) {
    this.#changed = changed;
  }

  /** The name of the computer that just linked, while it answers. */
  get linked(): string | undefined {
    return this.membership?.peers.find(
      (peer) => peer.id === this.#fresh && peer.online,
    )?.name;
  }

  get first(): boolean {
    return this.membership?.enabled === false;
  }

  async refresh(): Promise<void> {
    clearTimeout(this.#timer);
    this.#reading?.abort();
    const reading = (this.#reading = new AbortController());
    try {
      const found = await readMembership(reading.signal);
      if (reading.signal.aborted) return;
      this.readOnly = false;
      this.#take(found);
      if (this.#unread) this.error = '';
      this.#unread = false;
    } catch (error) {
      if (reading.signal.aborted) return;
      if (error instanceof ApiError && [403, 404].includes(error.status)) {
        this.readOnly = true;
        this.membership = this.invitation = this.joining = undefined;
      }
      // The service restarts and answers again on its own. Only a page with
      // nothing to show has to say so.
      if (!this.membership) {
        this.error = message(error);
        this.#unread = true;
      }
    }
    if (this.#stopped) return;
    const soon =
      this.invitation || this.joining || this.membership?.pending.length;
    this.#timer = setTimeout(() => this.refresh(), soon ? quick : idle);
  }

  #take(found: Membership) {
    const before = new Set(this.membership?.peers.map((peer) => peer.id));
    const fresh = this.membership
      ? found.peers.filter((peer) => !before.has(peer.id))
      : [];
    const changed =
      fresh.length > 0 ||
      (!!this.membership && before.size !== found.peers.length);
    this.membership = found;
    const now = Date.now();
    if (this.invitation && this.invitation.expires_at * 1000 <= now)
      this.invitation = undefined;
    // The ticket works once, so whoever used it is the one asking.
    if (found.pending.length) this.invitation = undefined;
    if (this.joining && fresh.some((peer) => peer.id === this.joining!.id))
      this.joining = undefined;
    if (this.joining && this.joining.until <= now) {
      const { name } = this.joining;
      this.joining = undefined;
      this.error = `${name} didn’t accept in time. ask it for a new ticket.`;
    }
    if (fresh.length) this.#fresh = fresh[0].id;
    if (changed) this.#changed();
  }

  async #change(what: string, run: () => Promise<void>): Promise<boolean> {
    if (this.busy) return false;
    this.busy = what;
    this.error = this.#fresh = '';
    try {
      await run();
      this.busy = '';
      await this.refresh();
      return true;
    } catch (error) {
      this.error = message(error);
      return false;
    } finally {
      this.busy = '';
    }
  }

  invite(name: string) {
    return this.#change('invite', async () => {
      this.invitation = await inviteComputer(this.#naming(name));
    });
  }

  join(ticket: string, name: string) {
    return this.#change('join', async () => {
      const asked = await joinComputer(ticket.trim(), this.#naming(name));
      this.joining = { ...asked, until: Date.now() + waits };
    });
  }

  accept(asking: MeshJoin) {
    return this.#change(asking.id, async () => {
      await acceptComputer(asking.code);
    });
  }

  remove(id: string) {
    return this.#change(id, async () => {
      await removeComputer(id);
    });
  }

  /** A computer is named once, when it first links. */
  #naming(name: string) {
    return this.first ? name.trim() || undefined : undefined;
  }

  dispose() {
    this.#stopped = true;
    clearTimeout(this.#timer);
    this.#reading?.abort();
  }
}

function message(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

const machineName = /^[A-Za-z0-9][A-Za-z0-9_-]{0,62}$/;

/** Whether `name` can name a computer; blank means its hostname. */
export function computerNameFits(name: string): boolean {
  return !name.trim() || machineName.test(name.trim());
}

/** How long until `seconds`, as m:ss. */
export function remaining(seconds: number, now: number): string {
  const left = Math.max(0, Math.round(seconds - now / 1000));
  return `${Math.floor(left / 60)}:${String(left % 60).padStart(2, '0')}`;
}
