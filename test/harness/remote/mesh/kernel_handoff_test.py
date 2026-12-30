"""Exercise the failure boundary the paired daemon cannot interrupt on cue."""

import json
import os
import secrets
import socket
import sys
from contextlib import ExitStack
from pathlib import Path
from typing import Any

import pytest

import albedo_bridge
import albedo_link
import subproc
from kernel_owner_support import KERNEL


def write(channel: socket.socket, frame: dict[str, Any]) -> None:
    albedo_link.write_frame(channel.send, albedo_link.encode(frame))


def read(channel: socket.socket) -> dict[str, Any]:
    frame = albedo_link.read_frame(channel.recv)
    assert isinstance(frame, dict)
    return frame


def check_rebind(child: socket.socket, pending: dict[str, Any], valid: bool) -> None:
    identity = {"id": "child", "name": "next", "depth": 1} if valid else {}
    reply = {
        "type": "reply",
        "id": pending["frame"]["id"],
        "value": {"ok": True, "value": identity},
    }
    write(child, {"seq": 1, "ack": pending["seq"], "frame": reply})
    answer = read(child)
    if "frame" not in answer:
        answer = read(child)
    if not valid:
        assert answer["frame"]["type"] == "startup_error"
        return
    assert answer["frame"]["type"] == "ready"
    while not (idle := read(child)).get("frame", {}).get("quiescent"):
        pass
    write(child, {"seq": 2, "ack": idle["seq"], "frame": {"type": "shutdown"}})


@pytest.mark.parametrize("valid", [True, False])
def test_owner_rebind_reaches_idle_or_exits(tmp_path: Path, valid: bool) -> None:
    directory = tmp_path / "run"
    token = secrets.token_hex(32)
    offer = {"token": token, "run_dir": str(directory)}
    with ExitStack() as stack:
        supervisor, private = socket.socketpair()
        parent, stream = socket.socketpair()
        for channel in (supervisor, parent):
            stack.enter_context(channel)
            channel.settimeout(5)
        with private, stream:
            visit = subproc.popen(
                [
                    sys.executable,
                    "-u",
                    KERNEL,
                    "--visit",
                    str(private.fileno()),
                    json.dumps(["agents"]),
                ],
                stdin=stream,
                stdout=stream,
                pass_fds=(private.fileno(),),
                cwd=tmp_path,
                env={**os.environ, "HOME": str(tmp_path), "ALBEDO_HOME": str(tmp_path)},
            )
        stack.enter_context(visit)
        stack.callback(visit.kill)
        initial = read(parent)
        assert initial["method"] == "agents.self"
        write(supervisor, offer)
        assert read(supervisor) == {"busy": True}
        assert not directory.exists()
        identity = {"id": "parent", "name": "original", "depth": 0}
        write(
            parent,
            {
                "type": "reply",
                "id": initial["id"],
                "value": {"ok": True, "value": identity},
            },
        )
        assert read(parent)["type"] == "ready"
        write(supervisor, offer)
        assert read(supervisor) == {"accepted": True}
        assert not parent.recv(1)
        for epoch in (1, 2):
            child = albedo_bridge.connect(str(directory))
            assert child is not None
            with child:
                child.settimeout(5)
                write(child, {"attach": {"token": token, "ack": 0, "grace": 5}})
                hello = read(child)["hello"]
                assert hello["pid"] == visit.pid and hello["epoch"] == epoch
                assert not hello["ready"]
                pending = read(child)
                assert pending["frame"]["method"] == "agents.self"
                if epoch == 2:
                    check_rebind(child, pending, valid)
        visit.wait(timeout=5)
        assert not directory.exists()
