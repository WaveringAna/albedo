import createClient, { type Middleware } from 'openapi-fetch';
import type { paths } from '../api.gen';
import {
  apiFetch,
  apiHome,
  type ApiHome,
  gatewayPath,
  sessionKey,
  sessionTarget,
} from './transport';

export { apiHome, type ApiHome, gatewayPath, sessionKey, sessionTarget };

/** For operations without a session path, bind this request to the chosen home. */
export function atHome(machine = '') {
  return machine ? { fetch: wrapFetch(apiHome(machine).apiFetch) } : {};
}

const activeSessionFollows = new Map<string, number>();
const compactionWaiters = new Map<
  string,
  Set<{ url: string; wake: () => void }>
>();

export function setSessionFollowActive(
  sessionId: string,
  connected: boolean,
): void {
  const count = activeSessionFollows.get(sessionId) ?? 0;
  const next = connected ? count + 1 : Math.max(0, count - 1);
  if (next === 0) activeSessionFollows.delete(sessionId);
  else activeSessionFollows.set(sessionId, next);
}

export function reportCompactionSettled(sessionId: string, url?: string): void {
  const waiters = compactionWaiters.get(sessionId);
  if (!waiters) return;
  for (const waiter of waiters) {
    if (!url || waiter.url === url) waiter.wake();
  }
}

export function hasSessionFollow(sessionId: string): boolean {
  return (activeSessionFollows.get(sessionId) ?? 0) > 0;
}

export function onCompactionSettled(
  sessionId: string,
  url: string,
  wake: () => void,
): () => void {
  let waiters = compactionWaiters.get(sessionId);
  if (!waiters) {
    waiters = new Set();
    compactionWaiters.set(sessionId, waiters);
  }
  const entry = { url, wake };
  waiters.add(entry);
  return () => {
    waiters.delete(entry);
    if (waiters.size === 0) compactionWaiters.delete(sessionId);
  };
}

type SettingsRevisionObserver = (group: string, etag: string) => void;
const settingsRevisionObservers = new Set<SettingsRevisionObserver>();
const catalogInvalidators = new Set<() => void>();

export function onCatalogInvalidated(listener: () => void): () => void {
  catalogInvalidators.add(listener);
  return () => {
    catalogInvalidators.delete(listener);
  };
}

function invalidateCatalog(): void {
  for (const listener of catalogInvalidators) listener();
}

export function observeSettingsRevisions(
  observer: SettingsRevisionObserver,
): () => void {
  settingsRevisionObservers.add(observer);
  return () => {
    settingsRevisionObservers.delete(observer);
  };
}

export function reportSettingsRevision(group: string, etag: string): void {
  for (const observer of settingsRevisionObservers) observer(group, etag);
}

export interface Page<T> {
  items: T[];
  next: string | null;
}

export class ApiError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    message: string,
  ) {
    super(message);
  }
}

/** Sends an `/api` request; `apiFetch` sends it over the page's connection. */
export type Fetch = (url: string, init: RequestInit) => Promise<Response>;

// Keep relative `/api/...` paths and raw string/Blob bodies intact across
// Node tests (which have no `location`), Firefox (which lacks `Request.body`),
// and the paired iroh transport (whose Fetch expects a string path + init).
class ApiRequest {
  readonly url: string;
  readonly method: string;
  readonly headers: Headers;
  readonly body: BodyInit | undefined;
  readonly signal: AbortSignal | undefined;
  readonly init: RequestInit;

  constructor(url: string, init: RequestInit = {}) {
    this.url = url;
    this.method = (init.method ?? 'GET').toUpperCase();
    this.headers = new Headers(init.headers);
    this.body = init.body ?? undefined;
    this.signal = init.signal ?? undefined;
    this.init = init;
  }
}

function normalizeHeaders(
  raw: Headers | undefined,
  fakeLength: boolean,
): Headers {
  if (raw && typeof raw.get === 'function') {
    if (!fakeLength || raw.get('content-length') !== null) return raw;
    return {
      get: (name: string) =>
        name.toLowerCase() === 'content-length' ? '1' : raw.get(name),
      has: (name: string) =>
        name.toLowerCase() === 'content-length' ||
        (typeof raw.has === 'function'
          ? raw.has(name)
          : raw.get(name) !== null),
    } as unknown as Headers;
  }
  const headers = new Headers(raw);
  if (fakeLength && !headers.has('content-length')) {
    headers.set('content-length', '1');
  }
  return headers;
}

function normalizeResponse(response: Response): Response {
  const hasText = typeof response.text === 'function';
  if (response.headers && hasText) return response;
  return Object.assign(Object.create(response), {
    // Let openapi-fetch call response.json() on json-only test mocks so
    // reference identity from mock json() is preserved.
    headers: normalizeHeaders(response.headers, !hasText),
    ...(hasText
      ? {}
      : {
          text: async () => {
            const json = await response.json();
            return json === undefined ? '' : JSON.stringify(json);
          },
        }),
  });
}

export function wrapFetch(fn: Fetch): (input: Request) => Promise<Response> {
  return async (input) => {
    const req = input as unknown as ApiRequest;
    const init: RequestInit = {
      ...req.init,
      method: req.method,
      headers: Object.fromEntries(req.headers.entries()),
      ...(req.body !== undefined ? { body: req.body } : {}),
      ...(req.signal ? { signal: req.signal } : {}),
    };
    return normalizeResponse(await fn(req.url, init));
  };
}

