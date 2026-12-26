// The export extension's routes: the local model that finds secrets, and a
// session's redacted copies. The daemon checks every gate; nothing here
// decides what may leave.

import type { components } from '../api.gen';
import { apiClient, apiProblem, unwrap } from './client';
import { apiFetch, pairedTransport } from './transport';

type Schemas = components['schemas'];

export type ExportModel = Schemas['ExportModel'];
export type ExportJob = Schemas['ExportJob'];
export type ExportScope = ExportJob['scope'];
export type ExportJobError = Schemas['ExportJobError'];
export type ExportCategory = Schemas['ExportCategory'];
export type ExportOmissionKind = Schemas['ExportOmissionKind'];
export type ExportFinding = Schemas['ExportFinding'];
export type ExportPreviewPage = Schemas['ExportPreviewPage'];

/** What this daemon's machine has of the model. 404 means export is off. */
export async function readExportModel(
  signal?: AbortSignal,
): Promise<ExportModel> {
  return unwrap(await apiClient.GET('/extensions/export/model', { signal }));
}

/** Deletes albedo's copy of the model; a Hugging Face cache is never touched. */
export async function removeExportModel(): Promise<ExportModel> {
  return unwrap(await apiClient.DELETE('/extensions/export/model'));
}

/** Starts an export, downloading the model first if it is missing. The same id and scope replays it. */
export async function createExport(
  sessionId: string,
  id: string,
  scope: ExportScope,
): Promise<ExportJob> {
  return unwrap(
    await apiClient.POST('/extensions/export/sessions/{session_id}/exports', {
      params: { path: { session_id: sessionId } },
      body: { id, scope },
    }),
  );
}

/** A session's newest exports, newest first. */
export async function listExports(
  sessionId: string,
  signal?: AbortSignal,
): Promise<ExportJob[]> {
  const page = unwrap(
    await apiClient.GET('/extensions/export/sessions/{session_id}/exports', {
      params: { path: { session_id: sessionId } },
      signal,
    }),
  );
  return page.items;
}

/** One export, and the validator approving it needs. */
export async function readExport(
  id: string,
  signal?: AbortSignal,
): Promise<{ job: ExportJob; etag: string }> {
  const result = await apiClient.GET('/extensions/export/exports/{export_id}', {
    params: { path: { export_id: id } },
    signal,
  });
  return {
    job: unwrap(result),
    etag: result.response.headers.get('etag') ?? '',
  };
}

/** One page of the redacted trace, the exact rows the zip holds. */
export async function readExportPreview(
  id: string,
  next: string | null,
  signal?: AbortSignal,
): Promise<ExportPreviewPage> {
  return unwrap(
    await apiClient.GET('/extensions/export/exports/{export_id}/preview', {
      params: {
        path: { export_id: id },
        query: { limit: 50, ...(next ? { next } : {}) },
      },
      signal,
    }),
  );
}

/** One page of what was redacted, from row `line` on. */
export async function readExportFindings(
  id: string,
  line: number,
  next: string | null,
  signal?: AbortSignal,
): Promise<Schemas['ExportFindingPage']> {
  return unwrap(
    await apiClient.GET('/extensions/export/exports/{export_id}/findings', {
      params: {
        path: { export_id: id },
        query: { limit: 200, line_from: line, ...(next ? { next } : {}) },
      },
      signal,
    }),
  );
}

/** Approves the copy at the revision that was read; a stale `etag` is refused. */
export async function approveExport(
  id: string,
  etag: string,
): Promise<ExportJob> {
  return unwrap(
    await apiClient.POST('/extensions/export/exports/{export_id}/approve', {
      params: { path: { export_id: id }, header: { 'If-Match': etag } },
      body: { reviewed: true },
    }),
  );
}

export async function cancelExport(id: string): Promise<ExportJob> {
  return unwrap(
    await apiClient.POST('/extensions/export/exports/{export_id}/cancel', {
      params: { path: { export_id: id } },
    }),
  );
}

/** Deletes the redacted copy; the session is untouched. */
export async function deleteExport(id: string): Promise<void> {
  unwrap(
    await apiClient.DELETE('/extensions/export/exports/{export_id}', {
      params: { path: { export_id: id } },
    }),
  );
}

/**
 * Hands an approved zip to the browser's downloads: as a plain link, which
 * streams to disk, or through memory on a paired page, whose requests no
 * link can make.
 */
export async function saveExport(id: string): Promise<void> {
  const path = `/api/extensions/export/exports/${encodeURIComponent(id)}/archive`;
  let href = path;
  if (pairedTransport()) {
    const response = await apiFetch(path);
    if (!response.ok)
      throw apiProblem(response, await response.json().catch(() => null));
    href = URL.createObjectURL(await response.blob());
  }
  const link = document.createElement('a');
  link.href = href;
  link.download = `albedo-trace-${id}.zip`;
  link.rel = 'noopener';
  document.body.append(link);
  link.click();
  link.remove();
  if (href !== path) setTimeout(() => URL.revokeObjectURL(href), 60_000);
}

/** The machine the daemon runs on, as this page knows it. */
export function daemonMachine(): string {
  if (pairedTransport()) return "albedo's computer";
  const name = location.hostname;
  return /^(localhost|127\.\d+\.\d+\.\d+|\[::1\]|.*\.localhost)$/.test(name)
    ? 'this computer'
    : name;
}
