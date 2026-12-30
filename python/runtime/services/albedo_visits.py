"""Serve kernel visits: one implementation behind a paired peer link or ssh.

A paired companion serves them on a private Unix socket; the staged bridge
serves one on the stdio of an ssh command and publishes a socket of its own
for the promotion. The caller grants the visitor execution as this user. A
workspace limits file transfer paths, not what a running kernel can do. No
network listener here.
"""

import asyncio
import asyncio.streams
import contextlib
import functools
import json
import os
import platform
import re
import secrets
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
from collections.abc import AsyncGenerator, Callable, Collection
from pathlib import Path
from typing import BinaryIO

import albedo_api
import albedo_bridge
import albedo_link
import albedo_ssh
from albedo_layout import ROOT

CHUNK = 64 * 1024
MAX_FILE = 64 * 1024 * 1024
CONTROL = "control.sock"
type Dial = Callable[[socket.socket], None]


def visits_root() -> Path:
    """Where the supervisor of each single visit publishes its socket, beside
    the kernel run directories."""
    return Path.home() / albedo_ssh.STAGED_DIR / "visits"


def control_dial(handle: object) -> Dial:
    """Reach the supervisor of visit `handle` for its promotion: by the
    socket's name from inside its directory, as sun_path is short. The offer
    id names it, so the daemon needs nothing the reply did not carry."""
    if not isinstance(handle, str) or not re.fullmatch(r"[a-f0-9]{64}", handle):
        raise ValueError("invalid visit id")
    directory = visits_root() / handle[:16]

    def dial(stream: socket.socket) -> None:
        previous = Path.cwd()
        try:
            os.chdir(directory)
            stream.connect(CONTROL)
        finally:
            os.chdir(previous)

    return dial


async def _stdio() -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
    """The bridge's stdio as a stream, once its first frame was read raw."""
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=CHUNK)
    await loop.connect_read_pipe(
        lambda: asyncio.streams.StreamReaderProtocol(reader), sys.stdin.buffer
    )
    sink, flow = await loop.connect_write_pipe(
        lambda: asyncio.streams.FlowControlMixin(loop=loop), sys.stdout.buffer
    )
    return reader, asyncio.streams.StreamWriter(sink, flow, None, loop)


async def supervise(name: str) -> None:
    """The supervisor of one visit, as the staged bridge runs it over ssh: the
    visitor's kernel streams through this process's stdio, and the promotion
    reaches the socket the offer publishes."""
    host = VisitHost.account(name, Path.cwd(), visits_root())
    await host.visit(*await _stdio())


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


async def _settle(child: asyncio.subprocess.Process) -> None:
    """Collect a helper its visit stopped waiting for."""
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


def _reap(child: subprocess.Popen[bytes]) -> None:
    """Stop a kernel whose visit ended, and collect it."""
    if child.poll() is not None:
        return
    with contextlib.suppress(ProcessLookupError):
        child.terminate()
    try:
        child.wait(timeout=2)
    except subprocess.TimeoutExpired:
        with contextlib.suppress(ProcessLookupError):
            child.kill()
        child.wait()


def _bound(path: Path) -> socket.socket:
    """Bind by the socket's name from inside its directory: sun_path is short.
    An existing socket is never replaced."""
    listener = socket.socket(socket.AF_UNIX)
    previous = Path.cwd()
    try:
        os.chdir(path.parent)
        listener.bind(path.name)
        Path(path.name).chmod(0o600)
    except BaseException:
        listener.close()
        raise
    finally:
        os.chdir(previous)
    return listener


