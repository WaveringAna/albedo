"""The staged bridge as the supervisor of one visiting kernel, as an ssh
command runs it.

A paired companion and this process serve the same visits; only the reach
differs. The visitor has the stdio of the ssh command, and the daemon's
promotion reaches the socket the offer publishes. The real bridge and kernel
run here with no daemon.
"""

import json
import os
import secrets
import select
import subprocess
import sys
from contextlib import ExitStack
from pathlib import Path
from typing import Any

import pytest

import albedo_bridge
import albedo_link
import albedo_ssh
import subproc
from kernel_owner_support import ROOT
from wait import wait_until

BRIDGE = ROOT / "python" / "albedo_bridge.py"
STAGED = ".albedo-remote"
IDENTITY = {"id": "parent", "name": "original", "depth": 0}
ANSWER = {"ok": True, "value": IDENTITY}


def frame(stream: Any) -> dict[str, Any]:
    result = albedo_link.read_frame(stream.read)
    assert isinstance(result, dict)
    return result


class Visit:
    """A bridge started as the daemon's ssh command starts it, with the
    visitor's end of its stdio and the reply to its kernel request."""

    def __init__(
        self,
        home: Path,
        stack: ExitStack,
        *,
        modules: list[str] | None = None,
        bundle: str | None = None,
        cwd: Path | str | None = None,
    ) -> None:
        self.home = home
        env = {**os.environ, "HOME": str(home), "ALBEDO_HOME": str(home)}
        self.process = subproc.popen(
            [sys.executable, "-u", str(BRIDGE), "--frame"],
            bufsize=0,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=home,
            env=env,
        )
        stack.callback(self.process.kill)
        assert self.process.stdin and self.process.stdout
        self.stdin = self.process.stdin
        self.fd = self.process.stdout.fileno()
        self.write({"bridge": {"argv": ["visit", "box"]}})
        header = {
            "version": 1,
            "op": "kernel",
            "host": "box",
            "parent": "parent",
            "cwd": str(cwd or home),
            "modules": ["agents"] if modules is None else modules,
            "bundle": bundle or albedo_ssh.staged_name(),
        }
        albedo_link.write_all(self.stdin.write, json.dumps(header).encode() + b"\n")
        assert select.select([self.fd], [], [], 30)[0], "no reply from visit"
        self.reply: dict[str, Any] = json.loads(self.process.stdout.readline())
        self.handle = self.reply.get("visit")

    def write(self, message: dict[str, object]) -> None:
        albedo_link.write_frame(self.stdin.write, albedo_link.encode(message))

    def read(self, size: int) -> bytes:
        assert select.select([self.fd], [], [], 30)[0], "visit stalled"
        return os.read(self.fd, size)

    def control(self) -> Path:
        assert isinstance(self.handle, str)
        return self.home / STAGED / "visits" / self.handle[:16] / "control.sock"

    def promote(self, **changes: object) -> subprocess.CompletedProcess[bytes]:
        run_dir = self.home / STAGED / "run" / secrets.token_hex(8)
        body = {
            "visit": self.handle,
            "parent": "parent",
            "cwd": str(self.home),
            "modules": ["agents", "remote"],
            "run_dir": str(run_dir),
            "token": secrets.token_hex(32),
            **changes,
        }
        return subproc.run(
            [sys.executable, "-u", str(BRIDGE), "promote"],
            input=f"{self.handle}\n{json.dumps(body)}\n".encode(),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=self.home,
            env={**os.environ, "HOME": str(self.home), "ALBEDO_HOME": str(self.home)},
            timeout=30,
        )


@pytest.mark.parametrize(
    "changes",
    [
        {"modules": ["not-a-plugin"]},
        {"modules": ["agents", "remote"]},
        {"bundle": ".albedo-remote/0000000000000000"},
        {"cwd": "/no/such/folder"},
    ],
)
def test_a_visit_the_host_refuses_never_starts_a_kernel(
    tmp_path: Path, changes: dict[str, Any]
) -> None:
    with ExitStack() as stack:
        visit = Visit(tmp_path, stack, **changes)
        assert visit.reply["ok"] is False, visit.reply
        assert visit.read(1) == b""
        assert visit.process.wait(timeout=10) == 0
    assert list((tmp_path / STAGED).glob("visits/*")) == []
    assert not (tmp_path / STAGED / "run").exists()


