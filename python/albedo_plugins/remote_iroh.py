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
lazy from mesh.membership import key

SCHEME = "iroh://"
_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,62}")


def parse_target(arg: str) -> dict[str, str | None]:
    """Keep the scheme and authority for SSH and iroh, without the path.
    In the scp form a colon not followed by a path stays in the host."""
    if arg.startswith(("ssh://", SCHEME)):
        scheme, rest = arg.split("://", 1)
        authority, slash, path = rest.partition("/")
        return {
            "host": f"{scheme}://{authority}",
            "remote_cwd": f"/{path}" if slash else None,
        }
    head, separator, tail = arg.partition(":/")
    remote_cwd = "/" + tail if separator and "/" not in head else None
    return {"host": arg if remote_cwd is None else head, "remote_cwd": remote_cwd}


def workspace(value: str) -> str | None:
    """Resolve a machine name once. Persist the identity, not its current alias."""
    target = parse_target(value)
    host = str(target["host"])
    path = target["remote_cwd"]
    if not path:
        if host.startswith((SCHEME, "ssh://")):
            raise RemoteError("a remote workspace needs an absolute path")
        return None
    if host.startswith(SCHEME) and re.fullmatch(r"[0-9a-f]{64}", host[len(SCHEME) :]):
        return value
    if peer := route(host):
        return f"{SCHEME}{endpoint(peer)}{path}"
    host = host.removeprefix("ssh://")
    if ":" in host and not host.endswith("]"):
        raise RemoteError("use an SSH config alias for a custom port")
    return f"{host}:{path}"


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


def endpoint(route: str) -> str:
    try:
        return key(Path(route).with_name("id").read_text().strip())
    except (OSError, ValueError) as error:
        raise RemoteError(f"cannot identify paired machine: {error}") from error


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


async def open_visit(
    path: str, request: dict[str, object], body: bytes = b""
) -> tuple[asyncio.StreamReader, asyncio.StreamWriter, dict[str, object]]:
    """Open one visit on the companion's socket and read its reply."""
    reader, writer = await asyncio.open_unix_connection(path)
    try:
        return reader, writer, await ask(writer, reader, request, body)
    except BaseException:
        writer.close()
        raise


def kernel_request(
    host: str, cwd: str | None, modules: list[str], parent: str | None
) -> dict[str, object]:
    """What a visitor asks of the host for a new kernel. `parent` lets the
    daemon later promote that kernel to a child of the same parent."""
    return {
        "op": "kernel",
        "host": host,
        "parent": parent,
        "cwd": cwd,
        "modules": modules,
        "bundle": albedo_ssh.staged_name(),
    }


async def ask(
    writer: asyncio.StreamWriter,
    reader: asyncio.StreamReader,
    request: dict[str, object],
    body: bytes = b"",
) -> dict[str, object]:
    """Send a visit header and read the reply: the stream is a paired socket
    or the stdio of the bridge an ssh command runs."""
    header = json.dumps({"version": 1, **request}).encode() + b"\n"
    if len(header) > 65536:
        raise RemoteError("the visit header exceeds 64 KiB")
    writer.write(header + body)
    await writer.drain()
    return await _reply(reader)


def kernel_answer(reply: dict[str, object]) -> tuple[str, str | None]:
    """The folder the kernel runs in, and the visit a promotion names when
    the host offers one."""
    resolved = reply.get("cwd")
    if not isinstance(resolved, str) or not resolved.startswith("/"):
        raise RemoteError("peer did not report its working directory")
    handle = reply.get("visit")
    if handle is not None and (
        not isinstance(handle, str) or not re.fullmatch(r"[a-f0-9]{64}", handle)
    ):
        raise RemoteError("peer reported an invalid visit id")
    return resolved, handle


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
        reader, writer, reply = await open_visit(path, request, data or b"")
        try:
            if data is not None:
                return b""
            return await _contents(reader, reply.get("size"), limit)
        finally:
            writer.close()
