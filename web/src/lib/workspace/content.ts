import { readContentBatch, type ContentPart, type HistoryEntry } from '../api';

export function storedRef(part: ContentPart) {
  return part.kind === 'reference' && !part.reference.field.startsWith('image-')
    ? part.reference
    : null;
}

/** The batch content route takes at most this many selectors a read. */
const BATCH = 200;
const contentRoute = /^\/sessions\/([^/]+)\/history\/content\?entries=([^&]+)$/;

/** A reference's session and its `id:field` selector on the batch content route. */
function contentRef(
  url: string,
): { session: string; entryId: string; spec: string } | null {
  const match = contentRoute.exec(url);
  if (!match) return null;
  const spec = decodeURIComponent(match[2]);
  return { session: match[1], entryId: spec.split(':')[0], spec };
}

/**
 * A stored JSON field as its part, or as its text when it does not parse (a
 * reference the batch read left out reads as ''): one bad field must not keep
 * the rest of the page from showing.
 */
function stored(field: string, raw: string): ContentPart {
  try {
    const value = JSON.parse(raw);
    return field === 'trace'
      ? { kind: 'trace', trace: value }
      : { kind: 'json', field, value };
  } catch {
    return { kind: 'text', text: raw };
  }
}

/**
 * Replaces the entries' references with the content they name, in order:
 * every reference is read through the batch content route by `(entry_id, field)`,
 * one walk per session and 200 selectors.
 */
export async function hydrateAll(
  entries: HistoryEntry[],
  signal?: AbortSignal,
  tracesOnly = false,
): Promise<HistoryEntry[]> {
  const bySession = new Map<string, Set<string>>();
  for (const entry of entries) {
    for (const part of entry.content) {
      const ref = storedRef(part);
      if (!ref || (tracesOnly && ref.field !== 'trace')) continue;
      const parsed = contentRef(ref.url);
      if (!parsed) continue;
      let specs = bySession.get(parsed.session);
      if (!specs) {
        specs = new Set();
        bySession.set(parsed.session, specs);
      }
      specs.add(parsed.spec);
    }
  }
  const loaded = new Map<string, Record<string, string>>();
  const reads: Promise<void>[] = [];
  for (const [session, specSet] of bySession) {
    const specs = [...specSet];
    for (let start = 0; start < specs.length; start += BATCH) {
      const chunk = specs.slice(start, start + BATCH);
      reads.push(
        readContentBatch(session, chunk, signal).then((fields) => {
          for (const [entryId, entryFields] of fields) {
            const key = `${session}:${entryId}`;
            loaded.set(key, { ...(loaded.get(key) ?? {}), ...entryFields });
          }
        }),
      );
    }
  }
  await Promise.all(reads);
  return entries.map((entry) => {
    if (!entry.content.some(storedRef))
      return { ...entry, content_complete: true };
    const content = entry.content.map((part): ContentPart => {
      const ref = storedRef(part);
      if (!ref || (tracesOnly && ref.field !== 'trace')) return part;
      const { url, field } = ref;
      const parsed = contentRef(url);
      const raw = parsed
        ? (loaded.get(`${parsed.session}:${parsed.entryId}`)?.[field] ?? '')
        : '';
      return field === 'text'
        ? { kind: 'text', text: raw }
        : stored(field, raw);
    });
    return { ...entry, content, content_complete: !content.some(storedRef) };
  });
}
