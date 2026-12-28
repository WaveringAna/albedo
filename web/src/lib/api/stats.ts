import type { components } from '../api.gen';
import { apiClient, unwrap } from './client';

export type StatsReport = components['schemas']['StatsReport'];
export type WrappedState = components['schemas']['WrappedState'];

/**
 * What the daemon remembers doing in `year` of the client's calendar, or all
 * time when `year` is null. `offset` is the minutes the page's clock is ahead
 * of UTC, which decides where its days, hours and years begin.
 */
export async function getStats(
  year: number | null,
  offset: number,
  signal?: AbortSignal,
): Promise<StatsReport> {
  return unwrap(
    await apiClient.GET('/stats', {
      params: {
        query: {
          utc_offset_minutes: Math.round(offset),
          ...(year === null ? {} : { year }),
        },
      },
      signal,
    }),
  );
}

/** A year's wrapped facts and whether anyone has been shown them; `status` says when it is still counting. */
export async function getWrapped(
  year: number,
  offset: number,
  signal?: AbortSignal,
): Promise<WrappedState> {
  return unwrap(
    await apiClient.GET('/wrapped', {
      params: { query: { year, utc_offset_minutes: Math.round(offset) } },
      signal,
    }),
  );
}

/** Records that a year's wrapped was shown, so no other client offers it again. */
export async function markWrappedSeen(year: number): Promise<void> {
  unwrap(
    await apiClient.PUT('/wrapped/{year}/seen', {
      params: { path: { year } },
    }),
  );
}
