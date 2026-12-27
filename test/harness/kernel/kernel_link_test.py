"""The kernel half of the session layer, exercised frame by frame.

Sequence, acknowledgement, and replay rules decide whether a reconnect loses
or repeats a message, and E2E cannot choose where a connection drops. These
tests drive albedo_link directly: the outbox's coalescing and bounds, replayed
daemon frames, token checks, newest-attach-wins, and resending what the daemon
never acknowledged, and a clip's raw parts, kept to be sent again.
"""

import contextlib
import hashlib
import io
import json
import os
import shutil
import socket
import struct
import sys
import tempfile
import threading
from collections.abc import Callable
from pathlib import Path
from typing import Any, Self
from unittest.mock import patch

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))
sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from hypothesis import given, settings
from hypothesis import strategies as st

import albedo_link
import hypothesis_profiles


def test_timing_cannot_push_a_valid_trace_over_the_wire_limit() -> None:
    # Control characters expand sixfold in the encoded frame.
    core = {"activities": [{"detail": "\x01" * 3000}]}
    base = {"type": "trace", "id": "cell", "trace": core}
    timing = '{"delivery":[{"serial":1}],"delivery_truncated":true}'
    frame = {**base, "delivery_json_v1": timing}
    assert albedo_link.encode_frame(frame) == albedo_link.encode(frame)
    with patch.object(albedo_link, "MAX_FRAME", len(albedo_link.encode(base)) + 40):
        assert albedo_link.encode_frame(frame) == albedo_link.encode(base)
    assert frame["delivery_json_v1"] == timing


# Frames from every coalescing kind, on a few keys so copies replace each
# other, and must-deliver kinds; padding varies the size against the bound.
outbox_frames = st.builds(
    lambda kind, key, pad: {
        "type": kind,
        **({albedo_link.COALESCE[kind]: key} if albedo_link.COALESCE.get(kind) else {}),
        "id" if kind in ("done", "call", "blob") else "pad_key": key,
        "pad": "z" * pad,
    },
    st.sampled_from(["mirror", "trace", "jobs", "cells", "done", "call", "blob"]),
    st.sampled_from(["a", "b"]),
    st.integers(0, 120),
)
outbox_operations = st.lists(
    st.one_of(
        # A clip's part carries raw bytes after its frame, which count too.
        st.tuples(st.just("add"), outbox_frames, st.integers(0, 300)),
        st.tuples(st.just("ack"), st.integers(0, 30), st.just(0)),
        st.tuples(st.just("refused"), st.just({}), st.just(0)),
    ),
    max_size=30,
)


# The kernel's unacknowledged frames, against a list model.
#
# The contract (albedo_link.Outbox): a coalescing frame replaces its older
# unacknowledged copy; past the frame or byte bound the oldest coalescing
# frames go first, and a must-deliver frame goes only when nothing else is
# left, never the newest, each counted in `dropped`; an ack drops what it
# covers; a frame the encoder refuses changes nothing.


def _model_over_bound(
    model: list[tuple[int, object, int]], frames: int, size: int
) -> bool:
    return len(model) > frames or sum(entry[2] for entry in model) > size


def _apply_model_add(
    model: list[tuple[int, object, int]],
    seq: int,
    frame: dict[str, Any],
    payload: bytes | None,
    frames: int,
    size: int,
) -> tuple[list[tuple[int, object, int]], int]:
    field = albedo_link.COALESCE.get(frame["type"], False)
    key = None
    if field is not False:
        key = (frame["type"], frame.get(field) if field else None)
        model = [entry for entry in model if entry[1] != key]
    cost = len(json.dumps(frame, separators=(",", ":"))) + len(payload or b"")
    model.append((seq, key, cost))
    while _model_over_bound(model, frames, size) and any(
        entry[1] is not None for entry in model
    ):
        model.remove(next(e for e in model if e[1] is not None))
    dropped = 0
    while _model_over_bound(model, frames, size) and len(model) > 1:
        model.pop(0)
        dropped += 1
    return model, dropped


