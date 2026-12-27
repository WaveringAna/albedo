"""The kernel link's frames: the Python side of the contract and its generators.

The daemon writes frames with `albedo/kernel/protocol/wire.gleam` (`wire.encode` inside
`wire.envelope`, plus `ack_frame` and `ping`), and the kernel reads them as
`albedo_link.SocketLink._session` does, then validates each frame with
`albedo_protocol.parse_incoming`. The kernel writes frames with `albedo_link`
(`packet`, `envelope`, `encode`) and the daemon reads them with
`wire.decode` and `frame.read`.

``PYTHON_OPS`` answers the Gleam runner's batches of daemon packets. The
strategies build the kernel's packets for `kernel_frames_test.py`, which sends
them through the Gleam peer's ``kernel_packets`` operation.
"""

import base64
import io
import json
import struct
from collections.abc import Callable

from hypothesis import strategies as st

import albedo_link
import albedo_protocol

CONTRACT = "kernel_frames"


def b64(data: bytes) -> str:
    return base64.b64encode(data).decode("ascii")


# The kernel side of the daemon's packets.


def read_daemon_packet(case: dict[str, object]) -> dict[str, object]:
    """What the kernel's session makes of one packet the daemon wrote.

    ``declared`` overrides the length prefix, as a short or lying stream would.
    The session survives OSError, EOFError, TypeError and ValueError by
    detaching, and the kernel dies on a frame `parse_incoming` refuses. Any
    other exception escapes the session thread, so it is reported as a crash.
    """
    data = base64.b64decode(cast_str(case["packet"]))
    declared = case.get("declared")
    size = declared if isinstance(declared, int) else len(data)
    stream = io.BytesIO(struct.pack(">I", size) + data)
    try:
        message = albedo_link.read_frame(stream.read)
        if not isinstance(message, dict):
            raise TypeError("expected an envelope")
        ping = message.get("ping")
        if _is_int(ping):
            return {"outcome": "ping", "ping": ping}
        seq = message.get("seq")
        ack = message.get("ack")
        if not isinstance(seq, int) or isinstance(seq, bool):
            return {"outcome": "ack", "ack": ack if _is_int(ack) else None}
        frame = albedo_protocol.parse_incoming(message.get("frame"))
        if frame["type"] == "execute":
            _check_execute_keys(frame)
    except (OSError, EOFError, TypeError, ValueError) as error:
        return {"outcome": "rejected", "error": f"{type(error).__name__}: {error}"}
    except Exception as error:  # noqa: BLE001  # the session thread would die on these
        return {"outcome": "crashed", "error": f"{type(error).__name__}: {error}"}
    acked = ack if isinstance(ack, int) and not isinstance(ack, bool) else 0
    echo = albedo_link.packet(seq, acked, albedo_link.encode(frame), None)
    return {
        "outcome": "frame",
        "seq": seq,
        "ack": ack,
        "frame": frame,
        "echo": b64(echo),
    }


def _check_execute_keys(frame: albedo_protocol.Execute) -> None:
    # Older senders can omit settings. The current daemon sends every setting,
    # including explicit nulls, but opts into metrics with literal true only.
    expected = set(albedo_protocol.Execute.__annotations__)
    if frame.get("cell_metrics_v1") is not True:
        expected.remove("cell_metrics_v1")
    if frame.keys() != expected:
        raise ValueError("execute keys differ from the kernel contract")


def cast_str(value: object) -> str:
    assert isinstance(value, str)
    return value


def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _daemon_packets(cases: list[object]) -> list[object]:
    return [read_daemon_packet(case) for case in cases if isinstance(case, dict)]


PYTHON_OPS: dict[str, Callable[[list[object]], list[object]]] = {
    "daemon_packets": _daemon_packets,
}


# The kernel's packets, generated.

