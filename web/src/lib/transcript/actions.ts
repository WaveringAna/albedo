import type { IconName } from '../ui/foundation/icons';
import { namer, oneLine, type Trace } from './burst';

const GLYPH: Record<string, IconName> = {
  web: 'trace-web',
  mcp: 'trace-mcp',
  search: 'search',
  read: 'trace-read',
  list: 'trace-read',
  edit: 'trace-edit',
  run: 'terminal',
  artifact: 'trace-artifact',
  skill: 'trace-skill',
  display: 'eye',
  cua: 'trace-cua',
};

export function actionIcon(kind: string): IconName {
  return GLYPH[kind] ?? 'code';
}

type Kind = Trace['activities'][number]['kind'] | 'edit';

// Source calls are hints, not a log. Only name a binding when it matches
// an observed effect, and don't guess between two possible bindings.
const bindings: Partial<Record<Kind, string[]>> = {
  search: ['files.find'],
  read: ['files.read', 'files.cat'],
  list: ['files.ls', 'files.paths'],
  edit: ['files.edit', 'files.write'],
  web: ['web_search'],
  skill: ['skills.read'],
};

function actionName(kind: Kind, calls: string[] | undefined) {
  const choices = bindings[kind];
  if (!choices || !calls) return kind;
  const matches = choices.filter((name) => calls.includes(name));
  return matches.length === 1 ? matches[0] : kind;
}

/**
 * What a cell says it is for, with the code left under its title comment.
 * Null for a cell that opens with code. Until the code is read, the title is
 * taken as the intent. A title cut short keeps its comment in the code.
 */
export function cellIntent(
  title: string | null | undefined,
  code: string | null,
): { text: string; code: string | null } | null {
  if (!title) return null;
  if (code === null) return { text: title, code };
  const [, comment, rest] = code.match(/^\s*#+([^\n]*)([^]*)$/) ?? [];
  if (comment === undefined) return null;
  const whole = comment.trim() === title;
  return { text: title, code: whole ? rest.replace(/^\s*\n/, '') : code };
}

/** The icon for a cell's main work: an edit, then a command, then the first. */
export function leadIcon(actions: { kind: string }[]): IconName {
  const lead =
    actions.find(({ kind }) => kind === 'edit') ??
    actions.find(({ kind }) => kind === 'run') ??
    actions[0];
  return actionIcon(lead?.kind ?? 'code');
}

/** One row per kind of work in a cell, in order of first appearance. */
export function cellActions(trace: Trace, workspace: string) {
  const relative = namer(workspace);
  const { activities = [], changes = [] } = trace;
  const edited = new Set(changes.map((change) => relative(change.path)));
  const groups = new Map<Kind, string[]>();
  function add(kind: Kind, target: string) {
    const group = groups.get(kind);
    if (group) group.push(target);
    else groups.set(kind, [target]);
  }
  for (const { kind, target } of activities) {
    if (kind === 'read' && edited.has(relative(target))) continue;
    add(
      kind,
      kind === 'read' || kind === 'list' ? relative(target) : oneLine(target),
    );
  }
  for (const path of edited) add('edit', path);
  return Array.from(groups, ([kind, targets]) => ({
    kind,
    icon: actionIcon(kind),
    name: actionName(kind, trace.calls),
    summary: targets.join(', '),
  }));
}
