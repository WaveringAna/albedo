import type { components } from '../api.gen';
import {
  apiClient,
  apiProblem,
  readETag,
  reportSettingsRevision,
  unwrap,
} from './client';
import { listSessions } from './sessions';
import { apiFetch, pairedTransport } from './transport';

type Schemas = components['schemas'];

export type CatalogCandidate = components['schemas']['CatalogCandidate'];
export type GlobalExtension = components['schemas']['GlobalExtension'];

/** A provider and its place in the order the person chose. */
export type RankedProvider = components['schemas']['RankedProvider'];
export type RankedProviderChange =
  components['schemas']['RankedProviderChangeRequest']['change'];

/** Web search providers in the order a search tries them (global, in
 * extensions.json). 404 means the web-search extension is off. */
export async function listWebSearchProviders(
  signal?: AbortSignal,
): Promise<RankedProvider[]> {
  const page = unwrap(
    await apiClient.GET('/extensions/web-search/providers', { signal }),
  );
  return page.items.map((item) => item.value);
}

/** Moves one provider a place up or down, or turns it on or off. A move past
 * either end leaves the order as it was. */
export async function changeWebSearchProvider(
  name: string,
  change: RankedProviderChange,
): Promise<RankedProvider> {
  const result = unwrap(
    await apiClient.POST('/extensions/web-search/providers/{name}', {
      params: { path: { name } },
      body: { change },
    }),
  );
  return result.resource.value;
}

export type EmbeddingProvider = components['schemas']['EmbeddingProvider'];

/** Profiles that score lines, in the order they are asked. 404 means the ask
 * extension is off. */
export async function listAttentionProviders(
  signal?: AbortSignal,
): Promise<RankedProvider[]> {
  const page = unwrap(
    await apiClient.GET('/extensions/ask/attention', { signal }),
  );
  return page.items.map((item) => item.value);
}

/** Moves or turns on or off one profile that scores lines. */
export async function changeAttentionProvider(
  name: string,
  change: RankedProviderChange,
): Promise<RankedProvider> {
  const result = unwrap(
    await apiClient.POST('/extensions/ask/attention/{name}', {
      params: { path: { name } },
      body: { change },
    }),
  );
  return result.resource.value;
}

/** Profiles that embed text. At most one has a model: the one in use. */
export async function listEmbeddingProviders(
  signal?: AbortSignal,
): Promise<EmbeddingProvider[]> {
  const page = unwrap(
    await apiClient.GET('/extensions/ask/embeddings', { signal }),
  );
  return page.items.map((item) => item.value);
}

/** Embeds text with `model` of this profile, or stops using it when null. */
export async function chooseEmbeddings(
  name: string,
  model: string | null,
): Promise<void> {
  unwrap(
    await apiClient.POST('/extensions/ask/embeddings/{name}', {
      params: { path: { name } },
      body: { model },
    }),
  );
}

/** Installed extensions and resolved global defaults; no session is selected or changed. */
export async function listGlobalExtensions(
  signal?: AbortSignal,
): Promise<GlobalExtension[]> {
  return (await readExtensionSettings(signal)).value.inventory;
}

/** The extension defaults, the installed extensions they resolve to, and the
 * validator for saving the defaults, from one read. */
async function readExtensionSettings(signal?: AbortSignal): Promise<{
  value: components['schemas']['ExtensionSettingsRead'];
  etag: string;
}> {
  const result = await apiClient.GET('/settings/extensions', { signal });
  const value = unwrap(result);
  if (!Array.isArray(value.inventory))
    throw new Error('The daemon sent a malformed global extension inventory.');
  return { value, etag: result.response.headers.get('etag') ?? '' };
}

export async function listCompactionExtensions(
  sessionId: string,
  signal?: AbortSignal,
): Promise<CatalogCandidate[]> {
  return (await sessionCatalog(sessionId, signal)).filter((c) =>
    c.extension?.plugins.some((plugin) =>
      ['compaction', 'notes'].includes(plugin),
    ),
  );
}

export interface ExtensionChoices {
  candidates: CatalogCandidate[];
  sessionETag: string;
  globalETag: string;
}

