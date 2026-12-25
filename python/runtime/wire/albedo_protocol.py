"""Checked JSON messages at the kernel and remote connection boundaries.

The `TypedDict` classes below are the wire contract: producers and consumers
keep using plain dictionaries. `parse_incoming` and `parse_remote` validate an
untrusted dictionary against that contract before it reaches the event loop
with the strict checks below, so a JSON number never stands in for a boolean,
a boolean never stands in for an integer, and numeric strings are never
coerced. Unknown fields are kept: several frames carry fields their
`TypedDict` only partly describes (a `done` frame's result, a job view's
rows), and dropping them would change the wire.

Validation uses only the standard library. Importing this module, as every
kernel bootstrap does, and validating its first frame therefore do not pay
for Pydantic's import or schema build; Pydantic stays bundled in the kernel
environment for cells that import it, not for this wire. Importing this
module needs no third-party package, so a bootstrap can import it before
the managed environment exists. Validation
errors hide their input values: a frame can carry cell source or a token,
and neither may appear in an error string.
"""

from collections.abc import Callable
from typing import Literal, NotRequired, TypedDict, TypeIs


class Execute(TypedDict, closed=True):
    type: Literal["execute"]
    id: str
    code: str
    durable: NotRequired[bool]
    snapshots: NotRequired[bool]
    max_edge: NotRequired[int]
    text_only: NotRequired[bool]
    media: NotRequired[list[str]]
    max_fps: NotRequired[float | None]
    clip_room: NotRequired[int]
    max_clip_bytes: NotRequired[int]
    timeout_ms: NotRequired[int]


class HostSuccess(TypedDict, closed=True):
    ok: Literal[True]
    value: object


class HostFailure(TypedDict, closed=True):
    ok: Literal[False]
    code: str
    message: str


HostReply = HostSuccess | HostFailure


class Reply(TypedDict, closed=True):
    type: Literal["reply"]
    id: str
    value: HostReply


class Interrupt(TypedDict, closed=True):
    type: Literal["interrupt"]
    id: str
    # `memory` is the kernel's own, from its memory guard; the owner sends the others.
    reason: NotRequired[Literal["deadline", "cancelled", "memory"]]


class Shutdown(TypedDict, closed=True):
    type: Literal["shutdown"]


Invoke = TypedDict(
    "Invoke",
    {
        "type": Literal["invoke"],
        "id": str,
        "name": NotRequired[str],
        "target": NotRequired[dict[str, str]],
        "args": NotRequired[list[object]],
        "kwargs": NotRequired[dict[str, object]],
        "await": NotRequired[bool],
        # Calls on this call's result, or on an earlier one of these, made
        # right after it: each an invoke without `type`, targeting a pending id.
        "then": NotRequired[list["Chained"]],
    },
)


class Chained(TypedDict, closed=True):
    id: str
    name: str
    target: dict[str, str]
    args: NotRequired[list[object]]
    kwargs: NotRequired[dict[str, object]]


class Introspect(TypedDict, closed=True):
    type: Literal["introspect"]
    id: str


class Release(TypedDict, closed=True):
    type: Literal["release"]
    handle: str


class State(TypedDict, closed=True):
    """Save the namespace to disk, or revive it from an earlier save."""

    type: Literal["snapshot", "restore"]
    id: str
    path: str
    originals: NotRequired[str]


class JobStop(TypedDict, closed=True):
    """Stop a background job."""

    type: Literal["job_stop"]
    id: str


class HookScope(TypedDict, closed=True):
    type: Literal["hook_scope"]
    id: str
    epoch: int
    names: list[str] | None


class JobList(TypedDict, closed=True):
    """Ask for every job the kernel knows, finished ones included."""

    type: Literal["job_list"]
    id: str


class JobRead(TypedDict, closed=True):
    """Read one page of a job's output; without `offset`, the page that ends it."""

    type: Literal["job_read"]
    id: str
    job: str
    offset: NotRequired[int]
    limit: int


