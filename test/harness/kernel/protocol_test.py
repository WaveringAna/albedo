"""Strict inbound validation at the kernel and remote boundaries.

E2E drives valid frames through a real kernel, so it cannot show that a
malformed frame is refused before the event loop, or that a frame the daemon
never sends (a non-boolean `snapshots`, an integer for a boolean) is rejected
instead of being treated as truthy. These tests call the two public parsers
in `albedo_protocol` directly, with valid wire frames and with the coercions
strict validation exists to refuse.
"""

import sys
from pathlib import Path

import pytest

import subproc
from albedo_protocol import parse_incoming, parse_remote

ROOT = Path(__file__).resolve().parents[3]

VALID_INCOMING: list[dict[str, object]] = [
    {
        "type": "execute",
        "id": "c1",
        "code": "x = 1",
        "turn": "t1",
        "durable": True,
        "snapshots": True,
        "max_edge": 100,
        "text_only": False,
        "timeout_ms": 1000,
    },
    {"type": "execute", "id": "c1", "code": "x = 1"},
    {"type": "reply", "id": "r1", "value": {"ok": True, "value": [1, 2]}},
    {
        "type": "reply",
        "id": "r1",
        "value": {"ok": False, "code": "E", "message": "bad"},
    },
    {"type": "interrupt", "id": "c1", "reason": "deadline"},
    {"type": "interrupt", "id": "c1"},
    {"type": "shutdown"},
    {
        "type": "invoke",
        "id": "i1",
        "name": "run",
        "args": [1],
        "kwargs": {"a": 1},
        "await": True,
    },
    {"type": "invoke", "id": "i1", "target": {"handle": "h1"}},
    {"type": "invoke", "id": "i1", "target": {"pending": "p1"}},
    {
        "type": "invoke",
        "id": "i1",
        "name": "run",
        "then": [
            {"id": "i2", "name": "pipe", "target": {"pending": "i1"}},
            {"id": "i3", "name": "pipe", "target": {"pending": "i2"}, "args": ["x"]},
        ],
    },
    {"type": "introspect", "id": "n1"},
    {"type": "release", "handle": "h1"},
    {"type": "snapshot", "id": "s1", "path": "/tmp/state"},
    {"type": "restore", "id": "s1", "path": "/tmp/state", "originals": "source"},
    {"type": "job_stop", "id": "j1"},
    {"type": "job_list", "id": "j1"},
    {"type": "job_read", "id": "j1", "job": "job1", "limit": 4000},
    {"type": "job_read", "id": "j1", "job": "job1", "limit": 4000, "offset": 0},
    {"type": "cell_claim", "id": "k1", "cell": "cell1"},
    {
        "type": "event",
        "id": "e1",
        "name": "mcp_event_batch",
        "payload": {"id": "sub-1", "nonce": "n1", "events": []},
    },
]

VALID_REMOTE: list[dict[str, object]] = [
    {"type": "ready", "pid": 10, "pgid": 10, "leader": None},
    {"type": "ready", "pid": 10, "pgid": None, "leader": "token"},
    {"type": "startup_error", "message": "could not start"},
    {"type": "call", "id": "c1", "method": "jobs.completed", "args": {"id": "j1"}},
    {"type": "invoked", "id": "i1", "ok": True, "value": 42},
    {"type": "invoked", "id": "i1", "ok": True, "handle": "h1"},
    {
        "type": "invoked",
        "id": "i1",
        "ok": False,
        "error": {"ename": "ValueError", "evalue": "bad", "traceback": ["line"]},
    },
    {
        "type": "introspected",
        "id": "n1",
        "names": ["run"],
        "handles": [{"id": "h1", "repr": "Job"}],
    },
    {
        "type": "mirror",
        "handle": "h1",
        "job": None,
        "seen": 3,
        "tail": "out",
        "tail_bytes": 3,
        "exit_code": None,
        "timed_out": False,
        "duration": 1.5,
    },
    {"type": "mirror", "handle": "h1", "duration": 2},
    {"type": "cleanup", "module": "run"},
    {"type": "job_stop", "id": "j1", "ok": True},
    {"type": "job_list", "id": "j1", "ok": True, "jobs": []},
    {"type": "job_read", "id": "j1", "ok": True, "output": "text"},
    {"type": "cell_claim", "id": "k1", "ok": True, "done": {"status": "ok"}},
    {"type": "job_start", "id": "j1", "service": True},
    {"type": "job", "id": "j1"},
    {"type": "trace", "id": "j1"},
    {
        "type": "done",
        "id": "d1",
        "status": "ok",
        "output": "hi",
        "value": "",
        "truncated": False,
        "images": [],
        "duration": 0,
    },
    {"type": "cells", "count": 2},
]


