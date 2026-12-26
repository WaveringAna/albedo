import type { components } from '../api.gen';
import {
  ApiError,
  apiClient,
  hasSessionFollow,
  onCompactionSettled,
  unwrap,
  uuidv7,
  type Page,
} from './client';
import type { SessionFilter } from './session-filter';

export type Phase = components['schemas']['SessionStatus']['phase'];
export type CompactionProgress = components['schemas']['CompactionProgress'];

export type PromptSource = components['schemas']['PromptSource'];
export type PromptSet = components['schemas']['PromptSet'];
export type PromptMetadata = components['schemas']['PromptMetadata'];
export type SessionConfiguration =
  components['schemas']['SessionConfiguration'];
export type SessionConfigurationResource =
  components['schemas']['SessionConfigurationResource'];
export type Session = components['schemas']['SessionSummary'];
export type PreferencePatch = components['schemas']['PreferencePatch'];
export type SelectionPatch = components['schemas']['SelectionPatch'];
export type CompactionResult = components['schemas']['CompactionResult'];

export type Choice = Pick<
  components['schemas']['SessionConfiguration'],
  'provider_profile' | 'model' | 'effort'
> & { cyber_access?: null | 'daybreak_blue'; tier?: string | null };

/** Conditional configuration edits preserve an observed validator and surface stale writes. */
export type SessionConfigPatch = components['schemas']['SessionPatch'];

// Older sessions may lack either time; activity falls back to creation.
export async function listSessions(
  signal?: AbortSignal,
  options: {
    filter?: SessionFilter;
    search?: string;
    limit?: number;
    next?: string | null;
  } = {},
): Promise<Page<Session>> {
  const page = unwrap(
    await apiClient.GET('/sessions', {
      params: {
        query: {
          ...(options.filter ?? {}),
          limit: options.limit ?? 200,
          ...(options.search ? { search: options.search.slice(0, 256) } : {}),
          ...(options.next ? { next: options.next } : {}),
        },
      },
      signal,
    }),
  ) as Page<Session>;
  return {
    next: page.next,
    items: page.items.map((session) => ({
      ...session,
      activity_at: session.activity_at ?? session.created_at,
    })),
  };
}

export type ContentPart = HistoryEntry['content'][number];

export type HistoryEntry = components['schemas']['HistoryEntry'];
export type MailMetadata = components['schemas']['MailMetadata'];

export type HistoryPage = components['schemas']['HistoryPage'];

/** A page of a session's transcript, oldest first: the newest page, or the one before or after a position. */
export async function readHistory(
  sessionId: string,
  at: { before?: number; after?: number; limit?: number } = {},
  signal?: AbortSignal,
): Promise<HistoryPage> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/history', {
      params: {
        path: { session_id: sessionId },
        query: {
          limit: at.limit ?? 100,
          ...(at.before !== undefined ? { before: at.before } : {}),
          ...(at.after !== undefined ? { after: at.after } : {}),
        },
      },
      signal,
    }),
  ) as HistoryPage;
}

export type RequestRecord = components['schemas']['ProviderRequestRecord'];

/**
 * A page of a session's provider requests, oldest first: every model call
 * with its timing and tokens. `after` is a request's sequence.
 */
export async function readRequests(
  sessionId: string,
  after = 0,
  limit = 200,
  signal?: AbortSignal,
  since?: number,
): Promise<{ items: RequestRecord[]; next: string | null }> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/requests', {
      params: {
        path: { session_id: sessionId },
        query: {
          after,
          limit,
          ...(since !== undefined ? { since_ms: since } : {}),
        },
      },
      signal,
    }),
  );
}

/** One session as the daemon has it now, without its history. */
export async function getSession(
  sessionId: string,
  signal?: AbortSignal,
): Promise<components['schemas']['Session']> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}', {
      params: { path: { session_id: sessionId }, query: { tail: 0 } },
      signal,
    }),
  );
}

export type ContextSummary = components['schemas']['ContextSummary'];

