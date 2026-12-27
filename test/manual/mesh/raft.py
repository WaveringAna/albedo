"""A three-home election on private loopback routes. No daemon or public relay.

In nix develop: ALBEDO_IROH_BIN=/path/to/albedo-iroh python3 test/manual/mesh/raft.py
"""

import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import beams
import subproc
from wait import wait_until


class Home:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.control = path / "mesh" / "control.sock"
        self.process: subprocess.Popen[bytes] | None = None
        self.path.mkdir(mode=0o700)
        self.control.parent.mkdir(mode=0o700)
        flag = self.control.parent / "enabled"
        flag.touch(mode=0o600)
        flag.write_text(json.dumps({"name": path.name, "relay": "local"}))

    def start(self) -> None:
        env = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.path),
            "ALBEDO_HOME": str(self.path),
            "ALBEDO_EBIN": str(beams.applications() / "albedo/ebin"),
            "ALBEDO_ERL": subproc.resolve(["erl"])[0],
        }
        self.process = subproc.popen(
            [
                os.environ["ALBEDO_KERNEL_PYTHON"],
                "-E",
                "-u",
                beams.ROOT / "python/runtime/services/mesh/serve.py",
                "--home",
                self.path,
                "--iroh",
                Path(os.environ["ALBEDO_IROH_BIN"]).resolve(strict=True),
            ],
            cwd=self.path,
            env=env,
            stdin=subprocess.PIPE,
            start_new_session=True,
        )

    def crash(self) -> None:
        child, self.process = self.process, None
        assert child and child.stdin
        os.killpg(child.pid, signal.SIGKILL)
        child.wait(timeout=10)
        child.stdin.close()

    def stop(self) -> None:
        if not self.process:
            return
        child, self.process = self.process, None
        assert child.stdin
        child.stdin.close()
        try:
            assert child.wait(timeout=25) == 0
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            child.wait()
            raise

    def call(self, op: str, **fields: object) -> dict[str, Any]:
        assert self.process and self.process.poll() is None
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(30)
            sock.connect(str(self.control))
            req = {"op": op, "session": "s", **fields}
            sock.sendall(json.dumps(req).encode() + b"\n")
            with sock.makefile("rb") as stream:
                return json.loads(stream.readline())

    def ready(self, op: str, **fields: object) -> dict[str, Any]:
        def attempt() -> dict[str, Any] | None:
            try:
                result = self.call(op, **fields)
            except FileNotFoundError, ConnectionRefusedError:
                return None
            return result if result["ok"] else None

        return wait_until(
            attempt, 30, f"{self.path.name}: {op} timed out", interval=0.2
        )


def enroll(homes: list[Home]) -> dict[str, Home]:
    voters = {home.ready("machines")["self"]["id"]: home for home in homes}
    first, *others = homes
    for home in others:
        ticket = first.call("invite")["ticket"]
        code = home.call("join", ticket=ticket)["code"]
        assert first.call("accept", code=code)["ok"]
    wait_until(lambda: all(len(h.call("machines")["peers"]) == 2 for h in homes), 20)
    for home in homes:
        peers = [p.path.name for p in homes if p is not home]
        enabled = home.call("quorum-enable", peers=peers)
        assert enabled["ok"] and set(enabled["voters"]) == set(voters), enabled
    return voters


def exercise(homes: list[Home]) -> None:
    voters = enroll(homes)
    views = [home.ready("quorum-query") for home in homes]
    leader = voters[views[-1]["leader"]]
    epoch = views[-1]["epoch"]
    target = next(i for i, h in voters.items() if h is not leader)
    checkpoint = {"position": 42}
    saved = leader.call(
        "quorum-append",
        epoch=epoch,
        key="checkpoint",
        kind="checkpoint",
        payload=checkpoint,
    )
    assert saved["ok"], saved
    transfer = leader.call("quorum-handoff", epoch=epoch, target=target)
    assert transfer["ok"] and transfer["leader"] == target, transfer
    term = transfer["epoch"]
    assert term > epoch
    pending = {"kind": "pending", "key": "tool", "payload": {"cell": 17}}
    assert voters[target].call("quorum-append", epoch=term, **pending)["ok"]
    voters[target].crash()
    after = leader.ready("quorum-query")
    assert after["epoch"] > term and after["pending"] == "tool", after
    elected = voters[after["leader"]]
    assert not elected.call("quorum-acquire")["ok"]
    assert not elected.call("quorum-append", epoch=term, **pending)["ok"]
    replay = elected.call("quorum-append", epoch=after["epoch"], **pending)
    assert replay["duplicate"] and replay["revision"] == 2, replay
    for home in homes:
        if home is not elected:
            home.stop()
    receipt = {"kind": "receipt", "key": "done", "effect": "tool", "payload": {}}
    assert not elected.call("quorum-append", epoch=after["epoch"], **receipt)["ok"]
    elected.stop()
    for home in homes:
        home.start()
    restored = homes[0].ready("quorum-query", key="tool")
    assert restored["checkpoint"] == checkpoint and restored["pending"] == "tool", (
        restored
    )
    assert restored["entry"]["payload"] == pending["payload"]
    owner = voters[restored["leader"]]
    assert owner.call("quorum-append", epoch=restored["epoch"], **receipt)["ok"]
    assert owner.call("quorum-acquire")["ok"]
    for home in homes:
        final = home.ready("quorum-query", key="done")
        assert final["revision"] == 3 and final["entry"]["effect"] == "tool", final


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/tmp") as root, ExitStack() as stack:
        group = [Home(Path(root) / name) for name in "abc"]
        for member in group:
            stack.callback(member.stop)
            member.start()
        exercise(group)
    print("handoff, failover, minority refusal and receipt recovery passed")
