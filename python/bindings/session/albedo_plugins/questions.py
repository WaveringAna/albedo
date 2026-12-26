"""Structured blocking and async questions to the user or to another agent.

Binds `ask(...)` and `questions.*` to the `questions` extension's host route
(extensions/questions/src/albedo_ext_questions).
"""

import builtins
from collections.abc import Mapping, Sequence
from pathlib import Path

from albedo_api import HostSlot, PythonApi, Record

_STATE = HostSlot("questions")

_SUGGESTION_KEYS = frozenset(
    {
        "name",
        "description",
        "task",
        "model",
        "effort",
        "tier",
        "role",
        "cwd",
        "worktree",
    }
)


class AnswerRecord(Record):
    """Typed answer for one question: .selected, .indices, .custom, .skipped,
    .value, .note (what they wrote beside the answer, or instead of one)."""

    selected: list[str]
    indices: list[int]
    custom: str
    skipped: bool
    note: str
    value: object


class QuestionSet(Record):
    """One structured question set returned by `ask`, `questions.get`,
    `questions.list`, etc.

    `.resolved` maps each question id to its typed answer (`str | list[str] | None`)
    once settled (or `None` while still open). `.answers` maps each question id
    to an `AnswerRecord` (`selected`, `indices`, `custom`, `skipped`, `note`,
    `value`). A note is not part of the typed answer, so read it too.
    `.settled_via` is where the person settled it ("discord", "terminal",
    "web"), or "" when their client did not say.
    """

    id: str
    session_id: str
    asker_name: str
    target_session_id: str | None
    target_name: str
    title: str
    blocking: bool
    status: str
    questions: list[Record]
    answers: Record | None
    resolved: Record | None
    reason: str
    settled_via: str
    revision: int
    created_at: int
    updated_at: int
    settled_at: int | None


def wrap_set(raw: dict[str, object]) -> QuestionSet:
    data = dict(raw)
    raw_qs = data.get("questions")
    if isinstance(raw_qs, list):
        data["questions"] = [Record(q) if isinstance(q, dict) else q for q in raw_qs]
    raw_answers = data.get("answers")
    if isinstance(raw_answers, dict):
        data["answers"] = Record(
            {
                k: AnswerRecord(v) if isinstance(v, dict) else v
                for k, v in raw_answers.items()
            }
        )
    raw_resolved = data.get("resolved")
    if isinstance(raw_resolved, dict):
        data["resolved"] = Record(raw_resolved)
    return QuestionSet(data)


def _id(id: object, call: str) -> str:
    if not isinstance(id, str) or not id.strip():
        raise TypeError(f"{call}: id must be a non-empty string")
    return id.strip()


async def _settle(method: str, args: dict[str, object]) -> QuestionSet:
    return wrap_set(await _STATE.dict_reply(method, args))


def _folder(cwd: str) -> str:
    return str(Path(cwd).expanduser().resolve())


def _normalize_target(to: object) -> str | None:
    if to is None:
        return None
    target = getattr(to, "id", to)
    if not isinstance(target, str) or not target.strip():
        raise TypeError(
            'ask(..., to=...): to must be None (user), "parent", '
            "an agent name, a session id, or an agent handle"
        )
    return target.strip()


async def ask(
    questions: Sequence[Mapping[str, object]],
    *,
    blocking: bool = True,
    title: str | None = None,
    to: object = None,
) -> QuestionSet:
    """Ask 1-8 structured questions to the user (`to=None`, root sessions only)
    or to another agent (`to="parent"`, child/sibling name, agent handle, or
    session id).

    By default (`blocking=True`), ends this turn once the cell finishes and
    wakes the session with `<answers>` once answered. Pass `blocking=False`
    (async) to keep working immediately while waiting for answers.
    """
    if isinstance(questions, (str, bytes)) or not isinstance(questions, Sequence):
        raise TypeError("ask(questions, ...): questions must be a sequence of dicts")
    if not isinstance(blocking, bool):
        raise TypeError("ask(..., blocking=...): blocking must be bool")
    if title is not None and not isinstance(title, str):
        raise TypeError("ask(..., title=...): title must be str or None")
    payload: dict[str, object] = {
        "questions": [dict(q) for q in questions],
        "blocking": blocking,
    }
    if title is not None:
        payload["title"] = title
    target = _normalize_target(to)
    if target is not None:
        payload["to"] = target
    return await _settle("questions.ask", payload)