@settings(max_examples=hypothesis_profiles.cases(200))
@given(st.integers(1, 5), st.integers(20, 400), outbox_operations)
def test_the_outbox_keeps_what_the_model_keeps(
    frames: int, size: int, operations: list[tuple[str, Any, int]]
) -> None:
    outbox = albedo_link.Outbox(frames, size)
    model: list[tuple[int, object, int]] = []  # seq, coalescing key, bytes
    seq = dropped = 0
    for operation, frame, extra in operations:
        if operation == "ack":
            outbox.ack(frame)
            model = [entry for entry in model if entry[0] > frame]
        elif operation == "refused":
            with pytest.raises(ValueError):
                outbox.add({"type": "call", "id": "x", "nan": float("nan")})
        else:
            payload = b"p" * extra if frame["type"] == "blob" else None
            seq += 1
            model, added_drops = _apply_model_add(
                model, seq, frame, payload, frames, size
            )
            dropped += added_drops
            assert outbox.add(frame, payload)[0] == seq
        assert [entry[0] for entry in outbox.pending()] == [
            entry[0] for entry in model
        ], operations
        assert outbox.dropped == dropped


def test_a_replayed_daemon_frame_is_not_applied_twice() -> None:
    inbound = albedo_link.Inbound()
    assert [inbound.accept(seq) for seq in (1, 2, 2, 1, 3)] == [
        True,
        True,
        False,
        False,
        True,
    ]


def test_job_book_follows_started_and_proven_gone_jobs() -> None:
    book = albedo_link.JobBook()
    book.observe({"type": "job_start", "id": "a", "pgid": 4242})
    book.observe({"type": "job_start", "id": "b", "pgid": 4243})
    book.observe({"type": "job", "id": "a", "cleanup": {"gone": False}})
    book.observe({"type": "job", "id": "b", "cleanup": {"gone": True}})
    book.observe({"type": "jobs", "live": 2})
    assert sorted(book.started) == ["a"]
    assert book.live() == 3


def test_job_book_keeps_the_remote_jobs_a_frame_lists() -> None:
    book = albedo_link.JobBook()
    item = {"id": "r", "command": "sleep 9", "service": False, "started": 1}
    book.observe({"type": "jobs", "live": 1, "awaited": 1, "items": [item]})
    assert book.external_jobs == [item]
    book.observe({"type": "jobs", "live": 0, "awaited": 0})
    assert book.external_jobs == []


# The daemon reads frames with OTP's `json`, which refuses NaN, Infinity and
# a string escape of a lone surrogate, and the driver abandons a kernel whose
# frame it cannot read. A host call whose arguments hold one, such as a path
# decoded with surrogateescape, must fail that call instead.

UNREADABLE = (
    float("nan"),
    float("inf"),
    float("-inf"),
    b"/tmp/\xff".decode("utf-8", "surrogateescape"),
)


@pytest.mark.parametrize("value", UNREADABLE, ids=repr)
def test_the_encoder_refuses_what_the_daemon_cannot_read(value: object) -> None:
    with pytest.raises(ValueError):
        albedo_link.encode({"type": "call", "id": "c", "args": {"x": value}})


def test_text_outside_ascii_still_crosses() -> None:
    frame = {"type": "call", "id": "c", "args": {"x": "é\u2028😀"}}
    assert json.loads(albedo_link.encode(frame)) == frame


def test_a_frame_nested_past_the_reader_is_refused_as_invalid() -> None:
    """A host reply holding deeply nested data is valid JSON the daemon
    writes, but Python's reader recurses on it. Its RecursionError would
    escape the session, which handles only the errors of a bad stream."""
    # macOS gives Python a stack that takes 100,000 levels.
    depth = 1_000_000
    data = b'{"seq":1,"ack":0,"frame":{"type":"reply","id":"r","value":'
    data += b'{"ok":true,"value":' + b"[" * depth + b"]" * depth + b"}}}"
    stream = io.BytesIO(struct.pack(">I", len(data)) + data)
    with pytest.raises(ValueError):
        albedo_link.read_frame(stream.read)