/** The prepared request's section summary, compaction threshold and window, without preparing a request. */
export async function getContextSummary(
  sessionId: string,
  signal?: AbortSignal,
): Promise<ContextSummary> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/context', {
      params: { path: { session_id: sessionId } },
      signal,
    }),
  );
}

/** Compacts the session's model context now (optionally switching to `strategy` first). */
type CompactionReceipt = components['schemas']['CompactionReceipt'];
interface PendingCompaction {
  id: string;
  strategy?: string;
  observing?: Promise<CompactionResult>;
}
const pendingCompactions = new Map<string, PendingCompaction>();
/** How often a compaction a followed session will announce is read anyway. */
const FOLLOWED_COMPACTION_POLL = 10_000;

export async function readCompaction(
  sessionId: string,
  actionId: string,
): Promise<CompactionReceipt> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/compactions/{action_id}', {
      params: { path: { session_id: sessionId, action_id: actionId } },
    }),
  );
}

export async function compactSession(
  sessionId: string,
  strategy?: string,
): Promise<CompactionResult> {
  let action = pendingCompactions.get(sessionId);
  if (action && action.strategy !== strategy)
    throw new Error(
      `Resolve compaction ${action.id} before changing its intent.`,
    );
  const resumed = !!action;
  if (!action) {
    action = { id: uuidv7(), strategy };
    pendingCompactions.set(sessionId, action);
  }
  if (action.observing) return action.observing;
  try {
    action.observing = observeCompaction(sessionId, action, resumed);
    return await action.observing;
  } catch (error) {
    if (error instanceof ApiError && error.code === 'identity_expired')
      throw new ApiError(
        error.status,
        error.code,
        `Compaction ${action.id} expired with an unknown outcome. Inspect the session before reloading this page to start a new compaction.`,
      );
    throw error;
  } finally {
    action.observing = undefined;
  }
}

async function observeCompaction(
  sessionId: string,
  action: PendingCompaction,
  resumed: boolean,
): Promise<CompactionResult> {
  const strategy = action.strategy;
  async function submit(): Promise<CompactionReceipt> {
    try {
      return unwrap(
        await apiClient.PUT('/sessions/{session_id}/compactions/{action_id}', {
          params: { path: { session_id: sessionId, action_id: action.id } },
          body: strategy ? { strategy } : {},
        }),
      );
    } catch (error) {
      if (error instanceof ApiError && error.status < 500) {
        if (error.code !== 'identity_expired')
          pendingCompactions.delete(sessionId);
        throw error;
      }
      return readCompaction(sessionId, action.id);
    }
  }
  const url = `/sessions/${sessionId}/compactions/${action.id}`;
  let wake = () => {};
  let notified = false;
  const stopListening = onCompactionSettled(sessionId, url, () => {
    notified = true;
    wake();
  });
  try {
    let receipt: CompactionReceipt;
    if (resumed) {
      try {
        receipt = await readCompaction(sessionId, action.id);
      } catch (error) {
        if (!(
          error instanceof ApiError &&
          error.status === 404 &&
          error.code === 'compaction_unknown'
        ))
          throw error;
        receipt = await submit();
      }
    } else {
      receipt = await submit();
    }
    function validateReceipt(value: CompactionReceipt) {
      if (
        value.id !== action.id ||
        value.session_id !== sessionId ||
        !['running', 'completed', 'interrupted'].includes(value.state) ||
        (value.state === 'completed') !== !!value.result
      )
        throw new Error(
          'Invalid compaction receipt. Retry to resolve the same action.',
        );
    }
    validateReceipt(receipt);
    const deadline = Date.now() + 200_000;
    let delay = 200;
    while (receipt.state === 'running') {
      const remaining = deadline - Date.now();
      if (remaining <= 0)
        throw new Error(
          `Compaction ${action.id} is still unresolved. Retry to read the same action.`,
        );
      if (!notified) {
        // A followed session announces the settled action. A slow poll still
        // catches an interruption that sends no notice, such as when the
        // session's owner stops.
        const followed = hasSessionFollow(sessionId);
        await new Promise<void>((resolve) => {
          const timer = setTimeout(
            resolve,
            Math.min(followed ? FOLLOWED_COMPACTION_POLL : delay, remaining),
          );
          wake = () => {
            clearTimeout(timer);
            resolve();
          };
        });
        if (!followed) delay = Math.min(2000, delay * 2);
      }
      notified = false;
      receipt = await readCompaction(sessionId, action.id);
      validateReceipt(receipt);
    }
    if (pendingCompactions.get(sessionId) === action)
      pendingCompactions.delete(sessionId);
    if (receipt.state === 'interrupted' || !receipt.result)
      throw new Error(
        `Compaction ${action.id} was interrupted. Inspect context before starting another action.`,
      );
    return receipt.result;
  } finally {
    stopListening();
  }
}