class CellClaim(TypedDict, closed=True):
    """Ask for a cell's result after a restart; a running one is backgrounded."""

    type: Literal["cell_claim"]
    id: str
    cell: str


class Event(TypedDict, closed=True):
    """A daemon event a plugin registered a handler for; nothing answers it.

    `name` selects the handlers (`PythonApi.on_event`) and `payload` is the
    event's own object, which the frame carries spliced as JSON.
    """

    type: Literal["event"]
    id: str
    name: str
    payload: dict[str, object]


Incoming = (
    Execute
    | Reply
    | Interrupt
    | Shutdown
    | Invoke
    | Introspect
    | Release
    | State
    | JobStop
    | JobList
    | HookScope
    | JobRead
    | CellClaim
    | Event
)


class Ready(TypedDict, closed=True):
    type: Literal["ready"]
    pid: int
    pgid: int | None
    leader: str | None


class StartupError(TypedDict, closed=True):
    type: Literal["startup_error"]
    message: str


class RemoteCall(TypedDict, closed=True):
    type: Literal["call"]
    id: str
    method: str
    args: dict[str, object]


class InvocationError(TypedDict, closed=True):
    ename: str
    evalue: str
    traceback: list[str]


class MirrorState(TypedDict, total=False):
    job: str | None
    seen: int
    tail: str
    tail_bytes: int
    exit_code: int | None
    timed_out: bool
    duration: float | None


class Invoked(TypedDict, closed=True):
    type: Literal["invoked"]
    id: str
    ok: bool
    value: NotRequired[object]
    handle: NotRequired[str]
    state: NotRequired[MirrorState]
    error: NotRequired[InvocationError]
    cancelled: NotRequired[bool]


class RemoteHandle(TypedDict, closed=True):
    id: str
    repr: str


class Introspected(TypedDict, closed=True):
    type: Literal["introspected"]
    id: str
    names: list[str]
    handles: list[RemoteHandle]


class Mirror(MirrorState, closed=True):
    type: Literal["mirror"]
    handle: str


class RemoteEvent(TypedDict, extra_items=object):
    type: Literal["job_start", "job", "trace", "done"]
    id: str
    service: NotRequired[bool]  # job_start: nothing waits on the job's end


class RemoteCleanup(TypedDict, closed=True):
    type: Literal["cleanup"]
    module: str


class JobStopReply(TypedDict, closed=True):
    type: Literal["job_stop"]
    id: str
    ok: bool
    error: NotRequired[str]
    code: NotRequired[str]


class JobViewReply(TypedDict, extra_items=object):
    """The answer to a `job_list` or `job_read`: its fields, or `code` and `error`."""

    type: Literal["job_list", "job_read"]
    id: str
    ok: bool
    code: NotRequired[str]
    error: NotRequired[str]


class HookScopeReply(TypedDict, closed=True):
    type: Literal["hook_scope"]
    id: str
    ok: bool


class CellClaimReply(TypedDict, closed=True):
    """The answer to a `cell_claim`: the cell's done frame, if it knows one."""

    type: Literal["cell_claim"]
    id: str
    ok: bool
    done: NotRequired[dict[str, object]]


class Blob(TypedDict, closed=True):
    """One part of a clip a cell result names by digest; its bytes follow the
    envelope in a binary packet (albedo_link.send_blob)."""

    type: Literal["blob"]
    id: str
    digest: str
    part: int
    parts: int


class _CellsObservation(TypedDict, extra_items=object):
    """A remote kernel publishes its cell count for its local owner."""

    type: Literal["cells"]


RemoteMessage = (
    Ready
    | StartupError
    | RemoteCall
    | Invoked
    | Introspected
    | Mirror
    | RemoteEvent
    | RemoteCleanup
    | JobStopReply
    | JobViewReply
    | CellClaimReply
    | HookScopeReply
    | Blob
    | _CellsObservation
)


