"""The optional rust fixture connects two separate pinned endpoints."""

import asyncio
import os
from collections.abc import AsyncGenerator
from contextlib import asynccontextmanager
from pathlib import Path
from unittest.mock import patch

import albedo_visits


class Peer:
    def __init__(self) -> None:
        self.boots = 0
        self.stopped = asyncio.Event()


async def identity(binary: str, directory: Path) -> str:
    child = await asyncio.create_subprocess_exec(
        binary, "id", str(directory), stdout=asyncio.subprocess.PIPE
    )
    out, _ = await child.communicate()
    assert child.returncode == 0
    return out.decode().strip()


@asynccontextmanager
async def helper(binary: str, *args: str | Path) -> AsyncGenerator[str]:
    child = await asyncio.create_subprocess_exec(
        binary, *args, stdout=asyncio.subprocess.PIPE
    )
    try:
        assert child.stdout
        line = await asyncio.wait_for(child.stdout.readline(), 10)
        assert line.startswith(b"READY")
        yield line.decode().strip().removeprefix("READY").strip()
    finally:
        if child.returncode is None:
            child.terminate()
        await child.wait()


@asynccontextmanager
async def paired(home: Path, workspace: Path) -> AsyncGenerator[Peer]:
    peer = Peer()
    directory = home / "iroh/peers/box"
    directory.mkdir(mode=0o700, parents=True)
    (directory / "id").write_text("a" * 64 + "\n")
    visit = directory / "visit.sock"
    bridge = os.environ.get("ALBEDO_TEST_KERNEL_LINK")
    host = home / "host.sock" if bridge else visit
    owner = albedo_visits.VisitHost(
        "box", workspace, ["run", "files", "work", "skills"]
    )
    original = albedo_visits._Visit.kernel

    async def counted(
        visit: albedo_visits._Visit, cwd: Path, modules: list[str], name: str
    ) -> None:
        peer.boots += 1
        try:
            await original(visit, cwd, modules, name)
        finally:
            peer.stopped.set()

    with patch.object(albedo_visits._Visit, "kernel", counted):
        async with owner.listen(host):
            if not bridge:
                yield peer
                return
            server, client = home / "host", home / "visitor"
            server_id, client_id = await asyncio.gather(
                identity(bridge, server), identity(bridge, client)
            )
            async with (
                helper(bridge, "host", server, client_id, host) as address,
                helper(bridge, "visit", client, server_id, address, visit),
            ):
                yield peer
