"""Serve kernel visits on a private Unix socket behind an authenticated peer link.

The caller grants the peer execution as this user. A workspace limits file
transfer paths, not what a running kernel can do. No network listener here.
"""

import asyncio
import contextlib
import json
import os
import stat
import sys
import tempfile
from collections.abc import AsyncGenerator, Collection
from pathlib import Path

import albedo_ssh
from albedo_layout import ROOT

CHUNK = 64 * 1024
MAX_FILE = 64 * 1024 * 1024


def _size(value: object) -> int:
    if type(value) is not int or not 0 <= value <= MAX_FILE:
        raise ValueError("invalid or oversized file transfer")
    return value


def _replace(staging: Path, path: Path) -> None:
    try:
        mode = path.stat().st_mode
    except FileNotFoundError:
        pass
    else:
        if not stat.S_ISREG(mode):
            raise ValueError("expected a regular file")
        staging.chmod(mode & 0o777)
    staging.replace(path)


async def _copy(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    try:
        while data := await reader.read(CHUNK):
            writer.write(data)
            await writer.drain()
    except ConnectionError:
        return
    finally:
        writer.close()


async def _reap(child: asyncio.subprocess.Process) -> None:
    if child.returncode is not None:
        return
    with contextlib.suppress(ProcessLookupError):
        child.terminate()
    try:
        await asyncio.wait_for(child.wait(), 2)
    except TimeoutError:
        with contextlib.suppress(ProcessLookupError):
            child.kill()
        await child.wait()


class _Visit:
    def __init__(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        self.reader = reader
        self.writer = writer
        self.answered = False

    def reply(self, **fields: object) -> None:
        self.answered = True
        self.writer.write(json.dumps(fields).encode() + b"\n")

    async def read(self, path: Path, limit: object) -> None:
        if not stat.S_ISREG((await asyncio.to_thread(path.stat)).st_mode):
            raise ValueError("expected a regular file")
        with path.open("rb") as source:
            size = os.fstat(source.fileno()).st_size
            count = _size(size) if limit is None else min(size, _size(limit))
            self.reply(ok=True, size=count)
            while count:
                chunk = await asyncio.to_thread(source.read, min(count, CHUNK))
                if not chunk:
                    return
                self.writer.write(chunk)
                await self.writer.drain()
                count -= len(chunk)

    async def write(self, path: Path, count: int) -> None:
        # A cancelled upload must leave the previous contents intact.
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
            staging = Path(tmp.name)
            try:
                while count:
                    chunk = await self.reader.readexactly(min(count, CHUNK))
                    await asyncio.to_thread(tmp.write, chunk)
                    count -= len(chunk)
                tmp.close()
                await asyncio.to_thread(_replace, staging, path)
            finally:
                await asyncio.to_thread(staging.unlink, missing_ok=True)
        self.reply(ok=True)

    async def kernel(self, cwd: Path, modules: list[str], name: str) -> None:
        child = await asyncio.create_subprocess_exec(
            sys.executable,
            "-E",
            "-u",
            str(ROOT / "albedo_kernel.py"),
            json.dumps(modules),
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            cwd=cwd,
            env={**os.environ, "ALBEDO_REMOTE_TARGET": name},
        )
        try:
            if child.stdin is None or child.stdout is None:
                raise RuntimeError("kernel pipes missing")
            self.reply(ok=True, cwd=str(cwd))
            async with asyncio.TaskGroup() as group:
                outgoing = group.create_task(_copy(self.reader, child.stdin))
                incoming = group.create_task(_copy(child.stdout, self.writer))
                _, pending = await asyncio.wait(
                    (incoming, outgoing), return_when=asyncio.FIRST_COMPLETED
                )
                for task in pending:
                    task.cancel()
        finally:
            await _reap(child)


class VisitHost:
    """One pre-authorized peer. No request may select an interpreter or bundle."""

    def __init__(self, name: str, workspace: Path, modules: Collection[str]) -> None:
        self.name = name
        self.workspace = workspace.resolve(strict=True)
        self.modules = frozenset(modules)
        self.bundle = albedo_ssh.staged_name()
        self._visits: set[asyncio.Task[None]] = set()

    def _path(self, value: object) -> Path:
        if not isinstance(value, str) or not value.startswith("/"):
            raise ValueError("expected an absolute path")
        resolved = Path(value).resolve()
        if not resolved.is_relative_to(self.workspace):
            raise ValueError("outside the shared workspace")
        return resolved

    def _modules(self, request: dict[str, object]) -> list[str]:
        if request.get("bundle") != self.bundle:
            raise ValueError("incompatible kernel bundle")
        names = request.get("modules")
        if not isinstance(names, list) or not all(
            isinstance(n, str) and n in self.modules for n in names
        ):
            raise ValueError("kernel module unavailable")
        return names

    async def _handle(self, visit: _Visit) -> None:
        async with asyncio.timeout(10):
            request = json.loads(await visit.reader.readuntil(b"\n"))
        if not isinstance(request, dict) or type(request.get("version")) is not int:
            raise ValueError("invalid visit header")
        if request["version"] != 1:
            raise ValueError("unsupported visit version")
        op = request.get("op")
        if op == "kernel":
            cwd = request.get("cwd")
            directory = (
                self.workspace
                if cwd is None
                else await asyncio.to_thread(self._path, cwd)
            )
            await visit.kernel(directory, self._modules(request), self.name)
            return
        path = await asyncio.to_thread(self._path, request.get("path"))
        async with asyncio.timeout(120):
            if op == "read":
                await visit.read(path, request.get("limit"))
            elif op == "write":
                await visit.write(path, _size(request.get("size")))
            else:
                raise ValueError("unknown visit operation")

    async def _serve(self, visit: _Visit) -> None:
        try:
            await self._handle(visit)
        except (
            ValueError,
            OSError,
            asyncio.IncompleteReadError,
            asyncio.LimitOverrunError,
        ) as error:
            if not visit.answered:
                visit.reply(ok=False, error=str(error) or "visit refused")
        finally:
            visit.writer.close()

    def accept(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        if len(self._visits) >= 16:
            writer.close()
            return
        task = asyncio.create_task(self._serve(_Visit(reader, writer)))
        self._visits.add(task)
        task.add_done_callback(self._visits.discard)

    @contextlib.asynccontextmanager
    async def listen(self, socket: Path) -> AsyncGenerator[None]:
        info = await asyncio.to_thread(socket.parent.lstat)
        if (
            not stat.S_ISDIR(info.st_mode)
            or info.st_uid != os.getuid()
            or info.st_mode & 0o077
        ):
            raise ValueError("expected a private visit directory")
        try:
            async with await asyncio.start_unix_server(
                self.accept, socket, limit=CHUNK
            ):
                yield
        finally:
            await self.stop()

    async def stop(self) -> None:
        pending = list(self._visits)
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)
