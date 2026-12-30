"""Serve kernel visits on a private Unix socket behind an authenticated peer link.

The caller grants the peer execution as this user. A workspace limits file
transfer paths, not what a running kernel can do. No network listener here.
"""

import asyncio
import contextlib
import json
import os
import platform
import re
import secrets
import shutil
import socket
import stat
import sys
import tempfile
from collections.abc import AsyncGenerator, Collection
from pathlib import Path

import albedo_bridge
import albedo_link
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


def _run_dir(value: object) -> Path:
    if not isinstance(value, str) or not value.startswith("/"):
        raise ValueError("expected an absolute kernel run directory")
    directory = Path(value)
    root = Path.home() / albedo_ssh.STAGED_DIR / "run"
    if (
        directory.parent != root
        or not re.fullmatch(r"[a-f0-9]{16}", directory.name)
        or directory.is_symlink()
    ):
        raise ValueError("invalid kernel run directory")
    return directory


def _snapshot(original: str) -> Path:
    path = Path(original)
    _run_dir(str(path.parent.parent))
    if (
        not re.fullmatch(r"[a-f0-9]{64}\.state", path.name)
        or path.parent.name != "namespace.state.originals"
        or path.parent.is_symlink()
        or path.is_symlink()
    ):
        raise ValueError("invalid kernel snapshot")
    return path


class _Offer:
    def __init__(self, cwd: Path, modules: list[str]) -> None:
        self.id = secrets.token_hex(32)
        self.cwd = str(cwd)
        self.modules = modules
        self.control, self.kernel = socket.socketpair()
        self.pending: asyncio.Task[bool] | None = None
        self.closed = False

    def _exchange(self, directory: Path, token: str) -> bool:
        directory.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.control.settimeout(10)
        albedo_link.write_frame(
            self.control.send,
            albedo_link.encode({"run_dir": str(directory), "token": token}),
        )
        match albedo_link.read_frame(self.control.recv):
            case {"accepted": True}:
                return True
            case {"busy": True}:
                return False
            case _:
                raise ValueError("invalid kernel transfer reply")

    async def promote(self, directory: Path, token: str) -> None:
        if self.closed or self.pending is not None:
            raise ValueError("visit already claimed")
        self.pending = asyncio.create_task(
            asyncio.to_thread(self._exchange, directory, token)
        )
        try:
            accepted = await asyncio.shield(self.pending)
        except EOFError as error:
            raise ValueError("visit ended") from error
        if not accepted:
            self.pending = None
            raise ValueError("visiting kernel busy")

    async def accepted(self) -> bool:
        self.closed = True
        # stdout can close before the supervisor gets the reply
        if self.pending is not None:
            with contextlib.suppress(OSError, ValueError, EOFError):
                return await asyncio.shield(self.pending)
        return False


class _Visit:
    def __init__(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter, identity: str
    ) -> None:
        self.identity = identity
        self.offer: _Offer | None = None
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

    async def helper(self, script: str, body: object) -> None:
        child = await asyncio.create_subprocess_exec(
            sys.executable,
            "-E",
            "-u",
            str(ROOT / script),
            "-",
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
        )
        try:
            data, _ = await child.communicate(albedo_link.encode(body) + b"\n")
            if child.returncode:
                raise ValueError("kernel helper failed")
            self.reply(ok=True)
            self.writer.write(data)
            await self.writer.drain()
        finally:
            await _reap(child)

    async def kernel(self, cwd: Path, modules: list[str], name: str) -> None:
        await self.stream(cwd, name, "albedo_kernel.py", json.dumps(modules))

    async def stream(
        self,
        cwd: Path,
        name: str,
        script: str,
        argument: str,
        *,
        bridge: list[object] | None = None,
    ) -> None:
        offer = self.offer
        fd = offer.kernel.fileno() if offer else None
        child = await asyncio.create_subprocess_exec(
            sys.executable,
            "-E",
            "-u",
            str(ROOT / script),
            *(["--visit", str(fd)] if fd is not None else []),
            argument,
            pass_fds=(fd,) if fd is not None else (),
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            cwd=cwd,
            env={**os.environ, "ALBEDO_REMOTE_TARGET": name},
        )
        try:
            if offer:
                offer.kernel.close()
            if child.stdin is None or child.stdout is None:
                raise RuntimeError("kernel pipes missing")
            first = b""
            if bridge is not None:
                for frame in bridge:
                    albedo_link.write_frame(
                        child.stdin.write, albedo_link.encode(frame)
                    )
                # A failed attach must report GONE rather than a dropped connection.
                async with asyncio.timeout(albedo_bridge.START_TIMEOUT + 5):
                    first = await child.stdout.read(CHUNK)
                    if not first:
                        self.reply(
                            ok=False,
                            code=await child.wait(),
                            error="kernel bridge exited",
                        )
                        return
            self.reply(ok=True, cwd=str(cwd), **({"visit": offer.id} if offer else {}))
            self.writer.write(first)
            async with asyncio.TaskGroup() as group:
                outgoing = group.create_task(_copy(self.reader, child.stdin))
                incoming = group.create_task(_copy(child.stdout, self.writer))
                _, pending = await asyncio.wait(
                    (incoming, outgoing), return_when=asyncio.FIRST_COMPLETED
                )
                for task in pending:
                    task.cancel()
        finally:
            if not offer or not await offer.accepted():
                await _reap(child)


