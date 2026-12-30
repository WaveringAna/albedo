"""A small asyncio WebSocket client, and a stdio bridge for ssh's ProxyCommand.

    python python/runtime/services/albedo_ws.py    # URL and headers from env

The bridge copies stdin to binary messages and messages to stdout until either
side ends. The url and headers travel in the environment because they carry
tokens, which a command line would show to every process on the host.
"""

import asyncio
import base64
import contextlib
import hashlib
import json
import os
import struct
import sys
from dataclasses import dataclass
lazy import urllib.parse

import albedo_proxy

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
HTTP_READ_LIMIT = 64 * 1024
# How long closing waits for the peer before dropping the connection.
CLOSE_SECONDS = 5.0
TEXT, BINARY, CLOSE, PING, PONG, CONTINUATION = 0x1, 0x2, 0x8, 0x9, 0xA, 0x0


@dataclass
class CloseFrame:
    code: int
    reason: str


class ConnectionClosed(Exception):
    def __init__(self, code: int = 1006, reason: str = "") -> None:
        super().__init__(f"WebSocket closed: {code} {reason}")
        self.code = code
        self.reason = reason
        self.rcvd = CloseFrame(code, reason)
        self.sent: CloseFrame | None = None


def mask(payload: bytes, key: bytes) -> bytes:
    """`payload` XORed with the repeating 4-byte `key`; applying it twice undoes it."""
    size = len(payload)
    stream = (key * (size // 4 + 1))[:size]
    return (int.from_bytes(payload, "big") ^ int.from_bytes(stream, "big")).to_bytes(
        size, "big"
    )


def frame(opcode: int, payload: bytes) -> bytes:
    """One final, masked client frame."""
    key = os.urandom(4)
    size = len(payload)
    if size <= 125:
        head = struct.pack("!BB", 0x80 | opcode, 0x80 | size)
    elif size <= 0xFFFF:
        head = struct.pack("!BBH", 0x80 | opcode, 0x80 | 126, size)
    else:
        head = struct.pack("!BBQ", 0x80 | opcode, 0x80 | 127, size)
    return head + key + mask(payload, key)


async def _refusal(reader: asyncio.StreamReader, headers: dict[str, str]) -> str:
    # Don't lose the status if the server stalls halfway through its explanation.
    body = bytearray()
    chunked = headers.get("transfer-encoding", "").lower() == "chunked"
    with contextlib.suppress(OSError, ValueError, asyncio.IncompleteReadError):
        async with asyncio.timeout(1):
            while len(body) < 4096:
                if chunked:
                    size = int((await reader.readline()).split(b";", 1)[0], 16)
                else:
                    size = int(headers.get("content-length", "4096"))
                if size <= 0:
                    break
                await _read_into(reader, body, min(size, 4096 - len(body)))
                if not chunked or len(body) == 4096:
                    break
                if await reader.readexactly(2) != b"\r\n":
                    break
    return body.decode(errors="replace").strip()


async def _read_into(reader: asyncio.StreamReader, body: bytearray, size: int) -> None:
    while size:
        part = await reader.read(size)
        if not part:
            break
        body.extend(part)
        size -= len(part)


class SimpleWebSocketClient:
    def __init__(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        max_message_bytes: int = 16 * 1024 * 1024,
    ) -> None:
        self.reader = reader
        self.writer = writer
        self.max_message_bytes = max_message_bytes
        self._closed = False
        self._close_sent = False
        self.close_code: int | None = None
        self.close_reason: str = ""

    @staticmethod
    def _build_handshake_request(
        parsed: urllib.parse.SplitResult,
        key: str,
        headers: dict[str, str] | None,
    ) -> bytes:
        hostname = parsed.hostname or "127.0.0.1"
        port = parsed.port or (443 if parsed.scheme == "wss" else 80)
        path = parsed.path or "/"
        if parsed.query:
            path = f"{path}?{parsed.query}"
        host_header = f"{hostname}:{port}" if parsed.port else hostname
        lines = [
            f"GET {path} HTTP/1.1",
            f"Host: {host_header}",
            "Upgrade: websocket",
            "Connection: Upgrade",
            f"Sec-WebSocket-Key: {key}",
            "Sec-WebSocket-Version: 13",
        ]
        if headers:
            lines.extend(f"{k}: {v}" for k, v in headers.items())
        return ("\r\n".join(lines) + "\r\n\r\n").encode("ascii")

    @staticmethod
    async def _verify_handshake_response(
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        key: str,
    ) -> None:
        status_line = await reader.readline()
        if not status_line:
            writer.close()
            raise ConnectionClosed(1006, "EOF during WebSocket handshake")
        parts = status_line.decode("latin1").split(" ", 2)
        resp_headers: dict[str, str] = {}
        while True:
            line = await reader.readline()
            if line in (b"\r\n", b"\n", b""):
                break
            hparts = line.decode("latin1").split(":", 1)
            if len(hparts) == 2:
                resp_headers[hparts[0].strip().lower()] = hparts[1].strip()

        if len(parts) < 2 or parts[1] != "101":
            body = await _refusal(reader, resp_headers)
            writer.close()
            status = status_line.decode("latin1").strip()
            raise ConnectionClosed(1002, f"Handshake failed: {status} {body}".rstrip())

        expected_accept = base64.b64encode(
            hashlib.sha1((key + GUID).encode("ascii"), usedforsecurity=False).digest()
        ).decode("ascii")
        accept = resp_headers.get("sec-websocket-accept")
        if accept != expected_accept:
            writer.close()
            raise ConnectionClosed(
                1002,
                (
                    "Sec-WebSocket-Accept mismatch: "
                    f"expected {expected_accept}, got {accept}"
                ),
            )

    @classmethod
    async def connect(
        cls,
        url: str,
        *,
        headers: dict[str, str] | None = None,
        timeout: float = 15,
        max_message_bytes: int = 16 * 1024 * 1024,
        proxy: albedo_proxy.Route | None = None,
    ) -> SimpleWebSocketClient:
        parsed = urllib.parse.urlsplit(url)
        if parsed.scheme not in ("ws", "wss"):
            raise ValueError(f"Expected ws:// or wss:// URL, got: {url!r}")
        hostname = parsed.hostname or "127.0.0.1"
        port = parsed.port or (443 if parsed.scheme == "wss" else 80)

        async with asyncio.timeout(timeout):
            reader, writer = await albedo_proxy.open_connection(
                hostname,
                port,
                proxy,
                tls=parsed.scheme == "wss",
                timeout=timeout,
                limit=max(HTTP_READ_LIMIT, max_message_bytes),
            )
            key = base64.b64encode(os.urandom(16)).decode("ascii")
            writer.write(cls._build_handshake_request(parsed, key, headers))
            await writer.drain()
            await cls._verify_handshake_response(reader, writer, key)
            return cls(reader, writer, max_message_bytes=max_message_bytes)

    async def send(self, data: str | bytes) -> None:
        """Send one text message for a str, one binary message for bytes."""
        if self._closed or self.writer.is_closing():
            raise ConnectionClosed(self.close_code or 1000, self.close_reason)
        if isinstance(data, str):
            self.writer.write(frame(TEXT, data.encode("utf-8")))
        else:
            self.writer.write(frame(BINARY, data))
        await self.writer.drain()

    async def _read_frame_header(self) -> tuple[bool, int, bool, int]:
        try:
            head = await self.reader.readexactly(2)
        except (
            asyncio.IncompleteReadError,
            ConnectionResetError,
            BrokenPipeError,
        ) as exc:
            self._closed = True
            raise ConnectionClosed(1006, "Connection closed abruptly") from exc

        b1, b2 = head[0], head[1]
        fin = bool(b1 & 0x80)
        opcode = b1 & 0x0F
        is_masked = bool(b2 & 0x80)
        payload_len = b2 & 0x7F

        if payload_len == 126:
            ext = await self.reader.readexactly(2)
            payload_len = struct.unpack("!H", ext)[0]
        elif payload_len == 127:
            ext = await self.reader.readexactly(8)
            payload_len = struct.unpack("!Q", ext)[0]
        return fin, opcode, is_masked, payload_len

    async def _close_from_frame(self, payload: bytes) -> ConnectionClosed:
        code = 1000
        reason = ""
        if len(payload) >= 2:
            code = struct.unpack("!H", payload[:2])[0]
            reason = payload[2:].decode("utf-8", errors="replace")
        self.close_code = code
        self.close_reason = reason
        self._closed = True
        if not self._close_sent:
            with contextlib.suppress(OSError, RuntimeError):
                self._close_sent = True
                await self._finish(b"", wait_closed=False)
        return ConnectionClosed(code, reason)

    async def _check_frame_size(
        self, opcode: int, payload_len: int, total_len: int
    ) -> int:
        if opcode in (CLOSE, PING, PONG):
            if payload_len > 125:
                await self.close(1002, "Control frame exceeds size limit")
                raise ConnectionClosed(1002, "Control frame exceeds size limit")
            return total_len
        total_len += payload_len
        if total_len > self.max_message_bytes:
            await self.close(1009, "Message exceeds size limit")
            exc = ConnectionClosed(
                1009, f"Message exceeded max_message_bytes {self.max_message_bytes}"
            )
            exc.sent = CloseFrame(1009, "Message exceeds size limit")
            raise exc
        return total_len

    async def _read_frame_payload(self, *, is_masked: bool, payload_len: int) -> bytes:
        key = await self.reader.readexactly(4) if is_masked else b""
        payload = await self.reader.readexactly(payload_len)
        return mask(payload, key) if is_masked else payload

    async def recv_bytes(self) -> bytes:
        """The next message's bytes; control frames are answered on the way."""
        fragments: list[bytes] = []
        total_len = 0

        while True:
            if self._closed:
                raise ConnectionClosed(self.close_code or 1000, self.close_reason)

            fin, opcode, is_masked, payload_len = await self._read_frame_header()
            total_len = await self._check_frame_size(opcode, payload_len, total_len)
            payload = await self._read_frame_payload(
                is_masked=is_masked, payload_len=payload_len
            )

            if opcode == CLOSE:
                raise await self._close_from_frame(payload)
            if opcode == PING:
                self.writer.write(frame(PONG, payload))
                await self.writer.drain()
            elif opcode == PONG:
                continue
            elif opcode in (TEXT, BINARY, CONTINUATION):
                fragments.append(payload)
                if fin:
                    return b"".join(fragments)
            else:
                raise ConnectionClosed(1002, f"Unknown WebSocket opcode: {opcode}")

    async def recv_message(self) -> str:
        return (await self.recv_bytes()).decode("utf-8", errors="replace")

    async def close(self, code: int = 1000, reason: str = "") -> None:
        if self._closed and self._close_sent:
            return
        self._closed = True
        if not self._close_sent:
            self._close_sent = True
            with contextlib.suppress(OSError, RuntimeError, struct.error):
                payload = struct.pack("!H", code) + reason.encode("utf-8")[:123]
                await self._finish(payload, wait_closed=True)

    async def _send_close(self, payload: bytes) -> None:
        with contextlib.closing(self.writer):
            self.writer.write(frame(CLOSE, payload))
            await self.writer.drain()

    async def _finish(self, payload: bytes, *, wait_closed: bool) -> None:
        """Flush the close frame and close the socket, dropping it instead
        when a peer that stopped reading holds either up past CLOSE_SECONDS."""
        try:
            async with asyncio.timeout(CLOSE_SECONDS):
                await self._send_close(payload)
                if wait_closed:
                    await self.writer.wait_closed()
        except TimeoutError:
            self.writer.transport.abort()


async def bridge(
    url: str, headers: dict[str, str], proxy: albedo_proxy.Route | None
) -> None:
    """Copy stdin to the socket and the socket to stdout until either ends."""
    socket = await SimpleWebSocketClient.connect(url, headers=headers, proxy=proxy)
    loop = asyncio.get_running_loop()
    stdin = asyncio.StreamReader()

    async def upstream() -> None:
        while chunk := await stdin.read(65536):
            await socket.send(chunk)

    async def downstream() -> None:
        try:
            while True:
                sys.stdout.buffer.write(await socket.recv_bytes())
                sys.stdout.buffer.flush()
        except ConnectionClosed:
            pass

    try:
        transport, _ = await loop.connect_read_pipe(
            lambda: asyncio.StreamReaderProtocol(stdin), sys.stdin.buffer
        )
        tasks = [asyncio.create_task(upstream()), asyncio.create_task(downstream())]
        try:
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        finally:
            transport.close()
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
    finally:
        await socket.close()


def main() -> int:
    try:
        url = os.environ["ALBEDO_WS_URL"]
        headers = json.loads(os.environ.get("ALBEDO_WS_HEADERS", "{}"))
        proxy = albedo_proxy.from_env(os.environ.get("ALBEDO_OUTBOUND_PROXY"))
        asyncio.run(bridge(url, headers, proxy))
    except (KeyError, ValueError, OSError, ConnectionClosed) as error:
        sys.stderr.write(f"ws bridge: {error!r}\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
