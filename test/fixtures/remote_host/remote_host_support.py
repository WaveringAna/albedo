"""A loopback host for remote plugin tests: a fake ssh, the daemon's answers,
and a child that blocks until the test lets it go."""

import asyncio
import contextlib
import tempfile
from collections.abc import AsyncGenerator
from pathlib import Path
from typing import Any

import scratch
from albedo_api import HostError as FakeHostError

# The fake ssh lives under this run's scratch directory, removed at exit.
scratch.claim("harness")


def fake_ssh_path() -> str:
    """A loopback ssh: option pairs, target, then run the command locally."""
    script = Path(tempfile.mkdtemp(prefix="albedo-fake-ssh-")) / "ssh"
    script.write_text(
        "#!/bin/sh\n"
        "while [ $# -gt 0 ]; do\n"
        '  case "$1" in\n'
        "    -*) shift 2 ;;\n"
        "    *) break ;;\n"
        "  esac\n"
        "done\n"
        "shift\n"
        'exec sh -c "$*"\n'
    )
    script.chmod(0o755)
    return str(script)


FAKE_SSH = fake_ssh_path()


async def daemon_host(method: str, args: dict[str, Any]) -> Any:
    if method == "jobs.completed":
        return None
    if method == "work.list":
        return [
            {
                "id": 1,
                "title": "from-the-daemon",
                "notes": "",
                "status": "open",
                "parent": None,
                "session": None,
                "run": None,
                "revision": 1,
            }
        ]
    if method == "work.get":
        raise FakeHostError("missing", f"no work item {args['id']}")
    return {}


type GateConnection = asyncio.Future[asyncio.StreamWriter]


@contextlib.asynccontextmanager
async def command_gate() -> AsyncGenerator[tuple[str, GateConnection]]:
    """Python code that blocks the child until the test closes its socket."""
    loop = asyncio.get_running_loop()
    connected: asyncio.Future[asyncio.StreamWriter] = loop.create_future()

    def accept(_reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        if connected.done():
            writer.close()
        else:
            connected.set_result(writer)

    server = await asyncio.start_server(accept, "127.0.0.1", 0)
    async with server:
        port = server.sockets[0].getsockname()[1]
        program = (
            f"import socket; socket.create_connection(('127.0.0.1', {port})).recv(1); "
        )
        try:
            yield program, connected
        finally:
            if connected.done() and not connected.cancelled():
                writer = connected.result()
                writer.close()
                await writer.wait_closed()


class SilentPipe:
    """A link that takes every frame and never delivers one."""

    def write(self, data: bytes) -> None:
        pass

    async def drain(self) -> None:
        pass