class VisitHost:
    """One pre-authorized peer. No request may select an interpreter or bundle."""

    def __init__(self, name: str, workspace: Path, modules: Collection[str]) -> None:
        self.name = name
        self.workspace = workspace.resolve(strict=True)
        self.modules = frozenset(modules)
        self.bundle = albedo_ssh.staged_name()
        self._offers: dict[tuple[str, str, str], _Offer] = {}
        self._visits: set[asyncio.Task[None]] = set()

    def _path(self, value: object) -> Path:
        if not isinstance(value, str) or not value.startswith("/"):
            raise ValueError("expected an absolute path")
        resolved = Path(value).resolve()
        if not resolved.is_relative_to(self.workspace):
            raise ValueError("outside the shared workspace")
        return resolved

    def _modules(
        self, bundle: object, names: object, *, visiting: bool = False
    ) -> list[str]:
        if bundle != self.bundle:
            raise ValueError("incompatible kernel bundle")
        if not isinstance(names, list) or not all(
            isinstance(n, str)
            and n in self.modules
            and not (visiting and n == "remote")
            for n in names
        ):
            raise ValueError("kernel module unavailable")
        return names

    async def _kernel(self, visit: _Visit, request: dict[str, object]) -> None:
        cwd = request.get("cwd")
        directory = (
            self.workspace if cwd is None else await asyncio.to_thread(self._path, cwd)
        )
        modules = self._modules(
            request.get("bundle"), request.get("modules"), visiting=True
        )
        parent = request.get("parent")
        if not isinstance(parent, str) or not parent or "remote" not in self.modules:
            await visit.kernel(directory, modules, self.name)
            return
        offer = visit.offer = _Offer(directory, modules)
        key = visit.identity, parent, offer.id
        with offer.control, offer.kernel:
            self._offers[key] = offer
            try:
                await visit.kernel(directory, modules, self.name)
            finally:
                del self._offers[key]

    async def _promote(self, visit: _Visit, body: object, bundle: object) -> None:
        match body:
            case {
                "parent": str(parent),
                "visit": str(handle),
                "cwd": cwd,
                "modules": names,
                "run_dir": run,
                "token": str(token),
            } if token:
                offer = self._offers.get((visit.identity, parent, handle))
                modules = self._modules(bundle, names)
                if (
                    offer is None
                    or cwd != offer.cwd
                    or modules.count("remote") != 1
                    or [m for m in modules if m != "remote"] != offer.modules
                ):
                    raise ValueError("visit does not match child session")
                await offer.promote(_run_dir(run), token)
                visit.reply(ok=True)
            case _:
                raise ValueError("invalid visit promotion")

    async def _bridge(self, visit: _Visit, body: object, bundle: object) -> None:
        match body:
            case [
                {"bridge": {"argv": ["start", run, str(encoded)], "cwd": cwd}},
                attach,
            ]:
                directory = await asyncio.to_thread(self._path, cwd)
                modules = self._modules(bundle, json.loads(encoded))
                argv = ["start", str(_run_dir(run)), json.dumps(modules)]
            case [{"bridge": {"argv": ["attach", run]}}, attach]:
                directory = self.workspace
                argv = ["attach", str(_run_dir(run))]
            case _:
                raise ValueError("invalid kernel bridge request")
        try:
            await visit.stream(
                directory,
                self.name,
                "albedo_bridge.py",
                "--frame",
                bridge=[{"bridge": {"argv": argv}}, attach],
            )
        except FileNotFoundError, NotADirectoryError:
            visit.reply(
                ok=False, code=albedo_bridge.NO_FOLDER, error="missing workspace"
            )

    async def _session(self, visit: _Visit, action: object, body: object) -> None:
        match action, body:
            case "probe", _:
                visit.reply(
                    ok=True,
                    home=str(Path.home()),
                    os=platform.system(),
                    arch=platform.machine(),
                    cpus=os.cpu_count() or 1,
                )
            case "remove", _:
                await asyncio.to_thread(shutil.rmtree, _run_dir(body))
                visit.reply(ok=True)
            case "snapshot", str(original):
                path = await asyncio.to_thread(_snapshot, original)
                await visit.read(path, None)
            case "gather", {"route": ("exists" | "project") as route, "dir": directory}:
                cwd = await asyncio.to_thread(self._path, directory)
                await visit.helper(
                    "albedo_gather.py",
                    {"route": route, "dir": str(cwd), "workspace": str(self.workspace)},
                )
            case "signal", {"targets": list()} if "discover" not in body:
                await visit.helper("albedo_signal.py", body)
            case _:
                raise ValueError("unknown session request")

    async def _handle(self, visit: _Visit) -> None:
        async with asyncio.timeout(10):
            header = await visit.reader.readuntil(b"\n")
        if len(header) > CHUNK:
            raise ValueError("oversized visit header")
        request = json.loads(header)
        if not isinstance(request, dict) or type(request.get("version")) is not int:
            raise ValueError("invalid visit header")
        if request["version"] != 1:
            raise ValueError("unsupported visit version")
        op = request.get("op")
        if op == "kernel":
            await self._kernel(visit, request)
            return
        if op == "session":
            action, body = request.get("action"), request.get("body")
            if action == "promote":
                await self._promote(visit, body, request.get("bundle"))
            elif action == "bridge":
                await self._bridge(visit, body, request.get("bundle"))
            else:
                async with asyncio.timeout(120):
                    await self._session(visit, action, body)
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
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        identity: str = "",
    ) -> None:
        if len(self._visits) >= 16:
            writer.close()
            return
        task = asyncio.create_task(self._serve(_Visit(reader, writer, identity)))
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