SNAPSHOTS_BASE: dict[str, object] = {"type": "execute", "id": "c1", "code": "x = 1"}
CHAINED_CALL = {"id": "i2", "name": "pipe", "target": {"pending": "i1"}}
SECRET = "input-value-that-must-not-leak"
BAD_INCOMING: list[object] = [
    {"type": "execute", "id": "c1", "code": "x", "durable": 1},
    {"type": "execute", "id": "c1", "code": "x", "text_only": "false"},
    {"type": "execute", "id": "c1", "code": "x", "max_edge": True},
    {"type": "execute", "id": "c1", "code": "x", "max_edge": 1.0},
    {"type": "execute", "id": "c1", "code": "x", "timeout_ms": "1000"},
    {"type": "execute", "id": "c1", "code": "x", "timeout_ms": None},
    {"type": "execute", "id": 1, "code": "x"},
    {"type": "execute", "id": "c1", "code": 1},
    {"type": "execute", "id": "c1"},
    {"type": "reply", "id": "r1", "value": {"ok": 1, "value": 1}},
    {"type": "reply", "id": "r1", "value": {"ok": True}},
    {"type": "reply", "id": "r1", "value": {"ok": False, "code": "E"}},
    {"type": "interrupt", "id": "c1", "reason": "bogus"},
    {"type": "invoke", "id": "i1", "await": 1},
    {"type": "invoke", "id": "i1", "args": {"not": "a list"}},
    {"type": "invoke", "id": "i1", "kwargs": {1: "x"}},
    {"type": "job_read", "id": "j1", "job": "job1", "limit": True},
    {"type": "event", "id": "e1", "name": "mcp_event_batch", "payload": []},
    {"type": "event", "id": "e1", "name": "mcp_event_batch"},
    {"type": "event", "id": "e1", "payload": {}},
    {"type": "event", "name": "mcp_event_batch", "payload": {}},
    {"type": "unknown", "id": "x"},
    {
        "type": "execute",
        "id": "c1",
        "code": "x",
        "unknown_type_field": 1,
        "max_edge": "wide",
    },
    {},
    {"id": "c1"},
    [],
    "execute",
    None,
]

BAD_REMOTE: list[object] = [
    {"type": "ready", "pid": True, "pgid": None, "leader": None},
    {"type": "ready", "pid": "10", "pgid": None, "leader": None},
    {"type": "ready", "pid": 10, "pgid": None},
    {"type": "call", "id": "c1", "method": "m", "args": []},
    {"type": "invoked", "id": "i1", "ok": 1, "value": 1},
    {"type": "invoked", "id": "i1", "ok": False},
    {"type": "invoked", "id": "i1", "ok": True},
    {
        "type": "invoked",
        "id": "i1",
        "ok": False,
        "error": {"ename": "E", "evalue": "v", "traceback": [1]},
    },
    {"type": "introspected", "id": "n1", "names": [1], "handles": []},
    {"type": "introspected", "id": "n1", "names": [], "handles": [{"id": "h"}]},
    {"type": "mirror", "handle": "h", "seen": "3"},
    {"type": "mirror", "handle": "h", "duration": True},
    {"type": "job_list", "id": "j1", "ok": 1},
    {"type": "cell_claim", "ok": True},
    {"type": "unknown", "id": "x"},
    {},
    None,
]


@pytest.mark.parametrize("message", VALID_INCOMING)
def test_valid_frames_pass_unchanged(message: dict[str, object]) -> None:
    assert parse_incoming(message) == message


@pytest.mark.parametrize("bad", [1, 0, "yes", "true", None, [], [True]])
def test_snapshots_must_be_a_boolean(bad: object) -> None:
    # Regression: `snapshots` was declared but never checked, so any
    # truthy value enabled trace snapshots. Strict validation refuses
    # every non-boolean, including an explicit null.
    false = {**SNAPSHOTS_BASE, "snapshots": False}
    assert parse_incoming(false) == false
    with pytest.raises(ValueError):
        parse_incoming({**SNAPSHOTS_BASE, "snapshots": bad})


