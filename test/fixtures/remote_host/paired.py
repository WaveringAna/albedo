"""Private visit endpoint for the remote harness. The optional Rust example
carries the same exchange between two authenticated loopback endpoints.
"""

import asyncio
import json
import os
import sys
from collections.abc import AsyncGenerator
from contextlib import asynccontextmanager
from pathlib import Path

import albedo_ssh

KERNEL = Path(__file__).resolve().parents[3] / "python/albedo_kernel.py"


async def _copy(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    while data := await reader.read(65536):
        writer.write(data)
        await writer.drain()
    writer.close()


class Peer:
    def __init__(self, workspace: Path) -> None:
        self.workspace = workspace
        self.boots = 0
        self.stopped = asyncio.Event()

    async def visit(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        try:
            request = json.loads(await reader.readline())
            assert request["version"] == 1
            if request["op"] == "kernel":
                assert request["bundle"] == albedo_ssh.staged_name()
                assert request["cwd"] == str(self.workspace)
                await self._kernel(reader, writer, request["modules"])
            elif request["op"] == "write":
                assert request["path"] == str(self.workspace / "blob")
                data = await reader.readexactly(request["size"])
                (self.workspace / "blob").write_bytes(data)
                writer.write(b'{"ok":true}\n')
            else:
                assert request["op"] == "read"
                assert request["path"] == str(self.workspace / "blob")
                data = (self.workspace / "blob").read_bytes()[: request["limit"]]
                writer.write(
                    json.dumps({"ok": True, "size": len(data)}).encode() + b"\n" + data
                )
        finally:
            writer.close()

    async def _kernel(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        modules: list[str],
    ) -> None:
        self.boots += 1
        child = await asyncio.create_subprocess_exec(
            sys.executable,
            "-E",
            "-u",
            str(KERNEL),
            json.dumps(modules),
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            cwd=self.workspace,
            env={**os.environ, "ALBEDO_REMOTE_TARGET": "iroh://box"},
        )
        assert child.stdin and child.stdout
        writer.write(
            json.dumps({"ok": True, "cwd": str(self.workspace)}).encode() + b"\n"
        )
        try:
            await asyncio.gather(
                _copy(reader, child.stdin), _copy(child.stdout, writer)
            )
        finally:
            if child.returncode is None:
                child.terminate()
            await child.wait()
            self.stopped.set()


@asynccontextmanager
async def paired(home: Path, workspace: Path) -> AsyncGenerator[Peer]:
    peer = Peer(workspace)
    directory = home / "iroh/peers/box"
    directory.mkdir(mode=0o700, parents=True)
    visit = directory / "visit.sock"
    bridge = os.environ.get("ALBEDO_TEST_KERNEL_LINK")
    host = home / "host.sock" if bridge else visit
    async with await asyncio.start_unix_server(peer.visit, host):
        if not bridge:
            yield peer
            return
        link = await asyncio.create_subprocess_exec(
            bridge, str(visit), str(host), stdout=asyncio.subprocess.PIPE
        )
        try:
            assert (
                link.stdout
                and await asyncio.wait_for(link.stdout.readline(), 5) == b"READY\n"
            )
            yield peer
        finally:
            if link.returncode is None:
                link.terminate()
            await link.wait()
