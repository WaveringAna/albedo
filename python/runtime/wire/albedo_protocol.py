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

import typing
from collections.abc import Callable, Iterable
from typing import Literal, NotRequired, TypedDict, TypeIs, Union


class Execute(TypedDict, closed=True):
    type: Literal["execute"]
    id: str
    code: str
    turn: NotRequired[str | None]
    durable: NotRequired[bool]
    # Ignore unrecognized hints; only literal true opts into the v1 aggregate.
    cell_metrics_v1: NotRequired[object]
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
    # A bad observation must not reject an otherwise valid reply.
    delivery_v1: NotRequired[object]


class HostFailure(TypedDict, closed=True):
    ok: Literal[False]
    code: str
    message: str
    delivery_v1: NotRequired[object]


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


class Chained(TypedDict, closed=True):
    id: str
    name: str
    target: dict[str, str]
    args: NotRequired[list[object]]
    kwargs: NotRequired[dict[str, object]]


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
        "then": NotRequired[list[Chained]],
    },
)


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


# Strict checks against the contract above: a bool is not an int, a float is
# not an int, and no string is coerced to either. A float field accepts an int,
# as JSON numbers do not distinguish them for the one duration on the wire.
# Object keys are strings. Errors name the field, never the value.


def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _is_object(value: object) -> TypeIs[dict[str, object]]:
    return isinstance(value, dict) and all(isinstance(key, str) for key in value)


_SCALARS: dict[object, Callable[[object], bool]] = {
    str: lambda value: isinstance(value, str),
    bool: lambda value: isinstance(value, bool),
    int: _is_int,
    float: lambda value: isinstance(value, float) or _is_int(value),
    type(None): lambda value: value is None,
    object: lambda _: True,
}


# A TypedDict's fields: each with the check its type compiles to, and whether
# it is required.
type _Fields = tuple[tuple[str, Callable[[object], bool], bool], ...]


def _fields(shape: object) -> _Fields:
    required = vars(shape)["__required_keys__"]
    return tuple(
        (field, _checker(hint), field in required)
        for field, hint in typing.get_type_hints(shape).items()
    )


def _checker(hint: object) -> Callable[[object], bool]:
    """Whether a value has the type a field declares, as one compiled check."""
    if (scalar := _SCALARS.get(hint)) is not None:
        return scalar
    if typing.is_typeddict(hint):
        fields = _fields(hint)
        return lambda value: _is_object(value) and _fault(value, fields) is None
    origin, args = typing.get_origin(hint), typing.get_args(hint)
    if origin is list:
        each = _each(args[0])
        return lambda value: isinstance(value, list) and each(value)
    if origin is dict and args[0] is str:
        each = _each(args[1])
        return lambda value: _is_object(value) and each(value.values())
    if origin is Union:
        members = tuple(_checker(arg) for arg in args)
        return lambda value: any(member(value) for member in members)
    if origin is Literal:
        return lambda value: any(type(value) is type(a) and value == a for a in args)
    raise TypeError(f"no wire check for {hint}")


def _each(hint: object) -> Callable[[Iterable[object]], bool]:
    """Whether every item has type `hint`; for `object`, without reading them."""
    if hint is object:
        return lambda _: True
    item = _checker(hint)
    return lambda items: all(map(item, items))


def _fault(value: dict[str, object], fields: _Fields) -> str | None:
    """The first of `fields` that `value` breaks, and why; None if it conforms."""
    for field, check, required in fields:
        if field in value:
            if not check(value[field]):
                return f"{field}: invalid field type"
        elif required:
            return f"{field}: required field"
    return None


def _by_type(union: object) -> dict[str, _Fields]:
    """Each frame shape in `union` by its `type`, compiled. This runs at import,
    so a kernel forked from the zygote checks frames with objects on the
    zygote's pages and never touches `typing` or the classes, which would copy
    the pages they share."""
    return {
        kind: _fields(shape)
        for shape in typing.get_args(union)
        for kind in typing.get_args(shape.__annotations__["type"])
    }


_INCOMING = _by_type(Incoming)
_REMOTE = _by_type(RemoteMessage)


def _conforms(value: object, shapes: dict[str, _Fields]) -> bool:
    """Whether `value` is one of `shapes`, chosen by its `type`; a frame of a
    known type that breaks its shape raises."""
    if not _is_object(value):
        raise ValueError("message: expected an object")
    kind = value.get("type")
    fields = shapes.get(kind) if isinstance(kind, str) else None
    if fields is not None and (fault := _fault(value, fields)) is not None:
        raise ValueError(f"{kind}.{fault}")
    return fields is not None


def _is_incoming(value: object) -> TypeIs[Incoming]:
    return _conforms(value, _INCOMING)


def _is_remote(value: object) -> TypeIs[RemoteMessage]:
    return _conforms(value, _REMOTE)


def parse_incoming(value: object) -> Incoming:
    """Validate a kernel request before it reaches the event loop."""
    if not _is_incoming(value):
        raise ValueError("message.type: unknown message type")
    if value["type"] == "invoke":
        _check_invoke(value)
    return value


def _check_invoke(message: Invoke) -> None:
    # Two relationships the dictionary shape alone cannot say: a target names
    # exactly one live handle or one pending call, and each chained call names
    # the call or earlier chained call it follows, so the receiver can make
    # them in order with no wait.
    target = message.get("target")
    if target is not None and set(target) not in ({"handle"}, {"pending"}):
        raise ValueError("invoke.target: expected exactly one handle or pending")
    known = {message["id"]}
    for call in message.get("then", []):
        if set(call["target"]) != {"pending"} or call["target"]["pending"] not in known:
            raise ValueError(
                "invoke.then.target: expected a pending id this frame carries"
            )
        known.add(call["id"])


def parse_remote(value: object) -> RemoteMessage:
    """Validate remote replies and the event fields the owner consumes."""
    if not _is_remote(value):
        raise ValueError("message.type: unknown message type")
    if value["type"] == "invoked":
        _check_invoked(value)
    return value


def _check_invoked(message: Invoked) -> None:
    # Two relationships the dictionary shape alone cannot say: a failed call
    # carries its error, and a successful one carries a value or a handle for
    # the value it kept.
    if not message["ok"] and "error" not in message:
        raise ValueError("invoked.error: required field")
    if message["ok"] and "handle" not in message and "value" not in message:
        raise ValueError("invoked.value: required without handle")
