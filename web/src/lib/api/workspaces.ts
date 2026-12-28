import type { components } from '../api.gen';
import { apiClient, apiProblem, unwrap, type Page } from './client';
import { getSession } from './sessions';

/** A folder sessions have worked in, most used first. */
export type RecentWorkspace = components['schemas']['RecentWorkspace'];

export type Directory = components['schemas']['WorkspaceDirectory'];

export async function recentWorkspaces(
  worktree: boolean | undefined,
  signal: AbortSignal,
): Promise<RecentWorkspace[]> {
  const page = unwrap(
    await apiClient.GET('/workspaces', {
      params: {
        query: {
          limit: 200,
          ...(worktree !== undefined ? { worktree } : {}),
        },
      },
      signal,
    }),
  ) as Page<RecentWorkspace>;
  return page.items;
}

export async function browse(location: string): Promise<Directory> {
  return unwrap(
    await apiClient.GET('/workspaces', {
      params: { query: { location, limit: 200 } },
    }),
  ) as Directory;
}

/** A folder's directories and files, for the diff client's tree: its pages read in turn, at most `cap` entries. */
export async function browseFiles(
  location: string,
  cap = 2000,
  signal?: AbortSignal,
): Promise<Directory> {
  const first = unwrap(
    await apiClient.GET('/workspaces', {
      params: { query: { location, include: 'files', limit: 200 } },
      signal,
    }),
  ) as Directory;
  const items = [...first.items];
  for (let next = first.next; next && items.length < cap;) {
    const page = unwrap(
      await apiClient.GET('/workspaces', {
        params: { query: { location, include: 'files', limit: 200, next } },
        signal,
      }),
    ) as Directory;
    items.push(...page.items);
    next = page.next;
  }
  return { ...first, items };
}

/** One text file on the machine of the session's workspace. */
export type FileText = components['schemas']['SessionFile'];

export async function readFile(
  sessionId: string,
  path: string,
  signal?: AbortSignal,
): Promise<FileText> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/files', {
      params: { path: { session_id: sessionId }, query: { path } },
      signal,
    }),
  );
}

/** What the session's checkout changed, against HEAD (`uncommitted`) or where its branch left its upstream. */
export type CheckoutBase =
  components['schemas']['CheckoutChanges']['base']['spec'];
export type ChangeScope = 'turn' | CheckoutBase;
export type CheckoutFile = components['schemas']['ChangedFile'];
export type CheckoutChanges = components['schemas']['CheckoutChanges'];

/**
 * The checkout's changes, or null when they are the ones `etag` names: a
 * window following a working session asks every few seconds, and an
 * unchanged answer costs no body.
 */
export async function readChanges(
  sessionId: string,
  base: CheckoutBase,
  etag?: string,
  signal?: AbortSignal,
): Promise<{ etag: string; changes: CheckoutChanges } | null> {
  const { data, error, response } = await apiClient.GET(
    '/sessions/{session_id}/changes',
    {
      params: {
        path: { session_id: sessionId },
        query: { base },
        ...(etag ? { header: { 'If-None-Match': etag } } : {}),
      },
      signal,
    },
  );
  if (response.status === 304) return null;
  if (error !== undefined || !response.ok) throw apiProblem(response, error);
  return {
    etag: response.headers.get('etag') ?? '',
    changes: data!,
  };
}

/** The ssh hosts the daemon knows of: ones sessions worked on and its ssh config's, with their cached probe state. */
export async function knownHosts(): Promise<components['schemas']['Host'][]> {
  return unwrap(
    await apiClient.GET('/hosts', {
      params: { query: { limit: 200 } },
    }),
  ).items;
}

/** Moves a session to another folder, as the terminal's /cd does: on the same daemon, its kernel on that folder's host. */
export async function moveWorkspace(
  sessionId: string,
  workspace: string,
): Promise<void> {
  const session = await getSession(sessionId);
  unwrap(
    await apiClient.PATCH('/sessions/{session_id}/configuration', {
      params: {
        path: { session_id: sessionId },
        header: { 'If-Match': session.configuration_etag },
      },
      headers: { 'Content-Type': 'application/merge-patch+json' },
      body: { workspace, family_revision: session.family_revision },
    }),
  );
}

export type TransferPreflight = components['schemas']['TransferPreflight'];
export type TransferRunsThere = components['schemas']['TransferRunsThere'];
export type Move = components['schemas']['Move'];
export type MoveBinding = components['schemas']['MoveBinding'];

/** Whether the session could move to the daemon on target's host now; the daemon answers within about ten seconds. */
export async function preflightMove(
  sessionId: string,
  target: string,
  signal?: AbortSignal,
): Promise<TransferPreflight> {
  return unwrap(
    await apiClient.GET('/transfers/preflight', {
      params: { query: { session_id: sessionId, target } },
      signal,
    }),
  );
}

/** Starts moving the session to target's daemon, or answers the move already under `transferId`; `profiles` names the target profile for each session preflight offered alternatives for. */
export async function startMove(
  sessionId: string,
  transferId: string,
  target: string,
  profiles: Record<string, string> = {},
): Promise<Move> {
  const body = Object.keys(profiles).length
    ? { transfer_id: transferId, target, profiles }
    : { transfer_id: transferId, target };
  return unwrap(
    await apiClient.POST('/sessions/{session_id}/move', {
      params: { path: { session_id: sessionId } },
      body,
    }),
  );
}

export async function readMove(
  transferId: string,
  signal?: AbortSignal,
): Promise<Move> {
  return unwrap(
    await apiClient.GET('/transfers/{transfer_id}', {
      params: { path: { transfer_id: transferId } },
      signal,
    }),
  );
}

/** Disarms every binding the move's checklist lists and finishes the move; a partial failure answers the move still in checklist, each binding with its status. */
export async function finishMove(transferId: string): Promise<Move> {
  return unwrap(
    await apiClient.POST('/transfers/{transfer_id}/finish', {
      params: { path: { transfer_id: transferId } },
    }),
  );
}