ids = st.text(max_size=12)
small_ints = st.integers(min_value=-(2**70), max_value=2**70)
scalars = (
    st.none()
    | st.booleans()
    | st.integers()
    | st.floats(allow_nan=False, allow_infinity=False)
    | st.text(max_size=16)
)
json_values = st.recursive(
    scalars,
    lambda inner: (
        st.lists(inner, max_size=4)
        | st.dictionaries(st.text(max_size=8), inner, max_size=4)
    ),
    max_leaves=12,
)
json_objects = st.dictionaries(st.text(max_size=8), json_values, max_size=4)


def _frame(kind: str, **fields: st.SearchStrategy[object]) -> st.SearchStrategy:
    """A frame of `kind` with its fields and some unknown extra ones, which
    never replace the typed ones."""
    typed = st.fixed_dictionaries({"type": st.just(kind), **fields})
    extra = st.dictionaries(
        # The daemon puts a binary packet's payload under `data`.
        st.text(max_size=8).filter(
            lambda key: key not in ("type", "data") and key not in fields
        ),
        json_values,
        max_size=2,
    )
    return st.builds(lambda frame, more: {**more, **frame}, typed, extra)


optional_int = st.none() | small_ints
statuses = st.sampled_from(
    ["ok", "error", "timeout", "interrupted", "cancelled", "killed", "unknown"]
) | st.text(max_size=8)

# Every type the daemon's `frame.read` names, and types it treats as other.
kernel_frames = st.one_of(
    _frame("ready", pid=small_ints, pgid=optional_int, leader=st.none() | ids),
    _frame("startup_error", message=st.text()),
    _frame("call", id=ids, method=st.text(max_size=16), args=json_objects),
    _frame("done", id=ids, status=statuses, result=json_values),
    _frame("job", id=ids, service=st.booleans()),
    _frame("job_start", id=ids, pgid=small_ints),
    _frame("job_stop", id=ids, ok=st.booleans()),
    _frame("cleanup", module=st.text(max_size=16)),
    _frame("cells", live=small_ints, quiescent=st.booleans()),
    _frame("jobs", live=small_ints, items=st.lists(json_objects, max_size=3)),
    _frame("trace", id=ids, events=st.lists(json_values, max_size=3)),
    _frame("hook_scope", id=ids, ok=st.booleans()),
    _frame("job_list", id=ids, ok=st.booleans(), jobs=st.lists(json_objects)),
    _frame("job_read", id=ids, ok=st.booleans(), text=st.text()),
    _frame("cell_claim", id=ids, ok=st.booleans(), done=json_objects),
    _frame("invoked", id=ids, ok=st.just(True), value=json_values),
    _frame("mirror", handle=ids, seen=small_ints, tail=st.text()),
    _frame(
        "introspected",
        id=ids,
        names=st.lists(st.text(max_size=8), max_size=3),
        handles=st.just([]),
    ),
)
blob_frames = _frame(
    "blob",
    id=ids,
    digest=st.text(max_size=16),
    part=st.integers(0, 10),
    parts=st.integers(1, 10),
)
seqs = st.integers(min_value=1, max_value=2**62)


@st.composite
def kernel_packets(draw: st.DrawFn) -> dict[str, object]:
    """One packet a kernel writes, with what the daemon must read from it."""
    choice = draw(st.integers(0, 9))
    if choice <= 5:
        frame = draw(kernel_frames)
        seq, ack = draw(seqs), draw(st.integers(0, 2**62))
        data = albedo_link.envelope(seq, ack, albedo_link.encode(frame))
        return {
            "packet": data,
            "expect": "framed",
            "seq": seq,
            "ack": ack,
            "frame": frame,
        }
    if choice == 6:
        frame = draw(blob_frames)
        seq, ack = draw(seqs), draw(st.integers(0, 2**62))
        payload = draw(st.binary(max_size=64))
        data = albedo_link.packet(seq, ack, albedo_link.encode(frame), payload)
        return {
            "packet": data,
            "expect": "framed",
            "seq": seq,
            "ack": ack,
            "frame": frame,
            "data": payload,
        }
    if choice == 7:
        ack = draw(st.integers(0, 2**62))
        return {
            "packet": albedo_link.encode({"ack": ack}),
            "expect": "acked",
            "ack": ack,
        }
    if choice == 8:
        seq = draw(st.integers(0, 2**62))
        return {
            "packet": albedo_link.encode({"pong": seq}),
            "expect": "pong",
            "seq": seq,
        }
    hello = draw(json_objects)
    return {
        "packet": albedo_link.encode({"hello": hello}),
        "expect": "hello",
        "hello": hello,
    }