class Link:
    """A SocketLink serving from a fresh run directory, and every connection
    attached to it. Frames the daemon sends go to `handler`, which keeps
    them in `received` unless a test replaces it."""

    def __init__(self) -> None:
        self.run_dir = tempfile.mkdtemp(prefix="link-")
        self.received: list[Any] = []
        self.handler: Callable[[object], None] = self.received.append
        self.connections: list[socket.socket] = []
        self.link = albedo_link.SocketLink(
            self.run_dir,
            "secret",
            lambda: {"pid": os.getpid()},
            bundle="bundle",
            grace=60,
        )
        threading.Thread(target=self.serve, daemon=True).start()

    def dispatch(self, frame: object) -> None:
        self.handler(frame)

    def serve(self) -> None:
        with contextlib.suppress(OSError):
            self.link.serve(self.dispatch)

    def __enter__(self) -> Self:
        return self

    def __exit__(self, *_: object) -> None:
        self.link.listener.close()
        shutil.rmtree(self.run_dir, ignore_errors=True)
        for connection in self.connections:
            connection.close()

    def attach(self, token: str = "secret", ack: int = 0) -> tuple[socket.socket, Any]:
        connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.connections.append(connection)
        connection.settimeout(5)
        connection.connect(str(Path(self.run_dir) / albedo_link.SOCKET))
        attach = {"attach": {"token": token, "ack": ack, "grace": 30}}
        albedo_link.write_frame(connection.send, albedo_link.encode(attach))
        return connection, albedo_link.read_frame(connection.recv)


def frames(connection: socket.socket, count: int) -> list[Any]:
    return [albedo_link.read_frame(connection.recv) for _ in range(count)]


def test_a_wrong_token_is_refused() -> None:
    with Link() as link:
        _, answer = link.attach(token="guess")
        assert answer == {"refused": "wrong token"}
        assert not link.link.attached()


def test_reattach_resends_only_what_was_not_acknowledged() -> None:
    with Link() as link:
        first, hello = link.attach()
        assert (hello["hello"]["epoch"], hello["hello"]["ack"]) == (1, 0)
        assert link.link.grace == 30
        for n in range(3):
            link.link.send({"type": "call", "id": str(n)})
        assert [f["seq"] for f in frames(first, 3)] == [1, 2, 3]
        albedo_link.write_frame(
            first.send,
            albedo_link.encode(
                {"seq": 1, "ack": 1, "frame": {"type": "release", "handle": "h"}}
            ),
        )
        assert albedo_link.read_frame(first.recv) == {"ack": 1}
        second, hello = link.attach(ack=2)
        # Newest attach wins: the first connection is cut off.
        assert first.recv(1) == b""
        assert (hello["hello"]["epoch"], hello["hello"]["ack"]) == (2, 1)
        (resent,) = frames(second, 1)
        assert (resent["seq"], resent["frame"]["id"]) == (3, "2")
        # The daemon replays seq 1 after its restart: it is not delivered again.
        replay = {"seq": 1, "ack": 3, "frame": {"type": "release", "handle": "h"}}
        albedo_link.write_frame(second.send, albedo_link.encode(replay))
        assert albedo_link.read_frame(second.recv) == {"ack": 1}
        assert len(link.received) == 1
        assert link.link.outbox.pending() == []