def request(
    action: str, body: object, out: BinaryIO | None, dial: Dial
) -> dict[str, object]:
    """One session request to a visit host `dial` reaches: over the paired
    link, or a supervisor's own socket. Its reply once the request is read;
    a bridge streams on instead, and the session action copies to `out`."""
    visit = {"version": 1, "op": "session", "action": action, "body": body}
    if action in ("bridge", "promote"):
        visit["bundle"] = albedo_ssh.staged_name()
    header = albedo_link.encode(visit) + b"\n"
    if len(header) > CHUNK:
        raise ValueError("oversized session request")
    with socket.socket(socket.AF_UNIX) as stream:
        stream.settimeout(albedo_ssh.STAGE_TIMEOUT)
        dial(stream)
        stream.sendall(header)
        with stream.makefile("rb") as source:
            line = source.readline(CHUNK)
            if not line.endswith(b"\n"):
                raise OSError("missing visit reply")
            reply = json.loads(line)
            if not isinstance(reply, dict):
                raise OSError("invalid visit reply")
            if reply.get("ok") is not True:
                if reply.get("code") in (albedo_bridge.GONE, albedo_bridge.NO_FOLDER):
                    sys.exit(reply["code"])
                raise OSError(str(reply.get("error", "visit refused")))
            if action == "bridge":
                stream.settimeout(None)
                threading.Thread(
                    target=albedo_bridge.pump,
                    args=(albedo_bridge.stdin, stream.send),
                    daemon=True,
                ).start()
                albedo_bridge.pump(source.read1, albedo_bridge.stdout)
            elif out is not None:
                shutil.copyfileobj(source, out)
            return reply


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
                albedo_bridge.record_launch(directory)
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
            await _settle(child)

    async def kernel(self, cwd: Path, modules: list[str], name: str) -> None:
        await self.stream(cwd, name, "albedo_kernel.py", json.dumps(modules))

    async def _opened(
        self,
        link: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        child: subprocess.Popen[bytes],
        bridge: list[object],
    ) -> bytes | None:
        """Start a bridge for this visit and read its first bytes; None once
        its exit is reported. A failed attach reports GONE, not a lost link."""
        try:
            for frame in bridge:
                albedo_link.write_frame(writer.write, albedo_link.encode(frame))
            await writer.drain()
            async with asyncio.timeout(albedo_bridge.START_TIMEOUT + 5):
                first = await link.read(CHUNK)
        except ConnectionError:
            first = b""  # a bridge that left our frames unread
        if first:
            return first
        self.reply(
            ok=False,
            code=await asyncio.to_thread(child.wait),
            error="kernel bridge exited",
        )
        return None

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
        # Closing an asyncio subprocess transport would kill the child's kernel.
        # Give asyncio just the socket.
        visitor, kernel = socket.socketpair()
        try:
            child = await asyncio.to_thread(
                functools.partial(
                    subprocess.Popen,
                    [
                        sys.executable,
                        "-E",
                        "-u",
                        str(ROOT / script),
                        *(["--visit", str(fd)] if fd is not None else []),
                        argument,
                    ],
                    stdin=kernel,
                    stdout=kernel,
                    pass_fds=(fd,) if fd is not None else (),
                    cwd=cwd,
                    env={**os.environ, "ALBEDO_REMOTE_TARGET": name},
                )
            )
        finally:
            kernel.close()
        if offer:
            offer.kernel.close()
        link, writer = await asyncio.open_unix_connection(sock=visitor, limit=CHUNK)
        try:
            first = b""
            if bridge is not None:
                first = await self._opened(link, writer, child, bridge)
                if first is None:
                    return
            self.reply(ok=True, cwd=str(cwd), **({"visit": offer.id} if offer else {}))
            self.writer.write(first)
            async with asyncio.TaskGroup() as group:
                outgoing = group.create_task(_copy(self.reader, writer))
                incoming = group.create_task(_copy(link, self.writer))
                _, pending = await asyncio.wait(
                    (incoming, outgoing), return_when=asyncio.FIRST_COMPLETED
                )
                for task in pending:
                    task.cancel()
        finally:
            writer.close()
            if offer is not None and await offer.accepted():
                # The kernel is its daemon's now. It outlives this supervisor,
                # which only collects it once it ends.
                threading.Thread(target=child.wait, daemon=True).start()
            else:
                await asyncio.to_thread(_reap, child)


