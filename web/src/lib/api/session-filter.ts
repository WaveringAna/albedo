/** What a session query can ask of the daemon besides text: `is:worktree`, `-is:pinned`, `is:children`, `is:empty`, `wt` for worktree. */
export type SessionFilter = {
  worktree?: boolean;
  pinned?: boolean;
  archived?: boolean;
  children?: boolean;
  empty?: boolean;
};

export const DEFAULT_SESSION_FILTER = '-is:children -is:empty';
// Defaults from before children replaced worktrees in the saved preference.
const LEGACY_SESSION_FILTERS = ['-is:worktree', '-is:worktree -is:empty'];

/** A saved filter preference: old built-in defaults follow the current default. */
export function readSessionFilter(value: unknown): string {
  if (typeof value !== 'string') return DEFAULT_SESSION_FILTER;
  return LEGACY_SESSION_FILTERS.includes(value.trim())
    ? DEFAULT_SESSION_FILTER
    : value;
}

export type FilterSuggestion = {
  key: keyof SessionFilter;
  value: boolean;
  token: string;
  description: string;
};

export type FilterChip = {
  key: keyof SessionFilter;
  token: string;
  opposite: string;
  description: string;
  typed: boolean;
};

export type TokenMatch = {
  start: number;
  end: number;
  items: FilterSuggestion[];
};

const FIELDS: (keyof SessionFilter)[] = [
  'worktree',
  'pinned',
  'archived',
  'children',
  'empty',
];

const KEYS: Record<string, keyof SessionFilter> = {
  worktree: 'worktree',
  wt: 'worktree',
  pinned: 'pinned',
  archived: 'archived',
  children: 'children',
  empty: 'empty',
};

const DESCRIPTIONS: Record<string, string> = {
  'is:worktree': 'only worktrees',
  '-is:worktree': 'hide worktrees',
  'is:pinned': 'only pinned',
  '-is:pinned': 'hide pinned',
  'is:archived': 'only archived',
  '-is:archived': 'hide archived',
  'is:children': 'only child sessions',
  '-is:children': 'hide child sessions',
  'is:empty': 'only empty sessions',
  '-is:empty': 'hide empty sessions',
};

export const FILTER_SUGGESTIONS: FilterSuggestion[] = FIELDS.flatMap((key) => [
  {
    key,
    value: true,
    token: `is:${key}`,
    description: DESCRIPTIONS[`is:${key}`],
  },
  {
    key,
    value: false,
    token: `-is:${key}`,
    description: DESCRIPTIONS[`-is:${key}`],
  },
]);

export function parseToken(
  word: string,
): { key: keyof SessionFilter; value: boolean } | null {
  const token = /^(-?)is:(\w+)$/i.exec(word);
  const key = token && KEYS[token[2].toLowerCase()];
  return token && key ? { key, value: token[1] === '' } : null;
}

/** Extracts any filter tokens from `query`, returning the remaining words and parsed filter. */
export function parseQuery(query: string): {
  text: string;
  filter: SessionFilter;
} {
  const filter: SessionFilter = {};
  const words: string[] = [];
  for (const word of query.split(/\s+/).filter(Boolean)) {
    const parsed = parseToken(word);
    if (parsed) filter[parsed.key] = parsed.value;
    else words.push(word);
  }
  return { text: words.join(' '), filter };
}

/** Strips filter tokens completed before trailing whitespace, promoting them into `typed`. */
export function extractCompletedTokens(query: string): {
  query: string;
  filter: SessionFilter;
  changed: boolean;
} {
  const endsWithSpace = /\s$/.test(query);
  const parts = query.split(/(\s+)/);
  const filter: SessionFilter = {};
  let changed = false;
  const kept: string[] = [];
  for (let i = 0; i < parts.length; i++) {
    const part = parts[i];
    if (!part) continue;
    const isLastWord = i === parts.length - 1 && !endsWithSpace;
    const parsed = !isLastWord ? parseToken(part) : null;
    if (parsed) {
      filter[parsed.key] = parsed.value;
      changed = true;
      // Drop following whitespace separator so remaining text stays tidy.
      if (i + 1 < parts.length && /^\s+$/.test(parts[i + 1])) i++;
    } else {
      kept.push(part);
    }
  }
  return {
    query: changed ? kept.join('').replace(/^\s+/, '') : query,
    filter,
    changed,
  };
}

/** A typed filter over the defaults: a field the query names replaces the default's. */
export function overriding(
  defaults: SessionFilter,
  typed: SessionFilter,
): SessionFilter {
  return { ...defaults, ...typed };
}