# Values a host call's arguments can hold that JSON writers disagree on:
# NaN and the infinities, and lone surrogates, as a path decoded with
# surrogateescape carries.
awkward_text = st.text(
    st.characters(min_codepoint=0xD800, max_codepoint=0xDFFF) | st.characters(),
    max_size=4,
)
awkward_scalars = (
    st.floats()
    | st.sampled_from([float("nan"), float("inf"), float("-inf")])
    | awkward_text
)
awkward_values = st.recursive(
    awkward_scalars | scalars,
    lambda inner: (
        st.lists(inner, max_size=3) | st.dictionaries(awkward_text, inner, max_size=3)
    ),
    max_leaves=6,
)
unreadable_call_frames = st.fixed_dictionaries(
    {
        "type": st.just("call"),
        "id": ids,
        "method": st.text(max_size=8),
        "args": st.dictionaries(awkward_text, awkward_values, max_size=3),
    }
)


def _nested(depth: int) -> bytes:
    return b"[" * depth + b"]" * depth


@st.composite
def near_valid_kernel_packets(draw: st.DrawFn) -> bytes:
    """A kernel packet with one constraint broken, or bytes no kernel writes."""
    valid = draw(kernel_packets())["packet"]
    assert isinstance(valid, bytes)
    choice = draw(st.integers(0, 9))
    if choice == 0:
        return valid[: draw(st.integers(0, max(0, len(valid) - 1)))]
    if choice == 1:
        # A binary packet whose declared envelope size is wrong.
        envelope = albedo_link.encode({"seq": 1, "ack": 0, "frame": {"type": "blob"}})
        size = draw(st.integers(0, 2**32 - 1).filter(lambda n: n != len(envelope)))
        return (
            b"\x00" + struct.pack(">I", size) + envelope + draw(st.binary(max_size=8))
        )
    if choice == 2:
        frame = draw(st.lists(json_values, max_size=3) | st.text() | st.integers())
        return albedo_link.envelope(1, 0, json.dumps(frame).encode())
    if choice == 3:
        seq = draw(st.floats() | st.text(max_size=3) | st.booleans() | st.none())
        return json.dumps(
            {"seq": seq, "ack": 0, "frame": {"type": "job", "id": ""}}
        ).encode()
    if choice == 4:
        # What a kernel wrote before albedo_link.encode refused these.
        bad = draw(st.sampled_from([float("nan"), float("inf"), float("-inf")]))
        return json.dumps(
            {"seq": 1, "ack": 0, "frame": {"type": "job", "id": "", "x": bad}}
        ).encode()
    if choice == 5:
        lone = draw(st.characters(min_codepoint=0xD800, max_codepoint=0xDFFF))
        return json.dumps(
            {"seq": 1, "ack": 0, "frame": {"type": "job", "id": lone}}
        ).encode()
    if choice == 6:
        depth = draw(st.integers(1, 20_000))
        return (
            b'{"seq":1,"ack":0,"frame":{"type":"job","id":"","x":'
            + _nested(depth)
            + b"}}"
        )
    if choice == 7:
        return valid + draw(st.binary(min_size=1, max_size=4))
    if choice == 8:
        return b'{"seq":1,"ack":0,"seq":2,"frame":{"type":"job","id":""}}'
    return draw(st.binary(max_size=32))