def test_a_plugin_the_kernel_cannot_import_ends_its_visit_cleanly(
    tmp_path: Path,
) -> None:
    with ExitStack() as stack:
        visit = Visit(tmp_path, stack, modules=["nope"])
        assert visit.reply["ok"] is True, visit.reply
        failure = frame(visit)
        assert failure["type"] == "startup_error"
        assert "albedo_plugins.nope" in failure["message"]
        assert visit.read(1) == b""
        assert visit.process.wait(timeout=10) == 0
    assert list((tmp_path / STAGED).glob("visits/*")) == []


def test_a_promotion_names_the_offer_and_leaves_the_visitor(tmp_path: Path) -> None:
    with ExitStack() as stack:
        visit = Visit(tmp_path, stack)
        assert visit.reply["ok"] is True, visit.reply
        assert visit.reply["cwd"] == str(tmp_path)
        control = visit.control()
        assert control.exists()
        initial = frame(visit)
        # A kernel that is not idle yet refuses, and stays its visitor's.
        refused = visit.promote()
        assert (refused.returncode, refused.stderr[-40:]) == (
            1,
            b"promotion refused: visiting kernel busy\n",
        ), refused
        # The offer binds the parent, folder and modules of the visit.
        for changes in (
            {"cwd": "/"},
            {"modules": ["files", "remote"]},
            {"parent": "other"},
        ):
            refused = visit.promote(**changes)
            assert refused.returncode == 1, refused
            assert b"visit does not match child session" in refused.stderr
        visit.write({"type": "reply", "id": initial["id"], "value": ANSWER})
        assert frame(visit)["type"] == "ready"
        token = secrets.token_hex(32)
        run_dir = tmp_path / STAGED / "run" / secrets.token_hex(8)
        accepted = visit.promote(run_dir=str(run_dir), token=token)
        assert (accepted.returncode, accepted.stdout) == (0, b"accepted\n"), accepted
        # The visitor's stdio ends with the visit; the parent alias is gone.
        assert visit.read(1) == b""
        assert visit.process.wait(timeout=10) == 0
        assert not control.parent.exists()
        # A reattach after an upgrade finds the interpreter and bundle as the
        # bridge's own start records them.
        bundle = Path(albedo_bridge.KERNEL).parent
        assert (
            run_dir / "bridge-launch"
        ).read_text() == f"{sys.executable}\n{bundle}\n"
        # The kernel now belongs to whoever holds the token, on its own socket.
        child = albedo_bridge.connect(str(run_dir))
        assert child is not None
        with child:
            child.settimeout(30)
            stream = child.makefile("rb")
            albedo_link.write_frame(
                child.send,
                albedo_link.encode({"attach": {"token": token, "ack": 0, "grace": 5}}),
            )
            hello = frame(stream)["hello"]
            assert hello["epoch"] == 1 and not hello["ready"]
            pending = frame(stream)
            albedo_link.write_frame(
                child.send,
                albedo_link.encode(
                    {
                        "seq": 1,
                        "ack": pending["seq"],
                        "frame": {
                            "type": "reply",
                            "id": pending["frame"]["id"],
                            "value": ANSWER,
                        },
                    }
                ),
            )
            while frame(stream).get("frame", {}).get("type") != "ready":
                pass
            while not (idle := frame(stream)).get("frame", {}).get("quiescent"):
                pass
            albedo_link.write_frame(
                child.send,
                albedo_link.encode(
                    {"seq": 2, "ack": idle["seq"], "frame": {"type": "shutdown"}}
                ),
            )
    wait_until(lambda: not run_dir.exists(), 10, "the kernel kept its run directory")


def test_a_visitor_that_leaves_without_a_promotion_loses_its_kernel(
    tmp_path: Path,
) -> None:
    with ExitStack() as stack:
        visit = Visit(tmp_path, stack)
        assert visit.reply["ok"] is True, visit.reply
        control = visit.control()
        assert control.exists()
        assert frame(visit)["method"] == "agents.self"
        visit.stdin.close()
        assert visit.process.wait(timeout=10) == 0
        assert not control.parent.exists()
    assert not (tmp_path / STAGED / "run").exists()
