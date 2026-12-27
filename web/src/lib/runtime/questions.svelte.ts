import {
  answerQuestionSet,
  dismissQuestionSet,
  listSessionQuestions,
  replyToSuggestion,
  startSuggestion,
  type QuestionItem,
  type QuestionSet,
} from '../api';

export interface QuestionDraft {
  selected: number[];
  custom: string;
  useCustom: boolean;
  /** Sent beside the answer, or alone when nothing is chosen. */
  note: string;
}

function emptyDraft(): QuestionDraft {
  return { selected: [], custom: '', useCustom: false, note: '' };
}

export function buildAnswerPayload(
  set: QuestionSet,
  drafts: Record<string, QuestionDraft> | undefined,
): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const q of set.questions) {
    const dr = drafts?.[q.id] ?? emptyDraft();
    const custom = dr.custom.trim();
    if (q.options.length === 0) {
      out[q.id] = custom || null;
      continue;
    }
    const note = dr.note.trim();
    if (q.multi) {
      const selected = dr.selected
        .filter((i) => i >= 0 && i < q.options.length)
        .map((i) => q.options[i].label);
      out[q.id] =
        selected.length > 0 || custom || note
          ? { selected, custom, note }
          : null;
      continue;
    }
    if (dr.useCustom && custom) {
      out[q.id] = { selected: [], custom, note };
    } else if (
      dr.selected.length > 0 &&
      dr.selected[0] >= 0 &&
      dr.selected[0] < q.options.length
    ) {
      out[q.id] = {
        selected: [q.options[dr.selected[0]].label],
        custom: '',
        note,
      };
    } else {
      out[q.id] = note ? { selected: [], custom: '', note } : null;
    }
  }
  return out;
}

export function isDraftAnswered(
  q: QuestionItem,
  draft: QuestionDraft | undefined,
): boolean {
  if (!draft) return false;
  const custom = draft.custom.trim();
  if (q.options.length === 0) return custom.length > 0;
  if (draft.note.trim()) return true;
  if (q.multi) return draft.selected.length > 0 || custom.length > 0;
  return draft.selected.length > 0 || (draft.useCustom && custom.length > 0);
}

export class SessionQuestions {
  sets = $state<QuestionSet[]>([]);
  activeSetId = $state<string | null>(null);
  activeIdx = $state(0);
  collapsed = $state(false);
  submitting = $state(false);
  /** Suggestions asked for here and not yet answered, as `set:index`. */
  starting = $state<string[]>([]);
  error = $state('');
  drafts = $state<Record<string, Record<string, QuestionDraft>>>({});
  #reqGen = 0;
  #enabled = false;
  #requested = false;
  #abort: AbortController | null = null;
  #seen = new Set<string>();

  constructor(readonly sessionId: string) {}

  get activeSet(): QuestionSet | null {
    if (this.sets.length === 0) return null;
    return (
      this.sets.find((s) => s.id === this.activeSetId) ?? this.sets[0] ?? null
    );
  }

  /** Whether a set is open, so a settle heard only as a message is checked. */
  get waiting(): boolean {
    return this.sets.length > 0;
  }

  draft(setId: string, qId: string): QuestionDraft {
    return this.drafts[setId]?.[qId] ?? emptyDraft();
  }

