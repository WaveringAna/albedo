import type { components } from '../api.gen';
import {
  apiClient,
  apiHome,
  type ApiHome,
  sessionTarget,
  unwrap,
  wrapFetch,
} from '../api/client';

export type Copy = components['schemas']['MeshReplica'] & {
  id: string;
  holder: string;
  home: ApiHome;
};
export type Asset = { blob?: string; name?: string; path?: string };
export type Item = {
  id: string;
  kind?: string;
  page_blob?: string;
  index?: number;
  content?: (components['schemas']['HistoryEntry']['content'][number] &
    Asset)[];
  title?: string;
  version?: number;
  files?: Asset[];
};

export async function replicaIndex(home: ApiHome, signal: AbortSignal) {
  return unwrap(
    await apiClient.GET('/server/mesh/replicas', {
      fetch: wrapFetch(home.apiFetch),
      signal,
      cache: 'no-store',
    }),
  );
}

export async function replicate(home: ApiHome, id: string, peers: string[]) {
  if (home !== apiHome(''))
    throw new Error('The home changed. Reopen this dialog.');
  if (sessionTarget(id).machine) throw new Error('Expected a local session');
  return unwrap(
    await apiClient.PUT('/server/mesh/replication/{session}', {
      fetch: wrapFetch(home.apiFetch),
      params: { path: { session: id } },
      body: { peers },
      redirect: 'error',
      signal: AbortSignal.timeout(15000),
    }),
  );
}

async function read(
  copy: Copy,
  query: { offset: number; blob?: string; view?: 'artifacts' },
  signal: AbortSignal,
) {
  const { owner, session } = copy;
  if (copy.home !== apiHome(copy.holder))
    throw new Error('The holding machine changed');
  const page = unwrap(
    await apiClient.GET('/server/mesh/replicas/{owner}/{session}', {
      fetch: wrapFetch(copy.home.apiFetch),
      params: { path: { owner, session }, query },
      signal: AbortSignal.any([signal, AbortSignal.timeout(15000)]),
      cache: 'no-store',
    }),
  );
  signal.throwIfAborted();
  if (copy.home !== apiHome(copy.holder))
    throw new Error('The holding machine changed');
  if (
    page.read_only !== true ||
    page.owner !== owner ||
    page.session !== session
  )
    throw new Error('Unexpected saved session');
  if (page.synced_at !== copy.synced_at || page.high_water !== copy.high_water)
    throw new Error('The saved copy changed. Waiting for the updated list.');
  return page;
}

export async function readPage(
  copy: Copy,
  offset: number,
  artifacts: boolean,
  signal: AbortSignal,
) {
  const { items, next } = await read(
    copy,
    { offset, view: artifacts ? 'artifacts' : undefined },
    signal,
  );
  if (!Array.isArray(items) || items.length > 100)
    throw new Error('Invalid saved page');
  if (next !== null && (!items.length || next !== offset + items.length))
    throw new Error('Invalid saved page offset');
  return { items: items as Item[], next };
}

// The replica service stores at most 32 MiB per reference or attachment.
export async function readBlob(copy: Copy, blob: string, signal: AbortSignal) {
  if (!/^[0-9a-f]{64}$/.test(blob)) throw new Error('Invalid saved file');
  let offset = 0;
  const chunks: Uint8Array<ArrayBuffer>[] = [];
  for (;;) {
    const { data, next } = await read(copy, { offset, blob }, signal);
    if (typeof data !== 'string') throw new Error('Missing saved data');
    const bytes = Uint8Array.from(atob(data), (c) => c.charCodeAt(0));
    if (bytes.length > 32768) throw new Error('Oversize saved file chunk');
    offset += bytes.length;
    if (offset > 32 * 1024 * 1024) throw new Error('Saved file too large');
    chunks.push(bytes);
    if (next === null)
      return new Blob(chunks, { type: 'application/octet-stream' });
    if (next !== offset || bytes.length !== 32768)
      throw new Error('Invalid saved file offset');
  }
}

export async function readItem(
  copy: Copy,
  stub: Item,
  signal: AbortSignal,
): Promise<Item> {
  if (!stub.page_blob || stub.index === undefined)
    throw new Error('Missing saved entry');
  const page = await readBlob(copy, stub.page_blob, signal);
  const rows = JSON.parse(await page.text());
  const row: Item | undefined = Array.isArray(rows)
    ? rows[stub.index]
    : undefined;
  if (!row || row.id !== stub.id || row.page_blob)
    throw new Error('Unexpected saved entry');
  return row;
}
