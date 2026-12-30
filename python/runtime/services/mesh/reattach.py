"""Keep the two local kernel sockets open across a lost authenticated link.

The host issues a handle before the first byte of the visit header. Both ends
retain unacknowledged bytes and exchange receive positions on each new link.
Only the link can be replaced. Losing either supervisor ends the visit.
"""

import asyncio
import contextlib
import json
import secrets
import socket
import struct
from collections.abc import Awaitable, Callable, Generator

from albedo_visits import VisitHost
from mesh.membership import key
from mesh.wire import LIMIT, Stream, bridge, receive, send

type Dial = Callable[[str], Awaitable[Stream]]
type Slot = tuple[str, str]

GRACE = 45
HEARTBEAT = 5
WINDOW = 8 * LIMIT
# Offset and payload size. A zero size acknowledges the offset.
_FRAME = struct.Struct("!QI")
_END = 0xFFFFFFFF
_LOST = (OSError, asyncio.IncompleteReadError)


class _Pipe:
    def __init__(self, local: Stream) -> None:
        self.reader, self.writer = local
        self.pending = bytearray()
        self.confirmed = 0
        self.received = 0
        self.credit = asyncio.Event()
        self.expiry: asyncio.TimerHandle | None = None

    def begin(self, header: bytes) -> None:
        # The peer must have acknowledged zero bytes before the first visit.
        if self.confirmed or self.pending:
            raise ValueError("kernel visit already started")
        self.pending.extend(header)

    def acknowledge(self, offset: object) -> None:
        end = self.confirmed + len(self.pending)
        if type(offset) is not int or not self.confirmed <= offset <= end:
            raise ValueError("invalid kernel receipt")
        del self.pending[: offset - self.confirmed]
        self.confirmed = offset
        self.credit.set()

    async def _next(self) -> bytes:
        while True:
            if space := WINDOW - len(self.pending):
                try:
                    data = await self.reader.read(min(space, LIMIT))
                except OSError as error:
                    raise ValueError("local kernel socket lost") from error
                if data or not self.pending:
                    return data
            self.credit.clear()
            await self.credit.wait()

    async def _send(self, writer: asyncio.StreamWriter) -> None:
        if self.pending:
            writer.write(_FRAME.pack(self.confirmed, len(self.pending)) + self.pending)
        while True:
            async with asyncio.timeout(HEARTBEAT * 3):
                await writer.drain()
            try:
                async with asyncio.timeout(HEARTBEAT):
                    data = await self._next()
            except TimeoutError:
                writer.write(_FRAME.pack(self.received, 0))
                continue
            offset = self.confirmed + len(self.pending)
            if not data:
                writer.write(_FRAME.pack(offset, _END))
                async with asyncio.timeout(HEARTBEAT * 3):
                    await writer.drain()
                return
            self.pending.extend(data)
            writer.write(_FRAME.pack(offset, len(data)) + data)

    async def _deliver(self, data: bytes) -> None:
        try:
            async with asyncio.timeout(GRACE):
                await self.writer.drain()
            # No cancellation point between local delivery and the receipt.
            self.writer.write(data)
            self.received += len(data)
        except OSError as error:
            raise ValueError("local kernel socket lost") from error

    async def _receive(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        while True:
            async with asyncio.timeout(HEARTBEAT * 3):
                offset, size = _FRAME.unpack(await reader.readexactly(_FRAME.size))
                if size == 0:
                    self.acknowledge(offset)
                    continue
                if offset != self.received:
                    raise ValueError("out of order kernel data")
                if size == _END:
                    return
                if size > WINDOW:
                    raise ValueError("oversized kernel frame")
                data = await reader.readexactly(size)
            await self._deliver(data)
            # Only the sender drains. If both readers wait behind queued payloads
            # neither side can make progress. Heartbeats repeat the latest receipt.
            if writer.transport.get_write_buffer_size() <= WINDOW:
                writer.write(_FRAME.pack(self.received, 0))

    async def relay(self, stream: Stream) -> None:
        tasks = [
            asyncio.create_task(self._send(stream[1])),
            asyncio.create_task(self._receive(*stream)),
        ]
        try:
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        except BaseException:
            stream[1].transport.abort()
            raise
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)


async def _handshake(pipe: _Pipe, stream: Stream, handle: str | None) -> str:
    reader, writer = stream
    send(writer, {"handle": handle, "received": pipe.received})
    async with asyncio.timeout(10):
        response = await receive(reader)
    if response.get("busy") is True:
        raise ConnectionError("previous kernel stream still attached")
    if response.get("ok") is not True:
        raise ValueError("kernel unavailable")
    current = key(response.get("handle"))
    if handle is not None and handle != current:
        raise ValueError("kernel handle changed")
    pipe.acknowledge(response.get("received"))
    return current


