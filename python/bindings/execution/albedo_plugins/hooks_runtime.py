"""Running this session's own hooks: rebuilding one from its saved source,
calling it with the event, and merging what each returns into the verdict
the hooks extension decodes. `hooks` loads this with the first hook that
runs, so a kernel whose session sets none keeps none of it."""

import asyncio
import contextlib
import inspect
import json
import threading
import time
from collections.abc import Awaitable, Callable, Mapping, Sequence

from albedo_api import Record, nested_record, rebuilt
from albedo_plugins.hooks_state import HooksError, matches, running, state

# A hook on a call a cell makes runs at most this long; the cell waits on it.
NOW_TIMEOUT_S = 30.0
CONTEXT_LIMIT = 10_000

type Ask = Callable[[str], Awaitable[str]]
type Started = Callable[[str], Awaitable[None]]


class Event(Record):
    """What a hook is called with: the fields a hooks.json command reads, and
    `event`, the event's name. On PreCompact, `await event.ask(question)`
    puts a question to the session's model and answers its reply."""

    __slots__ = ("_ask",)

    def __init__(self, fields: dict[str, object], ask: Ask | None) -> None:
        super().__init__(fields)
        self._ask = ask

    async def ask(self, question: str) -> str:
        if self._ask is None:
            raise RuntimeError("only PreCompact hooks can ask the model")
        return await self._ask(question)


def _texts(value: object) -> list[str]:
    if value is None or value == "":
        return []
    return [str(item) for item in value] if isinstance(value, list) else [str(value)]


def _context(event: str, text: str) -> str:
    if len(text) > CONTEXT_LIMIT:
        text = text[: CONTEXT_LIMIT - 12] + "\n[truncated]"
    return f"[{event} hook] {text}"


def _arguments(value: object) -> str | None:
    if value is None:
        return None
    arguments = json.loads(value) if isinstance(value, str) else value
    if not isinstance(arguments, dict):
        raise TypeError("a hook's arguments are a dict")
    return json.dumps(arguments)


def verdict(event: str, returned: object) -> dict[str, object]:
    """What one hook's return value says: None or "" proceeds, a str is
    context, and a dict holds the verdict's fields, under their names or
    Claude Code's."""
    if isinstance(returned, str):
        return {"context": [_context(event, returned)]} if returned else {}
    if returned is None:
        return {}
    if not isinstance(returned, dict):
        raise TypeError(f"returned {type(returned).__name__}, not None, str or dict")
    block = returned.get("block")
    if block is None and returned.get("decision") == "block":
        block = returned.get("reason") or "blocked by a hook"
    halt = returned.get("halt")
    if halt is None and returned.get("continue") is False:
        halt = returned.get("stopReason") or "stopped by a hook"
    result: dict[str, object] = {
        "arguments": _arguments(
            returned.get("arguments", returned.get("updatedInput"))
        ),
        "context": [
            _context(event, text)
            for text in _texts(
                returned.get("context", returned.get("additionalContext"))
            )
        ],
        "notes": _texts(returned.get("notes", returned.get("systemMessage"))),
    }
    if block:
        # These reach the model as input of their own, not as a refusal.
        prefix = f"[{event} hook] " if event in ("PostToolUse", "Stop") else ""
        result["block"] = prefix + str(block)
    if halt:
        result["halt"] = str(halt)
    return result


def _merge(into: dict[str, object], extra: dict[str, object]) -> None:
    """The first block, halt and rewrite win; context and notes add up, as
    hooks.json's commands merge."""
    for key in ("block", "halt", "arguments"):
        if into.get(key) is None and extra.get(key) is not None:
            into[key] = extra[key]
    for key in ("context", "notes"):
        into[key] = [*_texts(into.get(key)), *_texts(extra.get(key))]


def _function(hook: Mapping[str, object]) -> Callable[[object], object]:
    """The hook's function: the live one when it was saved from this source,
    else rebuilt from the source in the session's namespace."""
    name, source = str(hook["name"]), hook["source"]
    if not isinstance(source, str):
        raise TypeError("its saved source is not text")
    live = state.live
    kept = live.get(name)
    if kept is not None and kept[0] == source:
        return kept[1]
    namespace = state.namespace
    if namespace is None:
        raise RuntimeError("this kernel has no session namespace to rebuild it in")
    fn = rebuilt(source, namespace, f"<hook {name}>")
    if fn is None:
        raise RuntimeError("its saved source defines no function")
    live[name] = (source, fn)
    return fn