export function sameFilter(a: SessionFilter, b: SessionFilter): boolean {
  return (
    a.worktree === b.worktree &&
    a.pinned === b.pinned &&
    a.archived === b.archived &&
    a.children === b.children &&
    a.empty === b.empty
  );
}

/** Whether the saved defaults still apply: only while the search box is empty and
 * the query does not ask for children, which the default hides. */
export function keepsDefaults(typed: SessionFilter, text: string): boolean {
  return text.trim() === '' && typed.children !== true;
}

/** The saved defaults a query is under, or none while its search is active. */
export function appliedDefaults(
  defaults: SessionFilter,
  typed: SessionFilter,
  text: string,
): SessionFilter {
  return keepsDefaults(typed, text) ? defaults : {};
}

/** The filter a query is under: the saved defaults when they apply, then the
 * tokens typed in the search. */
export function appliedFilter(
  defaults: SessionFilter,
  typed: SessionFilter,
  text: string,
): SessionFilter {
  return overriding(appliedDefaults(defaults, typed, text), typed);
}

/** Canonical cache key independent of token order. */
export function filterKey(filter: SessionFilter | null): string {
  if (!filter) return '';
  return FIELDS.map((key) => `${key}=${filter[key] ?? ''}`).join('&');
}

/** The active filter as chips: defaults stay subtle, typed overrides carry a clear control. */
export function activeChips(
  defaults: SessionFilter,
  typed: SessionFilter,
): FilterChip[] {
  const effective = overriding(defaults, typed);
  return FIELDS.flatMap((key) => {
    const value = effective[key];
    if (value === undefined) return [];
    const token = `${value ? '' : '-'}is:${key}`;
    const opposite = `${value ? '-' : ''}is:${key}`;
    return [
      {
        key,
        token,
        opposite,
        description: DESCRIPTIONS[token],
        typed: typed[key] !== undefined,
      },
    ];
  });
}

/** Clicking a typed chip clears it; clicking a default chip flips it. */
export function toggleChipState(
  typed: SessionFilter,
  chip: FilterChip,
): SessionFilter {
  const next = { ...typed };
  if (chip.typed) {
    delete next[chip.key];
  } else {
    const parsed = parseToken(chip.opposite);
    if (parsed) next[parsed.key] = parsed.value;
  }
  return next;
}

/** Selects or toggles one filter token from a menu against `typed` and `defaults`. */
export function selectTokenState(
  typed: SessionFilter,
  token: string,
  defaults: SessionFilter = {},
): SessionFilter {
  const parsed = parseToken(token);
  if (!parsed) return typed;
  const next = { ...typed };
  if (typed[parsed.key] === parsed.value) {
    delete next[parsed.key];
    return next;
  }
  if (typed[parsed.key] === undefined && defaults[parsed.key] === parsed.value)
    return typed;
  if (
    typed[parsed.key] !== undefined &&
    defaults[parsed.key] === parsed.value
  ) {
    delete next[parsed.key];
    return next;
  }
  next[parsed.key] = parsed.value;
  return next;
}

/** Filter token completions for the word at `cursor`, or null when the word is plain text or complete. */
export function suggestTokens(
  query: string,
  cursor = query.length,
): TokenMatch | null {
  const caret = Math.max(0, Math.min(cursor, query.length));
  let start = caret;
  while (start > 0 && !/\s/.test(query[start - 1])) start--;
  let end = caret;
  while (end < query.length && !/\s/.test(query[end])) end++;
  const word = query.slice(start, end).toLowerCase();
  if (!word || (!word.startsWith('-') && !word.startsWith('is'))) return null;
  if (FILTER_SUGGESTIONS.some((item) => item.token === word)) return null;
  const normalized =
    word === 'is:wt'
      ? 'is:worktree'
      : word === '-is:wt'
        ? '-is:worktree'
        : word;
  const items = FILTER_SUGGESTIONS.filter((item) =>
    item.token.startsWith(normalized),
  );
  return items.length ? { start, end, items } : null;
}

/** Strips the matched span `[start, end)` from `query` after its token moves into chips. */
export function removeMatchedWord(
  query: string,
  match: Pick<TokenMatch, 'start' | 'end'>,
): { query: string; cursor: number } {
  const before = query.slice(0, match.start);
  const after = query.slice(match.end);
  const cleanBefore = before.replace(/\s+$/, '');
  const cleanAfter = after.replace(/^\s+/, '');
  if (!cleanBefore) return { query: cleanAfter, cursor: 0 };
  if (!cleanAfter)
    return { query: cleanBefore + ' ', cursor: cleanBefore.length + 1 };
  return {
    query: `${cleanBefore} ${cleanAfter}`,
    cursor: cleanBefore.length + 1,
  };
}
