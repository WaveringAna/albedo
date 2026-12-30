"""The kernel's half of the durable session layer.

A detached kernel listens on a unix socket in its run directory. Whoever
attaches (a bridge the daemon runs, locally today and over ssh later) presents
the kernel's secret token; the newest attach wins and cuts the previous
connection off. Every frame after the handshake travels as
``{"seq": n, "ack": m, "frame": {...}}``: the kernel keeps what it sent until
the daemon acknowledges it and resends the rest on the next attach, and it
drops any daemon frame it has already seen, so a reconnect neither loses nor
repeats a message. A kernel run over plain stdio (the remote plugin's targets)
keeps the raw frames and ends with its pipe.

A `blob` frame carries raw bytes, a part of a clip at most MAX_PART long, in a
binary packet: a zero byte, the envelope's length as 4 bytes, the envelope,
then the bytes. A clip the cell result names goes in parts before it, so no
packet nears MAX_FRAME and the bytes cross without base64.

Beside the sequenced frames the owner may write ``{"ping": n}``, which the
reader thread answers with ``{"pong": n}`` without touching the loop. The
answer proves the interpreter can still run Python; its absence is how the
owner tells a kernel that native code is holding, or a stopped process, from
one that is merely busy (robot-docs/kernel.md, "wedges").
"""

import asyncio
import collections
import contextlib
import hashlib
import hmac
import json
import os
import select
import socket
import struct
import sys
import threading
import time
from collections.abc import Callable, Mapping
from pathlib import Path
from typing import BinaryIO
lazy import concurrent.futures
lazy import shutil

import albedo_identity
from albedo_protocol import Blob

PROTOCOL = 1  # framing version; hello fields describe the current bundle
MAX_FRAME = 8 * 1024 * 1024
MAX_PART = 4 * 1024 * 1024
SOCKET = albedo_identity.SOCKET
WATCH_INTERVAL = 1.0
ATTACH_TIMEOUT = 10.0  # seconds a fresh connection has to present its token
OUTBOX_FRAMES = 4096
OUTBOX_BYTES = 64 * 1024 * 1024
# the owner can lose acked parts. sent clips stay on disk for resend_blob
KEPT_CLIP_BYTES = 64 * 1024 * 1024
# Frames whose newest copy supersedes every older unacknowledged one, by the
# field naming what they describe. Everything else must be delivered.
COALESCE = frozendict({"mirror": "handle", "trace": "id", "jobs": None, "cells": None})


def encode(value: object) -> bytes:
    """`value` as JSON the daemon can read.

    The daemon reads frames with OTP's `json`, which refuses NaN, Infinity and
    the escape of a lone surrogate, and it abandons a kernel whose frame it
    cannot read. Those raise ValueError here instead, before the frame is
    sequenced: a NaN through `allow_nan`, a lone surrogate when the text is
    encoded as UTF-8.
    """
    text = json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
    return text.encode()


def encode_frame(frame: Mapping[str, object]) -> bytes:
    """A frame the kernel sends, as `encode` writes it.

    Text a frame only shows, such as a file-change trace naming a path
    decoded with surrogateescape or an error that quotes one, crosses with
    each lone surrogate as U+FFFD. A host call's arguments name what the
    call acts on, so a `call` frame is refused instead, as `encode` refuses
    NaN in any frame.
    """
    data = _frame_bytes(frame)
    # Keep room for the sequence envelope and subsequent trace readback,
    # including up to 16 late timings. Count actual bytes after escaping.
    if (
        len(data) > MAX_FRAME - 16_384
        and frame.get("type") == "trace"
        and "delivery_json_v1" in frame
    ):
        return _frame_bytes({k: v for k, v in frame.items() if k != "delivery_json_v1"})
    return data


def _frame_bytes(frame: Mapping[str, object]) -> bytes:
    try:
        return encode(frame)
    except UnicodeEncodeError:
        if frame.get("type") == "call":
            raise
        return encode(_displayable(frame))