# Strict field checks: a bool is not an int, a float is not an int, and no
# string is coerced to either. A float field accepts an int, as JSON numbers
# do not distinguish them for the one duration on the wire.
_FieldCheck = str


def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _is_float(value: object) -> bool:
    return isinstance(value, float) or _is_int(value)


def _is_str_dict(value: object) -> TypeIs[dict[str, str]]:
    return isinstance(value, dict) and all(
        isinstance(key, str) and isinstance(item, str) for key, item in value.items()
    )


def _is_str_key_dict(value: object) -> TypeIs[dict[str, object]]:
    return isinstance(value, dict) and all(isinstance(key, str) for key in value)


def _is_str_list(value: object) -> TypeIs[list[str]]:
    return isinstance(value, list) and all(isinstance(item, str) for item in value)


_CHECKS: dict[str, Callable[[object], bool]] = {
    "str": lambda value: isinstance(value, str),
    "bool": lambda value: isinstance(value, bool),
    "int": _is_int,
    "float": _is_float,
    "int_or_none": lambda value: value is None or _is_int(value),
    "str_or_none": lambda value: value is None or isinstance(value, str),
    "float_or_none": lambda value: value is None or _is_float(value),
    "list": lambda value: isinstance(value, list),
    "dict": _is_str_key_dict,
    "str_dict": _is_str_dict,
    "str_list": _is_str_list,
    "any": lambda value: True,
}


def _object(value: object, context: str) -> dict[str, object]:
    if not _is_str_key_dict(value):
        raise ValueError(f"{context}: expected an object")
    return value


def _field(
    message: dict[str, object],
    field: str,
    check: _FieldCheck,
    context: str,
    *,
    optional: bool = False,
) -> None:
    if field not in message:
        if optional:
            return
        raise ValueError(f"{context}.{field}: required field")
    if not _CHECKS[check](message[field]):
        raise ValueError(f"{context}.{field}: invalid field type")


def _fields(
    message: dict[str, object],
    context: str,
    required: dict[str, _FieldCheck],
    optional: dict[str, _FieldCheck] | None = None,
) -> None:
    for field, check in required.items():
        _field(message, field, check, context)
    for field, check in (optional or {}).items():
        _field(message, field, check, context, optional=True)


def _envelope(value: object) -> tuple[dict[str, object], str]:
    message = _object(value, "message")
    _field(message, "type", "str", "message")
    kind = message["type"]
    if not isinstance(kind, str):
        raise TypeError("message.type: invalid field type")
    return message, kind


def _validate_host_reply(value: object) -> None:
    reply = _object(value, "reply.value")
    _field(reply, "ok", "bool", "reply.value")
    if reply["ok"]:
        _field(reply, "value", "any", "reply.value")
    else:
        _fields(reply, "reply.value", {"code": "str", "message": "str"})


def _validate_mirror_state(value: object, context: str) -> None:
    state = _object(value, context)
    _fields(
        state,
        context,
        {},
        {
            "job": "str_or_none",
            "seen": "int",
            "tail": "str",
            "tail_bytes": "int",
            "exit_code": "int_or_none",
            "timed_out": "bool",
            "duration": "float_or_none",
        },
    )


def _validate_invocation_error(value: object, context: str) -> None:
    error = _object(value, context)
    _fields(error, context, {"ename": "str", "evalue": "str", "traceback": "str_list"})


def _validate_execute(message: dict[str, object], kind: str) -> None:
    _fields(
        message,
        kind,
        {"id": "str", "code": "str"},
        {
            "durable": "bool",
            "snapshots": "bool",
            "max_edge": "int",
            "text_only": "bool",
            "media": "str_list",
            "max_fps": "float_or_none",
            "clip_room": "int",
            "max_clip_bytes": "int",
            "timeout_ms": "int",
        },
    )


def _validate_reply(message: dict[str, object], kind: str) -> None:
    _field(message, "id", "str", kind)
    _validate_host_reply(message.get("value"))