/** Every extension candidate in a session's catalog. */
async function sessionCatalog(
  sessionId: string,
  signal?: AbortSignal,
): Promise<CatalogCandidate[]> {
  const candidates: CatalogCandidate[] = [];
  let next: string | null = null;
  do {
    const page: components['schemas']['Catalog'] = unwrap(
      await apiClient.GET('/sessions/{session_id}/catalog', {
        params: {
          path: { session_id: sessionId },
          query: {
            kind: 'extensions',
            limit: 200,
            ...(next ? { next } : {}),
          },
        },
        signal,
      }),
    );
    if (page.discovery_failure) throw new Error(page.discovery_failure.detail);
    candidates.push(...(page.discovery?.candidates ?? []));
    next = page.discovery?.next ?? null;
  } while (next);
  return candidates;
}

/** The installed extensions and the validators for the two choice columns.
 * Without a session only the global column exists (see `globalExtensionChoices`). */
export async function extensionChoices(
  sessionId?: string,
  signal?: AbortSignal,
): Promise<ExtensionChoices> {
  if (sessionId === undefined) return globalExtensionChoices(signal);
  const [configuration, settings] = await Promise.all([
    readETag(
      apiClient.GET('/sessions/{session_id}/configuration', {
        params: { path: { session_id: sessionId } },
        parseAs: 'stream',
        signal,
      }),
    ),
    readExtensionSettings(signal),
  ]);
  const candidates = await sessionCatalog(sessionId, signal);
  return {
    candidates,
    sessionETag: configuration ?? '',
    globalETag: settings.etag,
  };
}

/** Global choices with their validator, with no session selected or changed.
 * The rows come from the daemon's global inventory, shaped like catalog
 * candidates with no override. The inventory carries no shelf, summary or
 * tools, so those are borrowed from the first session's catalog when there is
 * one (read-only: the metadata describes the extension, not the session);
 * without a session every row sits on the builtins shelf. The validator comes
 * with the inventory it describes. */
async function globalExtensionChoices(
  signal?: AbortSignal,
): Promise<ExtensionChoices> {
  const settings = await readExtensionSettings(signal);
  const inventory = settings.value.inventory;
  const [session] = (await listSessions(signal)).items;
  const described = new Map<string, CatalogCandidate['extension']>();
  if (session)
    for (const candidate of await sessionCatalog(session.id, signal).catch(
      () => [],
    ))
      described.set(candidate.id, candidate.extension);
  const candidates: CatalogCandidate[] = inventory.map((item) => ({
    id: item.id,
    kind: 'extension',
    title: item.title ?? item.id,
    description: item.description,
    source: '',
    resolved_source: null,
    preference_key: item.id,
    valid: !item.quarantined,
    eligible: !item.quarantined,
    effective_enabled: item.enabled,
    global_preference: item.enabled,
    session_override: null,
    shadowed_by: null,
    dependencies: item.requires,
    quarantined: item.quarantined,
    diagnostic:
      item.diagnostic === null
        ? null
        : { code: 'candidate_unavailable', detail: item.diagnostic },
    extension: described.get(item.id) ?? null,
  }));
  return {
    candidates,
    sessionETag: '',
    globalETag: settings.etag,
  };
}

/** Saves against the choices on screen; stale choices are never retried. A
 * session is needed only for the session scope. */
export async function selectExtensions(
  sessionId: string | undefined,
  scope: 'global' | 'session',
  choices: Record<string, boolean | null>,
  etag: string,
): Promise<unknown> {
  if (scope === 'global') {
    const change = unwrap(
      await apiClient.PATCH('/settings/extensions', {
        params: { header: { 'If-Match': etag } },
        body: { defaults: choices },
      }),
    );
    reportSettingsRevision('extensions', change.resource.etag);
    return change;
  }
  return unwrap(
    await apiClient.PATCH('/sessions/{session_id}/configuration', {
      params: {
        path: { session_id: sessionId! },
        header: { 'If-Match': etag },
      },
      body: { selection: { extensions: choices } },
    }),
  );
}

/** One background job as the kernel's job book keeps it; times are wall-clock milliseconds. */
export type ShellCommand = components['schemas']['ShellCommand'];

