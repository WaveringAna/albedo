import type { ExportCategory, ExportFinding } from '../../api';

// A redacted trace row for reading: its type and each piece of text in it,
// with the redactions marked. A finding names a string by JSON Pointer and
// counts Unicode scalars of its value, so each is placed on the decoded
// string itself.

export interface Segment {
  text: string;
  category: ExportCategory | null;
}

export interface Part {
  /** Where the text sits in the row, such as `arguments / command`; empty for the row's own text. */
  label: Segment[];
  text: Segment[];
}

export interface ReadableRow {
  kind: string;
  parts: Part[];
  /** Redactions of this row that no part shows. */
  missed: number;
}

/** What a row says about itself: ids, times and counts, which albedo writes and nobody typed. */
const STRUCTURE = new Set([
  'type',
  'position',
  'at',
  'turn_id',
  'input_id',
  'request_id',
  'first_sent_by',
  'call_id',
  'thought_ms',
  'phase',
  'usage',
  'started_at',
  'finished_at',
  'kind',
  'outcome',
  'status',
  'failed',
  'source',
  'effort',
]);

/** `text` cut at the findings, which count its Unicode scalars. */
function cut(text: string, findings: ExportFinding[]): Segment[] {
  if (!findings.length) return [{ text, category: null }];
  const scalars = Array.from(text);
  const out: Segment[] = [];
  let at = 0;
  for (const finding of [...findings].sort((a, b) => a.start - b.start)) {
    const start = Math.max(at, finding.start);
    if (finding.end <= start) continue;
    if (start > at)
      out.push({ text: scalars.slice(at, start).join(''), category: null });
    out.push({
      text: scalars.slice(start, finding.end).join(''),
      category: finding.category,
    });
    at = finding.end;
  }
  if (at < scalars.length)
    out.push({ text: scalars.slice(at).join(''), category: null });
  return out;
}

/** The row's readable parts, or its raw text when it is only a piece of a row. */
export function readable(
  text: string,
  whole: boolean,
  findings: ExportFinding[],
): ReadableRow {
  const raw = {
    kind: whole ? 'row' : 'part of a long row',
    parts: [{ label: [], text: [{ text, category: null }] }],
    missed: findings.length,
  };
  if (!whole) return raw;
  let row: unknown;
  try {
    row = JSON.parse(text);
  } catch {
    return raw;
  }
  if (!row || typeof row !== 'object' || Array.isArray(row)) return raw;

  const parts: Part[] = [];
  let placed = 0;
  const of = (path: string, target: ExportFinding['target']) => {
    const found = findings.filter(
      (finding) => finding.path === path && finding.target === target,
    );
    placed += found.length;
    return found;
  };
  const walk = (value: unknown, path: string, label: Segment[]) => {
    if (value && typeof value === 'object') {
      const list = Array.isArray(value);
      for (const [name, inner] of Object.entries(value)) {
        const child = `${path}/${name.replaceAll('~', '~0').replaceAll('/', '~1')}`;
        const key = list
          ? [{ text: String(Number(name) + 1), category: null }]
          : cut(name, of(child, 'key'));
        walk(
          inner,
          child,
          label.length
            ? [...label, { text: ' / ', category: null }, ...key]
            : key,
        );
      }
      if (Object.keys(value).length) return;
    }
    parts.push({
      label,
      text:
        typeof value === 'string'
          ? cut(value, of(path, 'value'))
          : [{ text: JSON.stringify(value), category: null }],
    });
  };
  const fields = row as Record<string, unknown>;
  for (const [name, value] of Object.entries(fields)) {
    if (STRUCTURE.has(name)) continue;
    walk(
      value,
      `/${name}`,
      name === 'text'
        ? []
        : [{ text: name.replaceAll('_', ' '), category: null }],
    );
  }
  return {
    kind: String(fields.type ?? 'row').replaceAll('_', ' '),
    parts,
    missed: findings.length - placed,
  };
}