def _checked_suggestion(suggestion: Mapping[str, object]) -> dict[str, object]:
    """A copy of one suggestion with its folder resolved. Raises `TypeError` for
    an unknown key or a missing name, task or model."""
    item = dict(suggestion)
    if unknown := item.keys() - _SUGGESTION_KEYS:
        raise TypeError(
            f"questions.suggest: unknown keys {sorted(unknown)}; "
            f"use {sorted(_SUGGESTION_KEYS)}"
        )
    for key in ("name", "task", "model"):
        value = item.get(key)
        if not isinstance(value, str) or not value.strip():
            raise TypeError(
                f"questions.suggest: each suggestion needs {key!r} as text"
                + ("; see agents.models()" if key == "model" else "")
            )
    cwd = item.get("cwd")
    if isinstance(cwd, str) and cwd:
        item["cwd"] = _folder(cwd)
    return item


class Questions:
    """Manage structured question sets asked by or addressed to this session."""

    async def ask(
        self,
        questions: Sequence[Mapping[str, object]],
        *,
        blocking: bool = True,
        title: str | None = None,
        to: object = None,
    ) -> QuestionSet:
        """Ask structured questions (alias for top-level `ask(...)`)."""
        return await ask(questions, blocking=blocking, title=title, to=to)

    async def suggest(
        self,
        suggestions: Sequence[Mapping[str, object]],
        *,
        title: str = "Suggested sessions",
    ) -> QuestionSet:
        """Offer the user 1-6 sessions to start (root sessions only).

        Each is a dict `{name, task, model, description?, effort?, tier?,
        role?, cwd?, worktree?}`, with the arguments `agents.start` takes.
        `worktree=True` runs it in a fresh worktree of the repository at `cwd`
        (default yours). The daemon starts a session when the user picks it,
        without a turn of yours, so `task` must stand on its own.
        """
        if isinstance(suggestions, (str, bytes)) or not isinstance(
            suggestions, Sequence
        ):
            raise TypeError("questions.suggest: suggestions must be a list of dicts")
        if not isinstance(title, str):
            raise TypeError("questions.suggest: title must be str")
        offered = [_checked_suggestion(item) for item in suggestions]
        return await _settle(
            "questions.suggest", {"suggestions": offered, "title": title}
        )

    async def list(
        self,
        *,
        status: str | None = None,
        incoming: bool = False,
    ) -> builtins.list[QuestionSet]:
        """List question sets asked by or addressed to this session."""
        payload: dict[str, object] = {"incoming": bool(incoming)}
        if status is not None:
            payload["status"] = status
        return await _STATE.records("questions.list", payload, wrap_set)

    async def get(self, id: str) -> QuestionSet:
        """Fetch one question set by id with typed `.resolved` and `.answers`."""
        return await _settle("questions.get", {"id": _id(id, "questions.get(id)")})

    async def answer(
        self,
        id: str,
        answers: Mapping[str, object],
    ) -> QuestionSet:
        """Answer an open question set addressed to this agent.

        `answers` maps question id -> option label, 0-based index, list of
        labels/indices (for multi-select), custom text,
        `{selected, custom, note}`, or None (blank/skipped). Unspecified questions
        are recorded as blank.
        """
        target = _id(id, "questions.answer(id, answers)")
        if not isinstance(answers, Mapping):
            raise TypeError("questions.answer(id, answers): answers must be a mapping")
        return await _settle(
            "questions.answer", {"id": target, "answers": dict(answers)}
        )

    async def dismiss(self, id: str, *, reason: str = "") -> QuestionSet:
        """Decline an open question set addressed to this agent."""
        target = _id(id, "questions.dismiss(id)")
        return await _settle("questions.dismiss", {"id": target, "reason": reason})

    async def withdraw(self, id: str, *, reason: str = "") -> QuestionSet:
        """Withdraw an open question set you asked (e.g. an async question you
        resolved yourself)."""
        target = _id(id, "questions.withdraw(id)")
        return await _settle("questions.withdraw", {"id": target, "reason": reason})

    async def wait(self, id: str) -> QuestionSet:
        """Promote an open async question set you asked to blocking and end
        this turn until it is answered."""
        return await _settle("questions.wait", {"id": _id(id, "questions.wait(id)")})


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = api.host
    return {
        "ask": ask,
        "questions": Questions(),
        "QuestionsError": api.HostError,
    }
