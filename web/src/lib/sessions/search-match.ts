/** How far into an excerpt its first match may sit before the text ahead of it is cut. */
const LEAD = 28;

type Matched = { search_match?: string };
type Segment = { text: string; hit: boolean };

/** `query` as a literal, ignoring case; any run of white space stands for another. */
function literal(query: string): RegExp | null {
  const words = query.trim().split(/\s+/u).filter(Boolean);
  if (!words.length) return null;
  return new RegExp(
    words
      .map((word) => word.replace(/[\\^$.*+?()[\]{}|/]/g, '\\$&'))
      .join('\\s+'),
    'giu',
  );
}

/** A transcript excerpt on one line, cut to start near its first match, with each match marked. */
export function excerpt(match: string, query: string): Segment[] {
  let text = match.replace(/\s+/gu, ' ').trim();
  const pattern = literal(query);
  const first = pattern ? text.search(pattern) : -1;
  if (!pattern || first < 0) return [{ text, hit: false }];
  if (first > LEAD) {
    const space = text.indexOf(' ', first - LEAD);
    let cut = space >= 0 && space < first ? space + 1 : first - LEAD;
    // Never start on the second half of a surrogate pair.
    if (/[\uDC00-\uDFFF]/.test(text[cut])) cut++;
    // The word joiner keeps the ellipsis on the line of a long unbroken word.
    text = `…\u2060${text.slice(cut)}`;
  }
  const out: Segment[] = [];
  let end = 0;
  for (const found of text.matchAll(pattern)) {
    if (found.index > end)
      out.push({ text: text.slice(end, found.index), hit: false });
    out.push({ text: found[0], hit: true });
    end = found.index + found[0].length;
  }
  if (end < text.length) out.push({ text: text.slice(end), hit: false });
  return out;
}

/**
 * `ranked`, then the sessions only their transcript matched, in the daemon's
 * order. While `items` still answer an older query, only excerpts that hold
 * `query` too are kept.
 */
export function withTranscriptMatches<T extends Matched>(
  ranked: T[],
  items: T[],
  query: string,
  current: boolean,
): T[] {
  const named = new Set(ranked);
  const holds = (match: string) =>
    excerpt(match, query).some((segment) => segment.hit);
  return [
    ...ranked,
    ...items.filter(
      (item) =>
        item.search_match &&
        !named.has(item) &&
        (current || holds(item.search_match)),
    ),
  ];
}