/** Runs a human-authored shell command through the daemon, with a retry-stable id. */
export async function submitShellCommand(
  sessionId: string,
  id: string,
  command: string,
): Promise<ShellCommand> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/shell-commands/{command_id}', {
      params: { path: { session_id: sessionId, command_id: id } },
      body: { command },
    }),
  ).shell_command;
}

export async function getShellCommand(
  sessionId: string,
  id: string,
  signal?: AbortSignal,
): Promise<ShellCommand> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/shell-commands/{command_id}', {
      params: { path: { session_id: sessionId, command_id: id } },
      signal,
    }),
  ).shell_command;
}

export async function stopShellCommand(
  sessionId: string,
  id: string,
): Promise<ShellCommand> {
  return unwrap(
    await apiClient.POST(
      '/sessions/{session_id}/shell-commands/{command_id}/stop',
      {
        params: { path: { session_id: sessionId, command_id: id } },
      },
    ),
  ).shell_command;
}

export async function readShellOutput(
  sessionId: string,
  id: string,
  offset: number,
  signal?: AbortSignal,
  limit = 65536,
): Promise<{ text: string; next_offset: number | null }> {
  return unwrap(
    await apiClient.GET(
      '/sessions/{session_id}/shell-commands/{command_id}/output',
      {
        params: {
          path: { session_id: sessionId, command_id: id },
          query: { offset, limit },
        },
        signal,
      },
    ),
  );
}

export type Job = components['schemas']['JobRecord'];

/** A page of a job's output: the bytes from `offset` to `next_offset`, cut on characters. */
export type JobPage = components['schemas']['JobOutputPage'];

/** The session's jobs, newest first, finished ones too while the kernel keeps their output. */
export async function listJobs(
  sessionId: string,
  signal?: AbortSignal,
): Promise<Job[]> {
  return unwrap(
    await apiClient.GET('/extensions/run/sessions/{session_id}/jobs/recent', {
      params: { path: { session_id: sessionId } },
      signal,
    }),
  ).items;
}

/** One browser the session's kernel registered with the browser extension. */
export type BrowserHandle = {
  id: string;
  owned: boolean;
  registered_at: string | number;
};

/** The browsers the session's kernel registered with the browser extension, without their endpoints. */
export async function listBrowsers(
  sessionId: string,
  signal?: AbortSignal,
): Promise<BrowserHandle[]> {
  return unwrap(
    await apiClient.GET('/extensions/browser/sessions/{session_id}', {
      params: { path: { session_id: sessionId } },
      signal,
    }),
  ).browsers;
}

/** Every session whose kernel holds a browser to watch, in one request. */
export async function listBrowserSessions(
  signal?: AbortSignal,
): Promise<string[]> {
  return unwrap(await apiClient.GET('/extensions/browser/sessions', { signal }))
    .sessions;
}

/** A page of a job's output: from `offset`, or the last page when there is none. */
export async function readJobOutput(
  sessionId: string,
  jobId: string,
  offset?: number,
  signal?: AbortSignal,
): Promise<JobPage> {
  return unwrap(
    await apiClient.GET(
      '/extensions/run/sessions/{session_id}/jobs/{job_id}/output',
      {
        params: {
          path: { session_id: sessionId, job_id: jobId },
          query: {
            limit: 65536,
            ...(offset !== undefined ? { offset } : {}),
          },
        },
        signal,
      },
    ),
  );
}

/** Stops the job's process group; the kernel answers once it is gone. */
export async function stopJob(sessionId: string, jobId: string): Promise<void> {
  unwrap(
    await apiClient.POST(
      '/extensions/run/sessions/{session_id}/jobs/{job_id}/stop',
      {
        params: { path: { session_id: sessionId, job_id: jobId } },
      },
    ),
  );
}

export type SkillLoad = components['schemas']['SkillLoad'];
export type SkillLoadSummary = components['schemas']['SkillLoadSummary'];

/** The skills a session loaded, by its model or its person, first loaded first. */
export async function listSkillLoads(
  sessionId: string,
  signal?: AbortSignal,
): Promise<SkillLoadSummary[]> {
  return unwrap(
    await apiClient.GET('/extensions/skills/loads', {
      params: { query: { session_id: sessionId } },
      signal,
    }),
  ).items;
}

// Trace export: the local model that finds secrets, and a session's redacted
// copies. The daemon checks every gate; nothing here decides what may leave.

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