async def run(
    event: str,
    given: dict[str, object],
    hooks: Sequence[Mapping[str, object]],
    ask: Ask | None,
    started: Started | None = None,
) -> dict[str, object]:
    """Every hook in order, each failing open with a note, and `started` told
    each one's name as it begins."""
    result: dict[str, object] = {"context": [], "notes": []}
    token = running.set(True)
    try:
        for hook in hooks:
            if started is not None:
                await started(str(hook.get("name")))
            try:
                record = nested_record({**given, "event": event})
                returned = _function(hook)(Event(record, ask))
                if inspect.isawaitable(returned):
                    returned = await returned
                _merge(result, verdict(event, returned))
            except Exception as error:  # noqa: BLE001 -- user hook boundary fails open with a note
                detail = str(error) or type(error).__name__
                notes = _texts(result["notes"])
                notes.append(f"{event} hook {hook.get('name')!r} failed open: {detail}")
                result["notes"] = notes
    finally:
        running.reset(token)
    return result


def run_now(
    event: str, given: dict[str, object], hooks: Sequence[Mapping[str, object]]
) -> dict[str, object]:
    """`run`, for a call a cell makes, which holds the kernel's loop: on a
    thread with a loop of its own, so a hook there cannot await the
    kernel's tools, bounded by NOW_TIMEOUT_S."""
    answers: list[dict[str, object]] = []
    thread = threading.Thread(
        target=lambda: answers.append(asyncio.run(run(event, given, hooks, None))),
        name="albedo-session-hook",
        daemon=True,
    )
    thread.start()
    thread.join(NOW_TIMEOUT_S)
    if not answers:
        return {
            "notes": [f"{event} hooks failed open: they ran past {NOW_TIMEOUT_S:.0f} s"]
        }
    return answers[0]


async def _bounded[T](call: Callable[[], Awaitable[T]], seconds: float) -> T:
    """The kernel's bound also interrupts a synchronous hook that holds the
    loop; a host without one only cancels at an await."""
    bounded = state.bounded
    if bounded is not None:
        return await bounded(call, seconds)
    return await asyncio.wait_for(call(), seconds)


_INFLIGHT: set[str] = set()


async def answer(message: dict[str, object]) -> None:
    """Run one `session_hook` frame's hooks and answer the daemon's wait. A
    frame resent after a reconnect is dropped while its run is under way or
    once its wait is over."""
    match message["payload"]:
        case {
            "nonce": str() as nonce,
            "event": str() as event,
            "subject": str() as subject,
            "hooks": list() as hooks,
            "bound_ms": int() as bound,
            "deadline_ms": int() as deadline,
            "input": str() as given_json,
        }:
            pass
        case _:
            raise TypeError("malformed session_hook payload")
    if nonce in _INFLIGHT or time.time() * 1000 > deadline:
        return
    host = state.host
    if host is None:
        return
    given = json.loads(given_json)
    matched = [
        hook
        for hook in hooks
        if isinstance(hook, dict) and matches(str(hook.get("matcher")), subject)
    ]

    async def ask(question: str) -> str:
        return str(await host("hooks.ask", {"nonce": nonce, "question": question}))

    async def started(name: str) -> None:
        with contextlib.suppress(HooksError):
            await host("hooks.started", {"nonce": nonce, "name": name})

    compacting = event in ("PreCompact", "PostCompact")

    _INFLIGHT.add(nonce)
    try:
        try:
            result = await _bounded(
                lambda: run(
                    event,
                    given,
                    matched,
                    ask if event == "PreCompact" else None,
                    started if compacting else None,
                ),
                bound / 1000,
            )
        except TimeoutError:
            result = {
                "notes": [f"{event} hooks failed open: they ran past {bound // 1000} s"]
            }
        # A wait that ended first refuses the answer as stale.
        with contextlib.suppress(HooksError):
            await host("hooks.answer", {"nonce": nonce, "verdict": result})
    finally:
        _INFLIGHT.discard(nonce)