def test_a_clip_crosses_in_raw_parts_that_a_reattach_resends() -> None:
    with Link() as link:
        clip = os.urandom(albedo_link.MAX_PART * 2 + 12345)
        first, _ = link.attach()
        digests = []
        sender = threading.Thread(
            target=lambda: digests.append(link.link.send_blob("c1", clip))
        )
        sender.start()
        sent = parts_after(first, 3)
        sender.join(5)
        digest = hashlib.sha256(clip).hexdigest()
        assert digests == [digest]

        assert [
            (e["seq"], e["frame"]["part"], e["frame"]["parts"]) for e, _ in sent
        ] == [(1, 0, 3), (2, 1, 3), (3, 2, 3)]
        assert {e["frame"]["digest"] for e, _ in sent} == {digest}
        assert all(len(data) <= albedo_link.MAX_PART for _, data in sent)
        assert b"".join(data for _, data in sent) == clip
        second, _ = link.attach(ack=1)
        assert first.recv(1) == b""
        resent = [(e["seq"], data) for e, data in parts_after(second, 2)]
        assert resent == [(e["seq"], data) for e, data in sent[1:]]


def test_a_kept_clip_goes_again_until_newer_ones_push_it_out() -> None:
    with Link() as link:
        old, new = os.urandom(300), os.urandom(200)
        with patch.object(albedo_link, "KEPT_CLIP_BYTES", 400):
            old_digest = link.link.send_blob("c1", old)
            # the owner can lose parts it acked, so the clip is sent again.
            link.link.outbox.ack(1)
            link.link.resend_blob("c1", old_digest)
            new_digest = link.link.send_blob("c2", new)
            link.link.resend_blob("c1", old_digest)
        sent = [(seq, payload) for seq, _, payload in link.link.outbox.pending()]
        assert sent == [(2, old), (3, new)]
        assert [p.name for p in (Path(link.run_dir) / "clips").iterdir()] == [
            new_digest
        ]


def test_frames_sent_while_detached_wait_for_the_next_attach() -> None:
    with Link() as link:
        link.link.send({"type": "done", "id": "c1"})
        assert link.link.idle_for() > 0
        connection, _ = link.attach()
        (done,) = frames(connection, 1)
        assert done["frame"] == {"type": "done", "id": "c1"}
        assert link.link.idle_for() == 0


def parts_after(
    connection: socket.socket, count: int
) -> list[tuple[dict[str, Any], bytes]]:
    """`count` binary packets: each envelope and the bytes it carries."""
    read: list[tuple[dict[str, Any], bytes]] = []
    for _ in range(count):
        size = struct.unpack(">I", albedo_link.read_exact(connection.recv, 4))[0]
        packet = albedo_link.read_exact(connection.recv, size)
        assert packet[0] == 0, packet[:16]
        length = struct.unpack(">I", packet[1:5])[0]
        read.append((json.loads(packet[5 : 5 + length]), packet[5 + length :]))
    return read


# A `{"ping": n}` is answered on the reader thread, so the answer says
# whether the interpreter can run Python at all, not whether a cell is
# blocking the loop. The owner's wedge verdicts rest on that distinction,
# and no E2E scenario can hold the GIL from outside the kernel to check it.


def test_a_ping_is_answered_while_a_dispatched_frame_blocks() -> None:
    with Link() as link:
        connection, _ = link.attach()
        dispatched = threading.Event()
        gate = threading.Event()

        def park(_frame: object) -> None:
            dispatched.set()
            gate.wait()

        link.handler = park
        try:
            albedo_link.write_frame(
                connection.send,
                albedo_link.encode({"seq": 1, "ack": 0, "frame": {"type": "release"}}),
            )
            assert dispatched.wait(10), "the frame was never dispatched"
            # The dispatch for seq 1 parks this connection's reader thread, as
            # a synchronous cell parks the loop; the owner's next attach gets
            # a reader of its own, and its probe is answered at once.
            probe, _ = link.attach()
            albedo_link.write_frame(probe.send, albedo_link.encode({"ping": 7}))
            assert albedo_link.read_frame(probe.recv) == {"pong": 7}
        finally:
            gate.set()
