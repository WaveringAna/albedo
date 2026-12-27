"""Visiting a paired home through its local iroh companion.

The companion owns peer authentication and the connection. Each Unix stream
opens one bidirectional stream on that connection. A kernel stream switches to
the existing kernel protocol after the opening reply.
"""

import asyncio
import json
import os
import re
import stat
from collections.abc import AsyncGenerator
from contextlib import asynccontextmanager
from pathlib import Path

import albedo_ssh
from albedo_plugins.remote_errors import RemoteError, RemoteTimeout

SCHEME = "iroh://"
_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,62}")


def route(host: str) -> str | None:
    """A known name stays paired even while the companion is offline."""
    name = host.removeprefix(SCHEME)
    explicit = name != host
    if not _NAME.fullmatch(name):
        if explicit:
            raise RemoteError("expected iroh://machine[/absolute/path]")
        return None
    home = Path(os.environ.get("ALBEDO_HOME") or "~/.albedo").expanduser()
    peer = home / "iroh" / "peers" / name
    try:
        info = peer.lstat()
    except FileNotFoundError:
        if explicit:
            raise RemoteError(f"no paired machine named {name!r}") from None
        return None
    except OSError as error:
        raise RemoteError(f"cannot resolve {name!r}: {error}") from error
    if (
        not stat.S_ISDIR(info.st_mode)
        or info.st_uid != os.getuid()
        or info.st_mode & 0o077
    ):
        raise RemoteError(f"expected a private peer directory for {name!r}")
    return str(peer / "visit.sock")


@asynccontextmanager
async def visit(timeout: float) -> AsyncGenerator[None]:
    try:
        async with asyncio.timeout(timeout):
            yield
    except TimeoutError as error:
        raise RemoteTimeout(f"iroh visit exceeded {timeout:g}s") from error
    except (
        OSError,
        ValueError,
        asyncio.IncompleteReadError,
        asyncio.LimitOverrunError,
    ) as error:
        raise RemoteError(f"iroh visit failed: {error}") from error


async def _reply(reader: asyncio.StreamReader) -> dict[str, object]:
    reply = json.loads(await reader.readuntil(b"\n"))
    if not isinstance(reply, dict) or reply.get("ok") is not True:
        reason = reply.get("error") if isinstance(reply, dict) else None
        raise RemoteError(str(reason or "peer refused the visit"))
    return reply


async def _request(
    path: str, request: dict[str, object], body: bytes = b""
) -> tuple[asyncio.StreamReader, asyncio.StreamWriter, dict[str, object]]:
    header = json.dumps({"version": 1, **request}).encode() + b"\n"
    if len(header) > 65536:
        raise RemoteError("the iroh visit header exceeds 64 KiB")
    reader, writer = await asyncio.open_unix_connection(path)
    try:
        writer.write(header)
        writer.write(body)
        await writer.drain()
        reply = await _reply(reader)
    except BaseException:
        writer.close()
        raise
    return reader, writer, reply


async def kernel(
    path: str, host: str, cwd: str | None, modules: list[str]
) -> tuple[asyncio.StreamReader, asyncio.StreamWriter, str]:
    reader, writer, reply = await _request(
        path,
        {
            "op": "kernel",
            "host": host,
            "cwd": cwd,
            "modules": modules,
            "bundle": albedo_ssh.staged_name(),
        },
    )
    resolved = reply.get("cwd")
    if not isinstance(resolved, str) or not resolved.startswith("/"):
        writer.close()
        raise RemoteError("peer did not report its working directory")
    return reader, writer, resolved


async def _contents(
    reader: asyncio.StreamReader, size: object, limit: int | None
) -> bytes:
    if type(size) is not int or size < 0:
        raise RemoteError("invalid file size from peer")
    if limit is not None and size > limit:
        raise RemoteError("peer exceeded the requested file size")
    return await reader.readexactly(size)


async def transfer(
    path: str,
    remote: str,
    timeout: float,
    *,
    data: bytes | None = None,
    limit: int | None = None,
) -> bytes:
    request: dict[str, object] = {"op": "read", "path": remote, "limit": limit}
    if data is not None:
        request = {"op": "write", "path": remote, "size": len(data)}
    async with visit(timeout):
        reader, writer, reply = await _request(path, request, data or b"")
        try:
            if data is not None:
                return b""
            return await _contents(reader, reply.get("size"), limit)
        finally:
            writer.close()