  #setDraft(setId: string, qId: string, next: QuestionDraft) {
    this.drafts = {
      ...this.drafts,
      [setId]: {
        ...(this.drafts[setId] ?? {}),
        [qId]: next,
      },
    };
  }

  isAnswered(setId: string, q: QuestionItem): boolean {
    return isDraftAnswered(q, this.drafts[setId]?.[q.id]);
  }

  answeredCount(set: QuestionSet): number {
    return set.questions.filter((q) => this.isAnswered(set.id, q)).length;
  }

  selectSet(setId: string) {
    if (this.activeSetId === setId) return;
    this.activeSetId = setId;
    this.activeIdx = 0;
    this.error = '';
  }

  pickOption(setId: string, q: QuestionItem, idx: number) {
    if (idx < 0 || idx >= q.options.length) return;
    const cur = this.draft(setId, q.id);
    if (q.multi) {
      const has = cur.selected.includes(idx);
      const selected = has
        ? cur.selected.filter((i) => i !== idx)
        : [...cur.selected, idx].sort((a, b) => a - b);
      this.#setDraft(setId, q.id, { ...cur, selected });
      return;
    }
    if (cur.selected[0] === idx && !cur.useCustom) {
      this.#setDraft(setId, q.id, { ...cur, selected: [], useCustom: false });
    } else {
      this.#setDraft(setId, q.id, {
        ...cur,
        selected: [idx],
        useCustom: false,
      });
    }
  }

  activateCustom(setId: string, q: QuestionItem) {
    const cur = this.draft(setId, q.id);
    if (!q.multi && q.options.length > 0) {
      this.#setDraft(setId, q.id, { ...cur, selected: [], useCustom: true });
    }
  }

  setCustom(setId: string, q: QuestionItem, value: string) {
    const cur = this.draft(setId, q.id);
    if (!q.multi && q.options.length > 0) {
      const hasText = value.trim().length > 0;
      this.#setDraft(setId, q.id, {
        ...cur,
        selected: hasText ? [] : cur.selected,
        custom: value,
        useCustom: hasText || cur.useCustom,
      });
      return;
    }
    this.#setDraft(setId, q.id, { ...cur, custom: value });
  }

  /** The note on question `key`, or on the suggestion at index `key`. */
  setNote(setId: string, key: string, note: string) {
    this.#setDraft(setId, key, { ...this.draft(setId, key), note });
  }

  clearQuestion(setId: string, qId: string) {
    this.#setDraft(setId, qId, emptyDraft());
  }

  setEnabled(enabled: boolean) {
    this.#enabled = enabled;
    if (!enabled) {
      ++this.#reqGen;
      this.#abort?.abort();
      this.sets = [];
      this.error = '';
    } else if (this.#requested) void this.refresh();
  }

  async refresh(forceOpen = false): Promise<void> {
    this.#requested = true;
    if (!this.#enabled) return;
    this.#abort?.abort();
    const controller = new AbortController();
    this.#abort = controller;
    const gen = ++this.#reqGen;
    try {
      const result = await listSessionQuestions(
        this.sessionId,
        'open',
        controller.signal,
      );
      if (gen !== this.#reqGen) return;
      const next = result.sets ?? [];
      let hasNewBlocking = false;
      const alive = new Set<string>();
      for (const s of next) {
        alive.add(s.id);
        if (!this.#seen.has(s.id)) {
          this.#seen.add(s.id);
          if (s.blocking) hasNewBlocking = true;
        }
      }
      // Prune drafts for settled sets.
      const pruned: Record<string, Record<string, QuestionDraft>> = {};
      for (const [id, byQ] of Object.entries(this.drafts)) {
        if (alive.has(id)) pruned[id] = byQ;
      }
      this.drafts = pruned;
      this.sets = next;

      if (next.length === 0) {
        this.activeSetId = null;
        this.activeIdx = 0;
        this.collapsed = false;
        this.error = '';
        return;
      }

      if (!this.activeSetId || !alive.has(this.activeSetId)) {
        this.activeSetId = next[0].id;
        this.activeIdx = 0;
      } else {
        const cur = this.activeSet;
        if (cur && this.activeIdx >= cur.questions.length) {
          this.activeIdx = 0;
        }
      }

      if (forceOpen || hasNewBlocking) {
        this.collapsed = false;
      }
    } catch (cause) {
      if ((cause as Error)?.name === 'AbortError') return;
      // Silently keep last valid sets on transient refresh errors.
    }
  }

  async submit(set?: QuestionSet): Promise<void> {
    const target = set ?? this.activeSet;
    if (!target || this.submitting) return;
    this.submitting = true;
    this.error = '';
    try {
      const payload = buildAnswerPayload(target, this.drafts[target.id]);
      await answerQuestionSet(
        target.id,
        payload,
        target.revision,
        this.sessionId,
      );
      await this.refresh();
    } catch (cause) {
      this.error = String((cause as Error)?.message ?? cause);
      void this.refresh();
    } finally {
      this.submitting = false;
    }
  }

  /** Starts one suggestion with its note. The daemon records how it went on
   * the set. */
  async start(set: QuestionSet, index: number): Promise<void> {
    await this.#decide(set, index, (note) =>
      startSuggestion(set.id, index, note, this.sessionId),
    );
  }

  /** Says no to one suggestion, or only sends its note. */
  async reply(set: QuestionSet, index: number, decline: boolean) {
    await this.#decide(set, index, (note) =>
      replyToSuggestion(set.id, index, note, decline, this.sessionId),
    );
  }

  async #decide(
    set: QuestionSet,
    index: number,
    send: (note: string) => Promise<QuestionSet>,
  ): Promise<void> {
    const start = set.questions[0]?.options[index]?.start;
    if (!start || start.state === 'starting' || start.state === 'started')
      return;
    const key = `${set.id}:${index}`;
    if (this.starting.includes(key)) return;
    this.starting = [...this.starting, key];
    this.error = '';
    try {
      await send(this.draft(set.id, String(index)).note.trim());
      this.clearQuestion(set.id, String(index));
    } catch (cause) {
      this.error = String((cause as Error)?.message ?? cause);
    }
    await this.refresh();
    this.starting = this.starting.filter((item) => item !== key);
  }

  async dismiss(set?: QuestionSet, reason = ''): Promise<void> {
    const target = set ?? this.activeSet;
    if (!target || this.submitting) return;
    this.submitting = true;
    this.error = '';
    try {
      await dismissQuestionSet(
        target.id,
        reason,
        target.revision,
        this.sessionId,
      );
      await this.refresh();
    } catch (cause) {
      this.error = String((cause as Error)?.message ?? cause);
      void this.refresh();
    } finally {
      this.submitting = false;
    }
  }

  destroy() {
    this.#abort?.abort();
  }
}
