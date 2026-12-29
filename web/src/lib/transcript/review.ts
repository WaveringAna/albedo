import { processFile } from '@pierre/diffs';
import type { components } from '../api.gen';
import { readHistory, type HistoryEntry } from '../api';
import { hydrateAll } from '../workspace/content';

// The changes one turn made, read from its history: every tool call's trace
// records each file it changed with the unified diff (robot-docs/web.md).

export type Change = Omit<components['schemas']['FileDiff'], 'kind'> &
  Partial<Pick<components['schemas']['FileUnavailable'], 'reason'>>;

/** One file's changes in a turn, in the order they were made. */
export interface FileChanges {
  path: string;
  changes: Change[];
  added: number;
  removed: number;
}

/**
 * The turn's entries: from its first position until the next turn begins.
 * With `seek`, entries of other turns before it are skipped; without, the
 * first one ends the read, which is how a review asks what came since.
 */
export async function readTurn(
  sessionId: string,
  turnId: string,
  from: number,
  seek = true,
): Promise<HistoryEntry[]> {
  const turn: HistoryEntry[] = [];
  let after = from - 1;
  for (;;) {
    const page = await readHistory(sessionId, { after });
    for (const entry of page.items) {
      if (entry.position <= after) continue;
      if (entry.turn_id !== turnId) {
        if (turn.length || !seek) return turn;
        continue;
      }
      turn.push(entry);
    }
    if (!page.newer || !page.items.length) return turn;
    after = page.items.at(-1)!.position;
  }
}

/**
 * Every change the turn's tool calls recorded, grouped by file. `read` keeps
 * results already filled in, so a review that follows a running turn fetches
 * only the new ones.
 */
export async function turnChanges(
  entries: HistoryEntry[],
  read = new Map<string, HistoryEntry>(),
): Promise<FileChanges[]> {
  const tools = entries.filter(
    (entry) => entry.kind === 'tool' && entry.tool?.status !== 'running',
  );
  for (const full of await hydrateAll(
    tools.filter((entry) => !read.has(entry.id)),
  ))
    read.set(full.id, full);
  const results = tools.map((entry) => read.get(entry.id)!);
  const files = new Map<string, FileChanges>();
  for (const entry of results) {
    for (const part of entry.content) {
      if (part.kind !== 'trace') continue;
      const trace = part.trace;
      for (const change of trace.changes ?? []) {
        const file = files.get(change.path) ?? {
          path: change.path,
          changes: [],
          added: 0,
          removed: 0,
        };
        file.changes.push(
          change.kind === 'diff'
            ? change
            : {
                path: change.path,
                diff: '',
                added: 0,
                removed: 0,
                reason: change.reason,
              },
        );
        if (change.kind === 'diff') {
          file.added += change.added;
          file.removed += change.removed;
        }
        files.set(change.path, file);
      }
    }
  }
  return [...files.values()];
}

export type DiffLine =
  | { kind: 'hunk'; text: string }
  | {
      kind: 'add' | 'remove' | 'context';
      text: string;
      old: number | null;
      new: number | null;
    };

function lineText(line: string): string {
  return line.endsWith('\n') ? line.slice(0, -1) : line;
}

/** A unified diff as rows with both line numbers, skipping its file headers. */
export function parseDiff(diff: string): DiffLine[] {
  const firstHunk = diff.startsWith('@@ ') ? 0 : diff.indexOf('\n@@ ');
  if (firstHunk === -1) return [];
  const prefix = diff.slice(0, firstHunk);
  const patch = /^(?:diff |--- )/m.test(prefix)
    ? diff
    : `--- a/file\n+++ b/file\n${diff}`;
  const file = processFile(patch, { disableLineMatching: true });
  if (!file) return [];

  const lines: DiffLine[] = [];
  for (const hunk of file.hunks) {
    lines.push({ kind: 'hunk', text: (hunk.hunkContext ?? '').trim() });
    let old = hunk.deletionStart;
    let next = hunk.additionStart;
    for (const block of hunk.hunkContent) {
      if (block.type === 'context') {
        for (let i = 0; i < block.lines; i++) {
          lines.push({
            kind: 'context',
            text: lineText(file.additionLines[block.additionLineIndex + i]),
            old: old++,
            new: next++,
          });
        }
      } else {
        for (let i = 0; i < block.deletions; i++) {
          lines.push({
            kind: 'remove',
            text: lineText(file.deletionLines[block.deletionLineIndex + i]),
            old: old++,
            new: null,
          });
        }
        for (let i = 0; i < block.additions; i++) {
          lines.push({
            kind: 'add',
            text: lineText(file.additionLines[block.additionLineIndex + i]),
            old: null,
            new: next++,
          });
        }
      }
    }
  }
  return lines;
}
