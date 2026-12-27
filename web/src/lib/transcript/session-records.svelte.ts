import { SvelteMap } from 'svelte/reactivity';
import type { Session } from '../api';

// A board can read a title before the session stream starts. Keep the records
// independent of boards and the controller that observes their open chats.
class SessionRecords {
  list = $state.raw<Session[]>([]);
  remote = new SvelteMap<string, Session[]>();
  all = $derived(
    this.remote.size
      ? [...this.list, ...[...this.remote.values()].flat()].sort((a, b) =>
          (b.activity_at ?? '').localeCompare(a.activity_at ?? ''),
        )
      : this.list,
  );
  // Agents a window shows: they are not in the list, which holds only the
  // sessions a person started, so a window of one keeps its record here.
  agents = $state.raw(new Map<string, Session>());
  byId = $derived(
    new Map([
      ...this.agents,
      ...this.all.map((session): [string, Session] => [session.id, session]),
    ]),
  );
}

export const sessionRecords = new SessionRecords();