async def _attach(pipe: _Pipe, dial: Dial, handle: str | None) -> tuple[Stream, str]:
    try:
        stream = await dial("reattach")
    except ValueError as error:
        # The router reports unreachable peers in a negative dial reply.
        raise ConnectionError(str(error)) from error
    try:
        return stream, await _handshake(pipe, stream, handle)
    except BaseException:
        stream[1].close()
        raise


async def _resume(pipe: _Pipe, dial: Dial, handle: str) -> Stream:
    async with asyncio.timeout(GRACE):
        delay = 0.1
        while True:
            try:
                stream, _ = await _attach(pipe, dial, handle)
            except _LOST:
                await asyncio.sleep(delay)
                delay = min(2, delay * 2)
            else:
                return stream


async def _visit(local: Stream, dial: Dial) -> None:
    async with asyncio.timeout(10):
        header = await local[0].readuntil(b"\n")
        request = json.loads(header)
    if not isinstance(request, dict) or len(header) > LIMIT:
        raise ValueError("invalid visit header")
    if request.get("op") != "kernel":
        remote = await dial("kernel")
        try:
            remote[1].write(header)
            await bridge(*local, *remote)
        except BaseException:
            remote[1].transport.abort()
            raise
        return
    pipe = _Pipe(local)
    stream, handle = await _attach(pipe, dial, None)
    pipe.begin(header)
    while True:
        with contextlib.closing(stream[1]), contextlib.suppress(*_LOST):
            await pipe.relay(stream)
            return
        stream = await _resume(pipe, dial, handle)


async def _open(host: VisitHost, identity: str) -> _Pipe:
    left, right = socket.socketpair()
    try:
        local = await asyncio.open_unix_connection(sock=left)
    except BaseException:
        right.close()
        raise
    try:
        host.accept(*await asyncio.open_unix_connection(sock=right), identity)
    except BaseException:
        local[1].close()
        raise
    return _Pipe(local)


class Visits:
    def __init__(self, host: VisitHost) -> None:
        self.host = host
        self.slots: dict[Slot, _Pipe] = {}
        self.active: dict[asyncio.Task[None], str] = {}
        self.opening = asyncio.Lock()

    def _drop(self, slot: Slot, *, flush: bool = False) -> None:
        if pipe := self.slots.pop(slot, None):
            if pipe.expiry:
                pipe.expiry.cancel()
            if flush:
                pipe.writer.close()
            else:
                pipe.writer.transport.abort()

    def revoke(self, identity: str) -> None:
        for task, peer in self.active.items():
            if peer == identity:
                task.cancel()
        for slot in list(self.slots):
            if slot[0] == identity:
                self._drop(slot)

    async def stop(self) -> None:
        for slot in list(self.slots):
            self._drop(slot)
        for task in self.active:
            task.cancel()
        await asyncio.gather(*self.active, return_exceptions=True)

    @contextlib.contextmanager
    def _track(self, identity: str, stream: Stream) -> Generator[None]:
        task = asyncio.current_task()
        assert task is not None
        self.active[task] = identity
        try:
            yield
        except BaseException:
            stream[1].transport.abort()
            raise
        finally:
            del self.active[task]
            stream[1].close()

    async def connect(self, identity: str, local: Stream, dial: Dial) -> None:
        with self._track(identity, local):
            await _visit(local, dial)

    async def incoming(self, identity: str, stream: Stream) -> None:
        with self._track(identity, stream):
            async with asyncio.timeout(10):
                request = await receive(stream[0])
            if "handle" not in request:
                raise ValueError("missing kernel handle")
            handle = request["handle"]
            if handle is None:
                async with self.opening:
                    if len(self.slots) >= 16:
                        send(stream[1], {"ok": False})
                        return
                    slot = identity, secrets.token_hex(32)
                    pipe = await _open(self.host, identity)
                    self.slots[slot] = pipe
            else:
                slot = identity, key(handle)
                previous = self.slots.get(slot)
                if previous is None or previous.expiry is None:
                    send(stream[1], {"ok": False, "busy": previous is not None})
                    return
                previous.expiry.cancel()
                previous.expiry = None
                pipe = previous
            try:
                pipe.acknowledge(request.get("received"))
                send(
                    stream[1],
                    {"ok": True, "handle": slot[1], "received": pipe.received},
                )
                await pipe.relay(stream)
            except _LOST:
                loop = asyncio.get_running_loop()
                pipe.expiry = loop.call_later(GRACE, self._drop, slot)
            except BaseException:
                self._drop(slot)
                raise
            else:
                self._drop(slot, flush=True)