def _validate_interrupt(message: dict[str, object], kind: str) -> None:
    _field(message, "id", "str", kind)
    if "reason" in message and message["reason"] not in (
        "deadline",
        "cancelled",
        "memory",
    ):
        raise ValueError("interrupt.reason: expected deadline, cancelled or memory")


def _validate_invoke_target(target: object) -> None:
    # A target names exactly one live handle or one pending call; the
    # dictionary shape alone cannot say that.
    if not _is_str_dict(target):
        raise ValueError("invoke.target: invalid field type")
    if set(target) not in ({"handle"}, {"pending"}):
        raise ValueError("invoke.target: expected exactly one handle or pending")


def _is_list(value: object) -> TypeIs[list[object]]:
    return isinstance(value, list)


def _validate_invoke_chain(message: dict[str, object]) -> None:
    # Each chained call names the call or earlier chained call it
    # follows, so the receiver can make them in order with no wait.
    chain = message["then"]
    if not _is_list(chain):
        raise ValueError("invoke.then: invalid field type")
    known: set[object] = {message["id"]}
    for entry in chain:
        if not _is_str_key_dict(entry):
            raise ValueError("invoke.then: invalid field type")
        _fields(
            entry,
            "invoke.then",
            {"id": "str", "name": "str", "target": "str_dict"},
            {"args": "list", "kwargs": "dict"},
        )
        entry_target = entry["target"]
        if (
            not _is_str_dict(entry_target)
            or set(entry_target) != {"pending"}
            or entry_target["pending"] not in known
        ):
            raise ValueError(
                "invoke.then.target: expected a pending id this frame carries"
            )
        known.add(entry["id"])


def _validate_invoke(message: dict[str, object], kind: str) -> None:
    _fields(
        message,
        kind,
        {"id": "str"},
        {"name": "str", "args": "list", "kwargs": "dict", "await": "bool"},
    )
    if "target" in message:
        _validate_invoke_target(message["target"])
    if "then" in message:
        _validate_invoke_chain(message)


def _validate_hook_scope_in(message: dict[str, object], kind: str) -> None:
    _fields(message, kind, {"id": "str", "epoch": "int"})
    if "names" not in message or (
        message["names"] is not None and not _is_str_list(message["names"])
    ):
        raise ValueError("hook_scope.names: expected list of names or null")


def _validate_noop(_message: dict[str, object], _kind: str) -> None:
    pass


def _validate_id_only(message: dict[str, object], kind: str) -> None:
    _field(message, "id", "str", kind)


def _validate_snapshot_or_restore(message: dict[str, object], kind: str) -> None:
    _fields(message, kind, {"id": "str", "path": "str"}, {"originals": "str"})


_INCOMING_VALIDATORS: dict[str, Callable[[dict[str, object], str], None]] = {
    "execute": _validate_execute,
    "reply": _validate_reply,
    "interrupt": _validate_interrupt,
    "shutdown": _validate_noop,
    "invoke": _validate_invoke,
    "introspect": _validate_id_only,
    "release": lambda m, k: _field(m, "handle", "str", k),
    "snapshot": _validate_snapshot_or_restore,
    "restore": _validate_snapshot_or_restore,
    "hook_scope": _validate_hook_scope_in,
    "job_stop": _validate_id_only,
    "job_list": _validate_id_only,
    "job_read": lambda m, k: _fields(
        m, k, {"id": "str", "job": "str", "limit": "int"}, {"offset": "int"}
    ),
    "cell_claim": lambda m, k: _fields(m, k, {"id": "str", "cell": "str"}),
    "event": lambda m, k: _fields(
        m, k, {"id": "str", "name": "str", "payload": "dict"}
    ),
}


def _is_incoming(value: object) -> TypeIs[Incoming]:
    message, kind = _envelope(value)
    validate = _INCOMING_VALIDATORS.get(kind)
    if validate is None:
        return False
    validate(message, kind)
    return True