/** Reloads a session's active extension composition so saved selection changes take effect. */
export async function reloadSession(
  sessionId: string,
  target: 'session' | 'models' | 'both' = 'session',
): Promise<components['schemas']['ReloadResult']> {
  return unwrap(
    await apiClient.POST('/sessions/{session_id}/reload', {
      params: { path: { session_id: sessionId } },
      body: { target },
    }),
  ) as components['schemas']['ReloadResult'];
}

/** The sessions a session started: its child agents, with their own status. */
export async function listChildren(
  sessionId: string,
  signal?: AbortSignal,
): Promise<Session[]> {
  const page = unwrap(
    await apiClient.GET('/sessions', {
      params: { query: { parent_id: sessionId, limit: 200 } },
      signal,
    }),
  );
  return page.items;
}

/** Every session a session started, its child agents and the root peers alike, with their own status. */
export async function listStarted(
  sessionId: string,
  signal?: AbortSignal,
): Promise<Session[]> {
  const page = unwrap(
    await apiClient.GET('/sessions', {
      params: { query: { started_by: sessionId, limit: 200 } },
      signal,
    }),
  );
  return page.items;
}

/** A whole family: the root session and every agent under it, however deep, with their own status. */
export async function listFamily(
  rootId: string,
  signal?: AbortSignal,
): Promise<Session[]> {
  const page = unwrap(
    await apiClient.GET('/sessions', {
      params: { query: { family_id: rootId, limit: 200 } },
      signal,
    }),
  );
  return page.items;
}

/**
 * Stored content fields of one or more entries (`id` or `id:field`), in one
 * walk: one request per byte budget rather than per entry. The route answers
 * a repeated selector twice, which would double its fields, so each is asked
 * for once.
 */
export async function readContentBatch(
  sessionId: string,
  specs: string[],
  signal?: AbortSignal,
): Promise<Map<string, Record<string, string>>> {
  const entries = [...new Set(specs)].join(',');
  const fields = new Map<string, Record<string, string>>();
  let next: string | null = null;
  do {
    const page: components['schemas']['EntryContentBatch'] = unwrap(
      await apiClient.GET('/sessions/{session_id}/history/content', {
        params: {
          path: { session_id: sessionId },
          query: {
            entries,
            ...(next ? { next } : {}),
          },
        },
        signal,
      }),
    );
    for (const part of page.parts) {
      const entry = fields.get(part.entry_id) ?? {};
      entry[part.field] = (entry[part.field] ?? '') + part.text;
      fields.set(part.entry_id, entry);
    }
    next = page.next;
  } while (next);
  return fields;
}

/**
 * Stops the session's running turn and any inputs waiting behind it, and
 * returns the ids of the inputs it cancelled. The daemon resolves the current
 * run and inputs when it handles the request.
 */
export async function interruptSession(sessionId: string): Promise<string[]> {
  const stopped = unwrap(
    await apiClient.POST('/sessions/{session_id}/interrupt', {
      params: { path: { session_id: sessionId } },
      body: {},
    }),
  );
  return stopped.cancelled_input_ids;
}

