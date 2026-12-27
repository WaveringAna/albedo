"""Private control frames and duplex streams. One request per connection."""

import asyncio
import json
from collections.abc import Awaitable, Callable, Mapping
from pathlib import Path

type Message = dict[str, object]
type Stream = tuple[asyncio.StreamReader, asyncio.StreamWriter]
type Handler = Callable[[asyncio.StreamReader, asyncio.StreamWriter], Awaitable[None]]
LIMIT = 64 * 1024
DOCUMENT = 1024 * 1024


def send(
    writer: asyncio.StreamWriter, message: Mapping[str, object], *, limit: int = LIMIT
) -> None:
    raw = (
        json.dumps(
            message, separators=(",", ":"), ensure_ascii=False, allow_nan=False
        ).encode()
        + b"\n"
    )
    if len(raw) > limit:
        raise ValueError("mesh response too large")
    writer.write(raw)


async def receive(reader: asyncio.StreamReader, *, limit: int = LIMIT) -> Message:
    line = await reader.readuntil(b"\n")
    if len(line) > limit:
        raise ValueError("mesh request too large")
    message = json.loads(line)
    if not isinstance(message, dict) or not message:
        raise ValueError("invalid mesh request")
    return message


async def reply(reader: asyncio.StreamReader, *, limit: int = LIMIT) -> Message:
    message = await receive(reader, limit=limit)
    if message.get("ok") is not True:
        raise ValueError(str(message.get("error", "peer refused the request")))
    return message


async def _copy(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    while data := await reader.read(LIMIT):
        writer.write(data)
        await writer.drain()
    if writer.can_write_eof():
        writer.write_eof()


async def bridge(
    left: asyncio.StreamReader,
    first: asyncio.StreamWriter,
    right: asyncio.StreamReader,
    second: asyncio.StreamWriter,
) -> None:
    tasks = [
        asyncio.create_task(_copy(left, second)),
        asyncio.create_task(_copy(right, first)),
    ]
    try:
        await asyncio.gather(*tasks)
    finally:
        for task in tasks:
            task.cancel()
        first.close()
        second.close()
        await asyncio.gather(*tasks, return_exceptions=True)


class Listeners:
    """Close in-flight work on shutdown, including pre-admission reads."""

    def __init__(self) -> None:
        self.tasks: set[asyncio.Task[None]] = set()

    async def listen(
        self, path: Path, handle: Handler, *, limit: int = LIMIT
    ) -> asyncio.Server:
        async def run(
            reader: asyncio.StreamReader, writer: asyncio.StreamWriter
        ) -> None:
            try:
                await handle(reader, writer)
            except (
                ValueError,
                OSError,
                asyncio.IncompleteReadError,
                asyncio.LimitOverrunError,
            ):
                pass
            finally:
                writer.close()

        def accept(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
            if len(self.tasks) >= 256:
                writer.close()
                return
            task = asyncio.create_task(run(reader, writer))
            self.tasks.add(task)
            task.add_done_callback(self.tasks.discard)

        return await asyncio.start_unix_server(accept, path, limit=limit)

    async def stop(self) -> None:
        handlers = list(self.tasks)
        for task in handlers:
            task.cancel()
        await asyncio.gather(*handlers, return_exceptions=True)