const middleware: Middleware = {
  onRequest({ request }) {
    if (
      request.method === 'PATCH' &&
      request.headers.get('content-type') === 'application/json'
    ) {
      request.headers.set('content-type', 'application/merge-patch+json');
    }
  },
  onResponse({ request, response }) {
    const path = request.url.split('?')[0].slice('/api'.length);
    if (
      response.ok &&
      request.method !== 'GET' &&
      request.method !== 'HEAD' &&
      (path.startsWith('/settings') ||
        path.startsWith('/auth') ||
        path.endsWith('/reload'))
    ) {
      invalidateCatalog();
    }
  },
};

export const apiClient = createClient<paths, 'application/json'>({
  baseUrl: '/api',
  headers: { accept: 'application/json' },
  Request: ApiRequest as unknown as typeof Request,
  fetch: wrapFetch(apiFetch),
  bodySerializer: (body: unknown) =>
    body instanceof Blob ? (body as unknown as string) : JSON.stringify(body),
});
apiClient.use(middleware);

// The daemon answers problems as RFC 9457 bodies; `albedo web` uses {error}.
export function apiProblem(response: Response, body?: unknown): ApiError {
  const record =
    body && typeof body === 'object' ? (body as Record<string, unknown>) : {};
  const problem = (
    record.error && typeof record.error === 'object' ? record.error : record
  ) as Record<string, unknown>;
  return new ApiError(
    response.status,
    typeof problem.code === 'string' ? problem.code : 'http_error',
    typeof problem.detail === 'string'
      ? problem.detail
      : typeof problem.title === 'string'
        ? problem.title
        : typeof problem.message === 'string'
          ? problem.message
          : response.statusText,
  );
}

export function unwrap<T>(result: {
  data?: T;
  error?: unknown;
  response: Response;
}): T {
  if (result.error !== undefined || !result.response.ok)
    throw apiProblem(result.response, result.error);
  return result.data as T;
}

type RawOptions = {
  query?: Record<string, unknown>;
  headers?: Record<string, string>;
  body?: unknown;
  signal?: AbortSignal;
  machine?: string;
};

export async function requestRaw<T>(
  method: string,
  path: string,
  init: RawOptions = {},
): Promise<{ data: T; response: Response }> {
  const result = await apiClient.request(
    method.toLowerCase() as 'get',
    // Any GET path with query parameters types the untyped call.
    path as '/usage/quota/history',
    {
      ...atHome(init.machine),
      ...(init.query ? { params: { query: init.query } } : {}),
      ...(init.headers ? { headers: init.headers } : {}),
      ...(init.body !== undefined ? { body: init.body as never } : {}),
      ...(init.signal ? { signal: init.signal } : {}),
    },
  );
  return { data: unwrap(result) as T, response: result.response };
}

export async function readETag(
  call: Promise<{
    data?: ReadableStream<Uint8Array> | null;
    error?: unknown;
    response: Response;
  }>,
): Promise<string | null> {
  const result = await call;
  const body = unwrap(result);
  // These callers only need the validator. Release the response stream even
  // when a transport waits for the reader before pulling any body bytes.
  void body?.cancel().catch(() => {});
  return result.response.headers.get('etag');
}

/** Sends an arbitrary `/api` operation path (such as a declared slash-command binding). */
export async function sendRaw(
  method: string,
  path: string,
  init: RawOptions = {},
): Promise<unknown> {
  const { data } = await requestRaw(method, path, init);
  return data ?? null;
}

/**
 * Puts text on the clipboard. Over plain http from another device the page
 * is not a secure context and has no Clipboard API, so it falls back to the
 * older copy command.
 */
export async function copyText(text: string): Promise<void> {
  if (navigator.clipboard) return navigator.clipboard.writeText(text);
  const field = Object.assign(document.createElement('textarea'), {
    value: text,
  });
  field.style.cssText = 'position:fixed;opacity:0';
  document.body.append(field);
  field.select();
  const copied = document.execCommand('copy');
  field.remove();
  if (!copied) throw new Error('copying is not available here');
}

/** A UUIDv7: the daemon keys inputs by one, so a retried send is the same send. */
export function uuidv7(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  let time = Date.now();
  for (let i = 5; i >= 0; i--) {
    bytes[i] = time % 256;
    time = Math.floor(time / 256);
  }
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = [...bytes]
    .map((byte) => byte.toString(16).padStart(2, '0'))
    .join('');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

const capabilities = new WeakMap<ApiHome, Promise<Record<string, number>>>();

/** Share one read per home. A failed read is tried again next time. */
function readCapabilities(machine: string) {
  const home = apiHome(machine);
  const cached = capabilities.get(home);
  if (cached) return cached;
  const read = apiClient
    .GET('/server', atHome(machine))
    .then(unwrap)
    .then(
      (server) => server.capabilities,
      (error) => {
        capabilities.delete(home);
        throw error;
      },
    );
  capabilities.set(home, read);
  return read;
}

/** Whether the daemon's `name` capability is at least `version`; false when it cannot be read. */
function supports(
  machine: string,
  name: string,
  version: number,
): Promise<boolean> {
  return readCapabilities(machine).then(
    (found) => (found[name] ?? 0) >= version,
    () => false,
  );
}

export const sideQuestionsSupported = (machine = '') =>
  supports(machine, 'side_questions', 2);

export const statsSupported = () => supports('', 'stats', 1);

/** The API digest the daemon reports, or null when it predates the field. */
export async function readApiDigest(
  signal?: AbortSignal,
): Promise<string | null> {
  const server = unwrap(await apiClient.GET('/server', { signal }));
  return server.api_digest ?? null;
}