// Preserve unknown fields in the proof: a rejected request must not match a
// valid receipt merely because its unrecognized fields were discarded.
function normalizedPrompts(value: unknown): string | null {
  if (value == null) return 'null';
  if (typeof value !== 'object' || Array.isArray(value)) return null;
  const prompts = value as Record<string, unknown>;
  const sources = prompts.sources === undefined ? [] : prompts.sources;
  if (!Array.isArray(sources)) return null;
  if (
    sources.some(
      (source) =>
        source === null || typeof source !== 'object' || Array.isArray(source),
    )
  )
    return null;
  return JSON.stringify(
    {
      ...prompts,
      system: prompts.system ?? null,
      compaction: prompts.compaction ?? null,
      sources: sources.map((source) => ({
        ...source,
        workspace: source.workspace ?? null,
        id: source.id ?? null,
        revision: source.revision ?? null,
      })),
    },
    (_key, entry) =>
      entry !== null && typeof entry === 'object' && !Array.isArray(entry)
        ? Object.fromEntries(
            Object.entries(entry).sort(([a], [b]) => a.localeCompare(b)),
          )
        : entry,
  );
}

/** Starts a session in a folder; null choices take the defaults. */
export async function createSession(
  workspace: string,
  choice: Choice,
  sessionId = uuidv7(),
  prompts?: PromptSet,
  assistantName?: string | null,
): Promise<Session> {
  // If-None-Match makes the PUT a create: it never replaces a session.
  try {
    return unwrap(
      await apiClient.PUT('/sessions/{session_id}', {
        params: {
          path: { session_id: sessionId },
          header: { 'If-None-Match': '*' },
        },
        body: {
          kind: 'new',
          workspace,
          ...choice,
          ...(prompts !== undefined ? { prompts } : {}),
          ...(assistantName !== undefined
            ? { assistant_name: assistantName }
            : {}),
        },
      }),
    );
  } catch (error) {
    // A lost response may follow a committed creation. Never allocate another
    // identity or reuse an existing one without proving the submitted intent.
    const existing = await getSession(sessionId).catch(() => null);
    const submitted = existing?.creation?.submitted;
    const savedPrompts =
      submitted?.kind === 'new' ? normalizedPrompts(submitted.prompts) : null;
    const requestedPrompts = normalizedPrompts(prompts);
    if (
      existing &&
      submitted?.kind === 'new' &&
      !Object.hasOwn(submitted, 'persona') &&
      submitted.workspace === workspace &&
      submitted.name === null &&
      submitted.context_window == null &&
      submitted.provider_profile === choice.provider_profile &&
      submitted.model === choice.model &&
      submitted.effort === (choice.effort ?? null) &&
      (submitted.cyber_access ?? null) === (choice.cyber_access ?? null) &&
      savedPrompts !== null &&
      savedPrompts === requestedPrompts &&
      (submitted.assistant_name ?? null) === (assistantName ?? null)
    )
      return existing;
    throw error;
  }
}

/** A session's configuration and the validator a change sends back. */
export async function readSessionConfiguration(
  sessionId: string,
  signal?: AbortSignal,
): Promise<{ etag: string; value: SessionConfiguration }> {
  const result = await apiClient.GET('/sessions/{session_id}/configuration', {
    params: { path: { session_id: sessionId } },
    signal,
  });
  const value = unwrap(result);
  return { etag: result.response.headers.get('etag') ?? '', value };
}

export async function sessionTier(
  sessionId: string,
  signal?: AbortSignal,
): Promise<components['schemas']['SessionTier']> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/tier', {
      params: { path: { session_id: sessionId } },
      signal,
    }),
  );
}

export async function configureSession(
  sessionId: string,
  change: SessionConfigPatch,
  etag: string,
) {
  if (!etag)
    throw new Error('Read the session before changing its configuration.');
  try {
    const result = unwrap(
      await apiClient.PATCH('/sessions/{session_id}/configuration', {
        params: {
          path: { session_id: sessionId },
          header: { 'If-Match': etag },
        },
        body: change as components['schemas']['SessionPatch'],
      }),
    );
    return result.resource;
  } catch (error) {
    if (error instanceof ApiError && error.status === 412)
      throw new ApiError(
        412,
        error.code,
        'Session configuration changed. Review the current values and choose again.',
      );
    throw error;
  }
}
