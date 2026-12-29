"""Drive the session driver's commands over a local stand-in for the peer link."""

import asyncio
import hashlib
import json
import tempfile
from pathlib import Path
from typing import Any

import pytest

import albedo_bridge
import albedo_link
import albedo_ssh
from mesh.controller import Controller
from mesh.membership import Peer
from mesh.wire import receive, send

ME = Peer("a" * 64, "visitor", "127.0.0.1:1")
BOX = Peer("b" * 64, "box", "127.0.0.1:2")
TARGET = "iroh://" + BOX.id


async def frame(reader: asyncio.StreamReader) -> Any:
    size = int.from_bytes(await reader.readexactly(4))
    return json.loads(await reader.readexactly(size))


async def exercise(workspace: Path, home: Path) -> None:
    control = Controller(home, ME, workspace, ["run", "remote"], local=True)
    control.book.add(BOX, "c" * 64)

    async def dial(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        assert await receive(reader) == BOX.address()
        send(writer, {"ok": True})
        assert await receive(reader) == {"op": "open", "service": "kernel"}
        send(writer, {"ok": True})
        control.visits.accept(reader, writer)
        await writer.wait_closed()

    async def launch(action: str) -> asyncio.subprocess.Process:
        commands = albedo_ssh.commands(TARGET, "")
        argv = commands["argv"]
        assert isinstance(argv, list)
        return await asyncio.create_subprocess_exec(
            *argv,
            str(commands[action]),
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
        )

    async def call(action: str, line: str) -> bytes:
        helper = await launch(action)
        data, _ = await helper.communicate((line + "\n").encode())
        assert helper.returncode == 0
        return data

    run = home / ".albedo-remote/run" / ("1" * 16)

    async def bridge(*argv: str) -> asyncio.subprocess.Process:
        child = await launch("bridge")
        assert child.stdin
        for packet in [
            {"bridge": {"argv": list(argv), "cwd": str(workspace)}},
            {"attach": {"token": "example", "ack": 0, "grace": 5}},
        ]:
            albedo_link.write_frame(child.stdin.write, albedo_link.encode(packet))
        return child

    try:
        async with (
            asyncio.timeout(20),
            await control.listeners.listen(home / "mesh/control.sock", control.control),
            await control.listeners.listen(home / "mesh/dial.sock", dial),
        ):
            ready = await asyncio.to_thread(albedo_ssh.probe, TARGET)
            assert ready["state"] == "ready" and ready["home"] == str(home)
            gather = json.dumps({"route": "project", "dir": str(workspace)})
            (home / "outside.md").write_text("private")
            (workspace / "link.md").symlink_to(home / "outside.md")
            (workspace / "instructions.md").write_text("shared")
            found = json.loads(await call("gather", gather))
            assert set(found["files"]) == {"instructions.md"}
            first = await bridge("start", str(run), '["run", "remote"]')
            assert first.stdout and first.stdin
            assert "bridge" in await frame(first.stdout)
            hello = (await frame(first.stdout))["hello"]
            first.stdin.close()
            await first.wait()
            again = await bridge("attach", str(run))
            assert again.stdout
            assert "bridge" in await frame(again.stdout)
            resumed = (await frame(again.stdout))["hello"]
            assert resumed["pid"] == hello["pid"] and resumed["epoch"] == 2
            data = b"saved namespace"
            digest = hashlib.sha256(data).hexdigest()
            original = run / "namespace.state.originals" / (digest + ".state")
            original.parent.mkdir()
            original.write_bytes(data)
            await asyncio.to_thread(
                albedo_ssh.fetch_snapshot,
                TARGET,
                str(run / "namespace.state"),
                str(home),
                digest,
            )
            assert (home / original.name).read_bytes() == data
            targets = [{**hello, "label": "kernel"}]
            stopped = json.loads(await call("signal", json.dumps({"targets": targets})))
            assert stopped["ok"]
            await again.wait()
            await call("remove", str(run))
            assert not run.exists()
            assert await (await bridge("attach", str(run))).wait() == albedo_bridge.GONE
            control.book.revoke(BOX)
            stale = await asyncio.to_thread(albedo_ssh.probe, TARGET)
            assert stale["state"] == "unreachable" and "revoked" in str(stale["detail"])
    finally:
        await control.stop()


def test_session_reattaches_to_its_paired_kernel(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    with tempfile.TemporaryDirectory(dir="/tmp") as directory:
        home = Path(directory)
        (home / "mesh").mkdir(mode=0o700)
        monkeypatch.setenv("HOME", directory)
        monkeypatch.setenv("ALBEDO_HOME", directory)
        asyncio.run(exercise(tmp_path, home))