def _displayable(value: object) -> object:
    if isinstance(value, str):
        return "".join("\ufffd" if "\ud800" <= c <= "\udfff" else c for c in value)
    if isinstance(value, dict):
        return {_displayable(k): _displayable(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_displayable(item) for item in value]
    return value


def envelope(seq: int, ack: int, frame: bytes) -> bytes:
    return b'{"seq":%d,"ack":%d,"frame":%s}' % (seq, ack, frame)


def packet(seq: int, ack: int, frame: bytes, payload: bytes | None) -> bytes:
    """A sequenced frame as written to the owner, binary when it carries bytes."""
    wrapped = envelope(seq, ack, frame)
    if payload is None:
        return wrapped
    return b"\x00" + struct.pack(">I", len(wrapped)) + wrapped + payload


def count_of(value: object) -> int | None:
    """A frame's count: a non-negative integer, else None."""
    if isinstance(value, int) and not isinstance(value, bool) and value >= 0:
        return value
    return None


type FrameWriter = Callable[[memoryview], int | None]


def write_all(write: FrameWriter, data: bytes) -> None:
    remaining = memoryview(data)
    while remaining:
        written = write(remaining)
        remaining = remaining[len(remaining) if written is None else written :]


def write_frame(write: FrameWriter, data: bytes) -> None:
    write_all(write, struct.pack(">I", len(data)) + data)


def read_exact(read: Callable[[int], bytes], size: int) -> bytes:
    data = bytearray()
    while len(data) < size:
        chunk = read(size - len(data))
        if not chunk:
            raise EOFError
        data.extend(chunk)
    return data.take_bytes()


def read_frame(read: Callable[[int], bytes]) -> object:
    size = struct.unpack(">I", read_exact(read, 4))[0]
    if size > MAX_FRAME:
        raise ValueError("control frame too large")
    data = read_exact(read, size)
    try:
        return json.loads(data)
    except RecursionError:
        # Valid JSON nested deeper than Python's reader recurses. Refuse it
        # like any other frame this reader cannot take.
        raise ValueError("control frame nests too deeply") from None


def attach_fields(message: object) -> tuple[dict[str, object], str] | None:
    """Extract attach metadata and its token, leaving handshake policy to the caller."""
    attach = message.get("attach") if isinstance(message, dict) else None
    if not isinstance(attach, dict):
        return None
    token = attach.get("token")
    if not isinstance(token, str):
        return None
    return attach, token


class Outbox:
    """Frames sent and not yet acknowledged, oldest first.

    Coalescing frames replace their older unacknowledged copy, so a flood of
    output mirrors costs one entry. Past the bound, the oldest coalescing
    frames go first; a must-deliver frame is dropped only when nothing else is
    left, and `dropped` counts every such loss for the next hello.
    """

    def __init__(self, frames: int = OUTBOX_FRAMES, size: int = OUTBOX_BYTES) -> None:
        self.limit_frames = frames
        self.limit_bytes = size
        self.seq = 0
        self.size = 0
        self.dropped = 0
        self.entries: collections.OrderedDict[
            int, tuple[bytes, bytes | None, object]
        ] = collections.OrderedDict()
        self.keys: dict[object, int] = {}

    def add(
        self, frame: Mapping[str, object], payload: bytes | None = None
    ) -> tuple[int, bytes]:
        data = encode_frame(frame)
        self.seq += 1
        kind = frame.get("type")
        key: object = None
        if isinstance(kind, str) and kind in COALESCE:
            field = COALESCE[kind]
            key = (kind, frame.get(field) if field else None)
            older = self.keys.pop(key, None)
            if older is not None:
                self._remove(older)
        self.entries[self.seq] = (data, payload, key)
        self.size += len(data) + len(payload or b"")
        if key is not None:
            self.keys[key] = self.seq
        self._bound()
        return self.seq, data

    def ack(self, upto: int) -> None:
        while self.entries:
            seq = next(iter(self.entries))
            if seq > upto:
                return
            self._remove(seq)

    def pending(self) -> list[tuple[int, bytes, bytes | None]]:
        return [
            (seq, data, payload) for seq, (data, payload, _) in self.entries.items()
        ]

    def _remove(self, seq: int) -> None:
        entry = self.entries.pop(seq, None)
        if entry is None:
            return
        data, payload, key = entry
        self.size -= len(data) + len(payload or b"")
        if key is not None and self.keys.get(key) == seq:
            del self.keys[key]

    def _bound(self) -> None:
        def over() -> bool:
            return len(self.entries) > self.limit_frames or self.size > self.limit_bytes

        if not over():
            return
        # `keys` indexes every coalescing entry (one per live handle or cell),
        # so shedding them oldest first never walks the whole outbox.
        while over() and self.keys:
            self._remove(min(self.keys.values()))
        while over() and len(self.entries) > 1:
            self._remove(next(iter(self.entries)))
            self.dropped += 1


class Inbound:
    """The newest daemon frame applied; anything at or below it is a replay."""

    def __init__(self) -> None:
        self.last = 0

    def accept(self, seq: int) -> bool:
        if seq <= self.last:
            return False
        self.last = seq
        return True


class JobBook:
    """Job groups this kernel still owns, read from the frames it sends.

    The same bookkeeping the daemon keeps: a started job's group is owned
    until a job frame proves it gone. A reattaching daemon learns the groups
    from the hello. The kernel stays alive past its grace while a job is live.
    """

    def __init__(self) -> None:
        self.started: dict[str, dict[str, object]] = {}
        self.external = 0
        self.awaited_external = 0
        self.external_jobs: list[object] = []

    def _observe_job_start(self, job_id: str, frame: Mapping[str, object]) -> None:
        pgid = frame.get("pgid")
        if isinstance(pgid, int) and not isinstance(pgid, bool) and pgid > 1:
            self.started[job_id] = dict(frame)

    def _observe_job_done(self, job_id: str, frame: Mapping[str, object]) -> None:
        cleanup = frame.get("cleanup")
        if isinstance(cleanup, dict) and cleanup.get("gone") is True:
            self.started.pop(job_id, None)

    def _observe_external_jobs(self, frame: Mapping[str, object]) -> None:
        live = count_of(frame.get("live"))
        awaited = count_of(frame.get("awaited", 0))
        items = frame.get("items")
        if live is not None and awaited is not None:
            self.external, self.awaited_external = live, awaited
            self.external_jobs = items if isinstance(items, list) else []

    def observe(self, frame: Mapping[str, object]) -> None:
        kind, id = frame.get("type"), frame.get("id")
        if kind == "job_start" and isinstance(id, str):
            self._observe_job_start(id, frame)
        elif kind == "job" and isinstance(id, str):
            self._observe_job_done(id, frame)
        elif kind == "jobs":
            self._observe_external_jobs(frame)

    def live(self) -> int:
        return len(self.started) + self.external


def _parse_modules(raw: str) -> list[str]:
    parsed = json.loads(raw)
    if not isinstance(parsed, list):
        raise TypeError("kernel module list must be a JSON list of strings")
    modules: list[str] = []
    for item in parsed:
        if not isinstance(item, str):
            raise TypeError("kernel module list must be a JSON list of strings")
        modules.append(item)
    return modules


def open_link(
    argv: list[str], detached: Callable[[str, str], SocketLink]
) -> tuple[StdioLink | SocketLink, list[str]]:
    if argv[1:2] == ["--visit"]:
        return StdioLink(socket.socket(fileno=int(argv[2]))), _parse_modules(argv[3])
    if argv[1:2] == ["--run"]:
        token = sys.stdin.buffer.readline().decode().strip()
        return detached(argv[2], token), _parse_modules(argv[3])
    return StdioLink(), _parse_modules(argv[1])


class StdioLink:
    """Raw frames over the inherited stdin/stdout; the pipe closing ends us."""

    run_dir = None

    def __init__(self, supervisor: socket.socket | None = None) -> None:
        self.supervisor = supervisor
        self.control_in: BinaryIO = os.fdopen(os.dup(0), "rb", buffering=0)
        self.control_out: BinaryIO = os.fdopen(os.dup(1), "wb", buffering=0)
        self.lock = threading.Lock()
        self.jobs = JobBook()

    def send(self, frame: Mapping[str, object]) -> None:
        data = encode_frame(frame)
        with self.lock:
            self.jobs.observe(frame)
            write_frame(self.control_out.write, data)

    def serve(
        self,
        dispatch: Callable[[object], None],
        loop: asyncio.AbstractEventLoop,
        promote: Callable[[str, str], bool],
    ) -> None:
        """Only the inherited supervisor socket can end a visit in a transfer."""
        while True:
            if self.supervisor is not None:
                ready, _, _ = select.select([self.control_in, self.supervisor], [], [])
                if self.supervisor in ready and self._offer(loop, promote):
                    return
                if self.control_in not in ready:
                    continue
            frame = read_frame(self.control_in.read)
            if isinstance(frame, dict) and "ping" in frame:
                with self.lock:
                    write_frame(self.control_out.write, encode({"pong": frame["ping"]}))
                continue
            dispatch(frame)

    def _offer(
        self, loop: asyncio.AbstractEventLoop, promote: Callable[[str, str], bool]
    ) -> bool:
        supervisor = self.supervisor
        assert supervisor is not None
        offer = read_frame(supervisor.recv)
        if not isinstance(offer, dict):
            raise TypeError("expected a transfer offer")
        directory, token = offer.get("run_dir"), offer.get("token")
        if not isinstance(directory, str) or not isinstance(token, str) or not token:
            raise ValueError("missing kernel address")
        result: concurrent.futures.Future[bool] = concurrent.futures.Future()

        def attempt() -> None:
            try:
                result.set_result(promote(directory, token))
            except BaseException as error:  # noqa: BLE001 -- deliver the failure to the reader
                result.set_exception(error)

        loop.call_soon_threadsafe(attempt)
        if not result.result():
            write_frame(supervisor.send, encode({"busy": True}))
            return False
        with supervisor, contextlib.suppress(OSError):
            write_frame(supervisor.send, encode({"accepted": True}))
        return True

    def detach(
        self, directory: str, token: str, create: Callable[[str, str], SocketLink]
    ) -> SocketLink | None:
        try:
            Path(directory).mkdir(mode=0o700)
        except OSError:
            return None
        try:
            detached = create(directory, token)
        except OSError:
            shutil.rmtree(directory, ignore_errors=True)
            return None
        self.control_in.close()
        self.control_out.close()
        return detached

    def attached(self) -> bool:
        return True


def bind_short(
    directory: Path | str, name: str, *, replace: bool = False
) -> socket.socket:
    """Long run directories can exceed the Unix socket path limit."""
    listener = socket.socket(socket.AF_UNIX)
    try:
        with contextlib.chdir(directory):
            if replace and Path(name).exists():
                Path(name).unlink()
            listener.bind(name)
            Path(name).chmod(0o600)
    except BaseException:
        listener.close()
        raise
    return listener


def connect_short(
    directory: Path | str, name: str, connection: socket.socket
) -> socket.socket:
    try:
        with contextlib.chdir(directory):
            connection.connect(name)
    except BaseException:
        connection.close()
        raise
    return connection


class SocketLink:
    """The session layer over a unix socket in the kernel's run directory."""

    def __init__(
        self,
        run_dir: str,
        token: str,
        hello: Callable[[], dict[str, object]],
        *,
        bundle: str,
        grace: float,
        attached: Callable[[], None] | None = None,
    ) -> None:
        self.run_dir = run_dir
        self.token = token
        self.hello = hello
        # Told after each attach, on the link's thread: a restarted daemon
        # holds none of what the kernel registered with the one before it.
        self.attached_hook = attached
        self.bundle = bundle
        self.grace = grace
        self.lock = threading.RLock()
        self.outbox = Outbox()
        self.inbound = Inbound()
        self.jobs = JobBook()
        self.kept: collections.OrderedDict[str, int] = collections.OrderedDict()
        self.epoch = 0
        self.inner_hooks: frozenset[str] | None = None
        self.connection: socket.socket | None = None
        self.threads: set[threading.Thread] = set()
        self.detached_at = time.monotonic()
        self.listener = bind_short(run_dir, SOCKET, replace=True)
        self.listener.listen(4)
        albedo_identity.write(run_dir)

    def send(self, frame: Mapping[str, object]) -> None:
        with self.lock:
            self.jobs.observe(frame)
            if frame.get("type") in ("job_start", "job"):
                albedo_identity.write(self.run_dir, self.jobs.started)
            seq, data = self.outbox.add(frame)
            self._write(envelope(seq, self.inbound.last, data))

    def send_blob(self, id: str, data: bytes) -> str:
        """Send `data` in parts for cell `id`'s result; returns its digest,
        which the result names in the clip's place."""
        digest = hashlib.sha256(data).hexdigest()
        self._keep(digest, data)
        self._send_parts(id, digest, data)
        return digest

    def resend_blob(self, id: str, digest: str) -> None:
        """Send a kept clip's parts again for cell `id`; a clip no longer kept
        reaches the owner as an image error."""
        try:
            with self._kept_path(digest).open("rb") as kept:
                data = kept.read()
        except OSError:
            return
        if hashlib.sha256(data).hexdigest() == digest:
            self._send_parts(id, digest, data)

    def _send_parts(self, id: str, digest: str, data: bytes) -> None:
        parts = max(1, -(-len(data) // MAX_PART))
        for part in range(parts):
            frame: Blob = {
                "type": "blob",
                "id": id,
                "digest": digest,
                "part": part,
                "parts": parts,
            }
            payload = data[part * MAX_PART : (part + 1) * MAX_PART]
            with self.lock:
                seq, header = self.outbox.add(frame, payload)
                self._write(packet(seq, self.inbound.last, header, payload))

    def _kept_path(self, digest: str) -> Path:
        return Path(self.run_dir) / "clips" / digest

    def _keep(self, digest: str, data: bytes) -> None:
        """Keep a clip on disk, dropping the ones sent longest ago past
        KEPT_CLIP_BYTES. A clip that cannot be written is only not kept."""
        path = self._kept_path(digest)
        with self.lock:
            if digest in self.kept:
                self.kept.move_to_end(digest)
                return
        try:
            path.parent.mkdir(mode=0o700, exist_ok=True, parents=True)
            part = Path(f"{path}.{threading.get_ident()}")
            with part.open("wb") as kept:
                kept.write(data)
            part.replace(path)
        except OSError:
            return
        with self.lock:
            self.kept[digest] = len(data)
            while sum(self.kept.values()) > KEPT_CLIP_BYTES and len(self.kept) > 1:
                old, _ = self.kept.popitem(last=False)
                with contextlib.suppress(OSError):
                    self._kept_path(old).unlink()

    def attached(self) -> bool:
        return self.connection is not None

    def resources(self) -> tuple[set[threading.Thread], set[int]]:
        with self.lock:
            sockets = [self.listener, self.connection]
            return set(self.threads), {s.fileno() for s in sockets if s is not None}

    def configure_hooks(self, epoch: int, names: list[str] | None) -> bool:
        with self.lock:
            if self.connection is None or self.epoch != epoch:
                return False
            self.inner_hooks = None if names is None else frozenset(names)
            return True

    def watch(self, cells_busy: Callable[[], bool], die: Callable[[], None]) -> None:
        def monitor() -> None:
            while True:
                time.sleep(WATCH_INTERVAL)
                if not Path(self.run_dir).is_dir():
                    die()
                busy = cells_busy() or self.jobs.live() > 0
                if not busy and self.idle_for() > self.grace:
                    die()

        self._start(threading.Thread(target=monitor, daemon=True))

    def _start(self, thread: threading.Thread) -> None:
        with self.lock:
            self.threads.add(thread)
        thread.start()

    def idle_for(self) -> float:
        """Seconds with nothing attached; zero while attached."""
        if self.connection is not None:
            return 0.0
        return time.monotonic() - self.detached_at

    def serve(self, dispatch: Callable[[object], None]) -> None:
        """Accept attaches forever; each connection reads on its own thread."""
        while True:
            connection, _ = self.listener.accept()
            thread = threading.Thread(
                target=self._session, args=(connection, dispatch), daemon=True
            )
            self._start(thread)

    def _write(self, data: bytes) -> None:
        connection = self.connection
        if connection is None:
            return
        try:
            write_frame(connection.send, data)
        except OSError:
            self._detach(connection)

    def _detach(self, connection: socket.socket) -> None:
        with self.lock:
            if self.connection is connection:
                self.connection = None
                self.inner_hooks = None
                self.detached_at = time.monotonic()
        with contextlib.suppress(OSError):
            connection.close()

    def _attach(self, connection: socket.socket) -> bool:
        connection.settimeout(ATTACH_TIMEOUT)
        fields = attach_fields(read_frame(connection.recv))
        if fields is None:
            write_frame(connection.send, encode({"refused": "expected attach"}))
            return False
        attach, token = fields
        if not hmac.compare_digest(token.encode(), self.token.encode()):
            write_frame(connection.send, encode({"refused": "wrong token"}))
            return False
        connection.settimeout(None)
        grace = attach.get("grace")
        ack = attach.get("ack")
        with self.lock:
            if isinstance(grace, int | float) and not isinstance(grace, bool):
                self.grace = max(float(grace), 0.0)
            previous, self.connection = self.connection, connection
            self.epoch += 1
            self.inner_hooks = None
            if previous is not None:
                with contextlib.suppress(OSError):
                    previous.shutdown(socket.SHUT_RDWR)
            if isinstance(ack, int) and not isinstance(ack, bool):
                self.outbox.ack(ack)
            hello = {
                **self.hello(),
                "protocol": PROTOCOL,
                "bundle": self.bundle,
                "epoch": self.epoch,
                "ack": self.inbound.last,
                "jobs": list(self.jobs.started.values()),
                "external": self.jobs.external,
                "awaited_external": self.jobs.awaited_external,
                "external_jobs": self.jobs.external_jobs,
                "dropped": self.outbox.dropped,
            }
            write_frame(connection.send, encode({"hello": hello}))
            for seq, data, payload in self.outbox.pending():
                write_frame(
                    connection.send, packet(seq, self.inbound.last, data, payload)
                )
        return True

    def _run_attached_hook(self) -> None:
        if self.attached_hook is not None:
            with contextlib.suppress(RuntimeError):  # The event loop may have closed.
                self.attached_hook()

    def _handle_message(
        self,
        connection: socket.socket,
        message: object,
        dispatch: Callable[[object], None],
    ) -> None:
        if not isinstance(message, dict):
            raise TypeError("expected an envelope")
        # A liveness probe is answered here, on this thread, so the
        # owner learns whether the interpreter can run Python at all:
        # a cell blocking the loop still lets this thread take the GIL;
        # native code that holds it, or a stopped process, does not.
        ping = message.get("ping")
        if isinstance(ping, int) and not isinstance(ping, bool):
            with self.lock:
                if self.connection is connection:
                    self._write(encode({"pong": ping}))
            return
        ack = message.get("ack")
        seq = message.get("seq")
        with self.lock:
            if isinstance(ack, int) and not isinstance(ack, bool):
                self.outbox.ack(ack)
            fresh = isinstance(seq, int) and self.inbound.accept(seq)
        if fresh:
            dispatch(message.get("frame"))
        if isinstance(seq, int):
            with self.lock:
                if self.connection is connection:
                    self._write(encode({"ack": self.inbound.last}))

    def _run_session(
        self, connection: socket.socket, dispatch: Callable[[object], None]
    ) -> None:
        if not self._attach(connection):
            return
        self._run_attached_hook()
        while True:
            self._handle_message(connection, read_frame(connection.recv), dispatch)

    def _session(
        self, connection: socket.socket, dispatch: Callable[[object], None]
    ) -> None:
        try:
            self._run_session(connection, dispatch)
        except OSError, EOFError, TypeError, ValueError:
            pass
        finally:
            self._detach(connection)
            with self.lock:
                self.threads.discard(threading.current_thread())