class VisitHost:
    """A paired peer's visits: no request may select an interpreter or bundle,
    a folder outside the shared workspace, or a module the peer's own daemon
    does not run. `control` is where a supervisor of single visits, the staged
    bridge, publishes each offer's promotion socket; a companion is reached on
    its one socket instead."""

    def __init__(
        self,
        name: str,
        workspace: Path,
        modules: Collection[str],
        *,
        control: Path | None = None,
    ) -> None:
        self.name = name
        self.workspace = workspace.resolve(strict=True)
        self.modules = frozenset(modules)
        self.peer = True
        self.control = control
        self.bundle = albedo_ssh.staged_name()
        self._offers: dict[tuple[str, str, str], _Offer] = {}
        self._visits: set[asyncio.Task[None]] = set()

    @classmethod
    def account(cls, name: str, directory: Path, control: Path) -> VisitHost:
        """The visits of an ssh account, as the staged bridge serves them: any
        folder in it may be visited and any plugin its kernel could import
        loaded, as before a bridge supervised the visit."""
        host = cls(name, directory, (), control=control)
        host.peer = False
        return host

    @property
    def offers(self) -> bool:
        """Whether a visit may be promoted to a child of its visitor's daemon:
        an account's always, a peer's when its own daemon runs the remote
        plugin."""
        return not self.peer or "remote" in self.modules

    def _path(self, value: object) -> Path:
        if not isinstance(value, str) or not value.startswith("/"):
            raise ValueError("expected an absolute path")
        path = Path(value)
        if not self.peer:
            return path
        resolved = path.resolve()
        if not resolved.is_relative_to(self.workspace):
            raise ValueError("outside the shared workspace")
        return resolved

    @staticmethod
    def _private(path: Path) -> None:
        info = path.parent.lstat()
        if (
            not stat.S_ISDIR(info.st_mode)
            or info.st_uid != os.getuid()
            or info.st_mode & 0o077
        ):
            raise ValueError("expected a private visit directory")

    @contextlib.asynccontextmanager
    async def _published(self, offer: _Offer) -> AsyncGenerator[None]:
        """A supervisor of single visits serves the offer's promotion socket
        under the run directories, bound by its short name from inside its own
        directory: sun_path is short, and this process serves nothing else."""
        if self.control is None:
            yield
            return
        directory = self.control / offer.id[:16]
        path = directory / CONTROL
        await asyncio.to_thread(directory.mkdir, mode=0o700, parents=True)
        try:
            await asyncio.to_thread(self._private, path)
            listener = await asyncio.to_thread(_bound, path)
            async with await asyncio.start_unix_server(
                self.accept, sock=listener, limit=CHUNK
            ):
                yield
        finally:
            await asyncio.to_thread(shutil.rmtree, directory, ignore_errors=True)

    def _modules(
        self, bundle: object, names: object, *, visiting: bool = False
    ) -> list[str]:
        if bundle != self.bundle:
            raise ValueError("incompatible kernel bundle")
        if not isinstance(names, list) or not all(isinstance(n, str) for n in names):
            raise ValueError("kernel module unavailable")
        for name in names:
            try:
                albedo_api.plugin_module(name)
            except ValueError:
                raise ValueError("kernel module unavailable") from None
            # No visit nests a remote plugin: the child's daemon supplies it.
            if (self.peer and name not in self.modules) or (
                visiting and name == "remote"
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
        if not isinstance(parent, str) or not parent or not self.offers:
            await visit.kernel(directory, modules, self.name)
            return
        offer = visit.offer = _Offer(directory, modules)
        key = visit.identity, parent, offer.id
        with offer.control, offer.kernel:
            async with self._published(offer):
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
        """Serve visits on the companion's `socket` until stopped."""
        await asyncio.to_thread(self._private, socket)
        try:
            async with await asyncio.start_unix_server(
                self.accept, socket, limit=CHUNK
            ):
                yield
        finally:
            await self.stop()

    async def visit(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        """Serve the one visit a supervisor of single visits was started for."""
        await self._serve(_Visit(reader, writer, ""))

    async def stop(self) -> None:
        pending = list(self._visits)
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)