@pytest.mark.parametrize("frame", BAD_INCOMING)
def test_strict_types_are_not_coerced(frame: object) -> None:
    with pytest.raises(ValueError):
        parse_incoming(frame)


@pytest.mark.parametrize(
    "target",
    [{"handle": "h", "pending": "p"}, {"other": "h"}, {}, {"handle": 1}, "h"],
)
def test_invoke_target_names_exactly_one_handle_or_pending(target: object) -> None:
    with pytest.raises(ValueError):
        parse_incoming({"type": "invoke", "id": "i1", "target": target})


@pytest.mark.parametrize(
    "then",
    [
        [{**CHAINED_CALL, "target": {"pending": "elsewhere"}}],
        [{**CHAINED_CALL, "target": {"handle": "i1"}}],
        [{**CHAINED_CALL, "id": "i3", "target": {"pending": "i2"}}, CHAINED_CALL],
        [{"id": "i2", "target": {"pending": "i1"}}],
        [{**CHAINED_CALL, "args": "x"}],
        ["i2"],
        CHAINED_CALL,
    ],
)
def test_a_chained_call_follows_a_call_its_frame_carries(then: object) -> None:
    # The receiver makes each chained call on a result it already has; one
    # naming anything else could only wait, and the wait is the race the
    # chain exists to remove.
    with pytest.raises(ValueError):
        parse_incoming({"type": "invoke", "id": "i1", "name": "run", "then": then})


@pytest.mark.parametrize(
    "frame",
    [
        {"type": "execute", "id": "c1", "code": "x", "timeout_ms": SECRET},
        {"type": "execute", "id": "c1", "code": [SECRET]},
        {"type": "reply", "id": "r1", "value": {"ok": SECRET, "value": 1}},
    ],
)
def test_validation_errors_do_not_leak_input_values(frame: object) -> None:
    # A frame can carry cell source or a host token; the ValueError a
    # caller logs must name the field, never echo the value it held.
    with pytest.raises(ValueError) as caught:
        parse_incoming(frame)
    assert SECRET not in str(caught.value)


def test_unknown_fields_are_kept() -> None:
    message: dict[str, object] = {
        "type": "execute",
        "id": "c1",
        "code": "x",
        "future_field": {"a": 1},
    }
    assert parse_incoming(message) == message


def test_validation_does_not_import_pydantic() -> None:
    # Every kernel pays for what its first frame imports. Validation must
    # stay lightweight: Pydantic is bundled for cells, not for the wire.
    code = (
        "import sys\n"
        f"sys.path.insert(0, {str(ROOT / 'python')!r})\n"
        "import albedo_layout\n"
        "from albedo_protocol import parse_incoming, parse_remote\n"
        "parse_incoming({'type': 'execute', 'id': 'c1', 'code': 'x = 1'})\n"
        "parse_remote({'type': 'ready', 'pid': 1, 'pgid': None, 'leader': None})\n"
        "assert 'pydantic' not in sys.modules, "
        "'protocol validation imported pydantic'\n"
        "assert 'pydantic_core' not in sys.modules\n"
    )
    result = subproc.run(
        [sys.executable, "-c", code],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr


@pytest.mark.parametrize("message", VALID_REMOTE)
def test_remote_valid_frames_pass_unchanged(message: dict[str, object]) -> None:
    assert parse_remote(message) == message


@pytest.mark.parametrize("frame", BAD_REMOTE)
def test_remote_strict_types_are_not_coerced(frame: object) -> None:
    with pytest.raises(ValueError):
        parse_remote(frame)


def test_remote_validation_errors_do_not_leak_input_values() -> None:
    with pytest.raises(ValueError) as caught:
        parse_remote({"type": "ready", "pid": SECRET, "pgid": None, "leader": None})
    assert SECRET not in str(caught.value)


def test_done_and_cells_frames_keep_their_payload() -> None:
    done: dict[str, object] = {
        "type": "done",
        "id": "d1",
        "status": "ok",
        "output": "hi",
        "value": "",
    }
    assert parse_remote(done) == done
    assert parse_remote({"type": "cells", "count": 2}) == {"type": "cells", "count": 2}