def parse_incoming(value: object) -> Incoming:
    """Validate a kernel request before it reaches the event loop."""
    if _is_incoming(value):
        return value
    raise ValueError("message.type: unknown message type")


def _validate_invoked(message: dict[str, object], kind: str) -> None:
    _fields(
        message,
        kind,
        {"id": "str", "ok": "bool"},
        {"handle": "str", "cancelled": "bool"},
    )
    if "state" in message:
        _validate_mirror_state(message["state"], "invoked.state")
    if "error" in message:
        _validate_invocation_error(message["error"], "invoked.error")
    # Two relationships the dictionary shape alone cannot say: a failed
    # call carries its error, and a successful one carries a value or a
    # handle for the value it kept.
    if ("error" in message or not message["ok"]) and not isinstance(
        message.get("error"), dict
    ):
        raise ValueError("invoked.error: expected an object")
    if message["ok"] and "handle" not in message and "value" not in message:
        raise ValueError("invoked.value: required without handle")


def _validate_introspected(message: dict[str, object], kind: str) -> None:
    _fields(message, kind, {"id": "str", "names": "str_list", "handles": "list"})
    handles = message["handles"]
    if not isinstance(handles, list):
        raise TypeError("introspected.handles: invalid field type")
    for item in handles:
        handle = _object(item, "introspected.handles")
        _fields(handle, "introspected.handles", {"id": "str", "repr": "str"})


def _validate_mirror(message: dict[str, object], kind: str) -> None:
    _field(message, "handle", "str", kind)
    _validate_mirror_state(message, kind)


def _validate_job_view_reply(message: dict[str, object], kind: str) -> None:
    _fields(message, kind, {"id": "str", "ok": "bool"}, {"code": "str", "error": "str"})


def _validate_job_or_cell_event(message: dict[str, object], kind: str) -> None:
    _fields(message, kind, {"id": "str"}, {"service": "bool"})


_REMOTE_VALIDATORS: dict[str, Callable[[dict[str, object], str], None]] = {
    "ready": lambda m, k: _fields(
        m, k, {"pid": "int", "pgid": "int_or_none", "leader": "str_or_none"}
    ),
    "startup_error": lambda m, k: _field(m, "message", "str", k),
    "call": lambda m, k: _fields(m, k, {"id": "str", "method": "str", "args": "dict"}),
    "invoked": _validate_invoked,
    "introspected": _validate_introspected,
    "mirror": _validate_mirror,
    "cleanup": lambda m, k: _field(m, "module", "str", k),
    "job_stop": lambda m, k: _fields(
        m, k, {"id": "str", "ok": "bool"}, {"error": "str", "code": "str"}
    ),
    "job_list": _validate_job_view_reply,
    "job_read": _validate_job_view_reply,
    "hook_scope": lambda m, k: _fields(m, k, {"id": "str", "ok": "bool"}),
    "cell_claim": lambda m, k: _fields(
        m, k, {"id": "str", "ok": "bool"}, {"done": "dict"}
    ),
    "blob": lambda m, k: _fields(
        m, k, {"id": "str", "digest": "str", "part": "int", "parts": "int"}
    ),
    "job_start": _validate_job_or_cell_event,
    "job": _validate_job_or_cell_event,
    "trace": _validate_job_or_cell_event,
    "done": _validate_job_or_cell_event,
    # A remote kernel publishes its cell count for a local owner; over a
    # remote connection nothing reads it, so it passes through.
    "cells": _validate_noop,
}


def _is_remote(value: object) -> TypeIs[RemoteMessage]:
    message, kind = _envelope(value)
    validate = _REMOTE_VALIDATORS.get(kind)
    if validate is None:
        return False
    validate(message, kind)
    return True


def parse_remote(value: object) -> RemoteMessage:
    """Validate remote replies and the event fields the owner consumes."""
    if _is_remote(value):
        return value
    raise ValueError("message.type: unknown message type")
