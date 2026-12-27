"""One HTTP exchange per peer stream. Only the receiving home holds its bearer."""

import asyncio
import http.client
import json
import re
import socket
from pathlib import Path

from mesh.wire import LIMIT, Stream, bridge

MAX_BODY = 32 * 1024 * 1024
_DROP = {
    b"authorization",
    b"proxy-authorization",
    b"cookie",
    b"origin",
    b"x-albedo-mesh-peer",
    b"referer",
    b"connection",
    b"host",
    b"upgrade",
    b"keep-alive",
    b"forwarded",
}


def _endpoint(home: Path) -> tuple[int, str]:
    data = json.loads((home / "daemon.json").read_bytes())
    port, token = data["port"], data["token"]
    if type(port) is not int or not 1 <= port <= 65535:
        raise ValueError("invalid daemon port")
    if not isinstance(token, str) or not token or "\r" in token or "\n" in token:
        raise ValueError("invalid daemon token")
    return port, token


def _field(line: bytes) -> tuple[bytes, bytes]:
    field, separator, value = line.partition(b":")
    if (
        not separator
        or not re.fullmatch(rb"[a-zA-Z0-9_-]+", field)
        or b"\r" in value
        or b"\n" in value
    ):
        raise ValueError("invalid header")
    name = field.lower()
    return name, value


def _headers(raw: bytes, port: int, token: str) -> bytes:
    start, *lines = raw.removesuffix(b"\r\n\r\n").split(b"\r\n")
    if not re.fullmatch(
        rb"(?:GET|POST|HEAD|PUT|PATCH|DELETE|OPTIONS) /[^ \x00-\x1f]* HTTP/1[.]1", start
    ):
        raise ValueError("invalid request line")
    result = [
        start,
        f"Host: 127.0.0.1:{port}".encode(),
        f"Authorization: Bearer {token}".encode(),
        b"X-Albedo-Mesh-Peer: 1",
    ]
    upgrade = False
    framing = False
    for line in lines:
        name, value = _field(line)
        if name == b"upgrade":
            upgrade = value.strip().lower() == b"websocket"
        if name in {b"transfer-encoding", b"content-length"}:
            if framing:
                raise ValueError("ambiguous HTTP body length")
            framing = True
        if name not in _DROP and not name.startswith(
            (b"x-albedo-iroh-", b"x-forwarded-")
        ):
            result.append(line)
    if upgrade:
        result.extend([b"Connection: Upgrade", b"Upgrade: websocket"])
    else:
        result.append(b"Connection: close")
    return b"\r\n".join(result) + b"\r\n\r\n"


async def forward(home: Path, stream: Stream) -> None:
    reader, writer = stream
    async with asyncio.timeout(10):
        raw = await reader.readuntil(b"\r\n\r\n")
        port, token = _endpoint(home)
        headers = _headers(raw, port, token)
        remote, out = await asyncio.open_connection("127.0.0.1", port)
    out.write(headers)
    await bridge(reader, writer, remote, out)


def _line(client: socket.socket) -> None:
    raw = bytearray()
    while len(raw) < LIMIT:
        chunk = client.recv(1024)
        if not chunk:
            raise OSError("mesh connection closed")
        raw.extend(chunk)
        if raw.endswith(b"\n"):
            response = json.loads(raw)
            if response.get("ok") is not True:
                raise OSError(response.get("error", "dial failed"))
            return
    raise ValueError("mesh response too large")


def _body(response: http.client.HTTPResponse) -> tuple[int, bytes]:
    body = response.read(MAX_BODY + 1)
    if len(body) > MAX_BODY:
        raise ValueError("mesh response too large")
    return response.status, body


def _local(
    home: Path, method: str, path: str, data: bytes, mime: str
) -> tuple[int, bytes]:
    port, token = _endpoint(home)
    client = http.client.HTTPConnection("127.0.0.1", port, timeout=45)
    headers = {"Authorization": f"Bearer {token}", "Connection": "close"}
    if data:
        headers["Content-Type"] = mime
    try:
        client.request(method, path, data or None, headers)
        with client.getresponse() as response:
            return _body(response)
    except http.client.HTTPException as error:
        raise OSError("local daemon connection failed") from error
    finally:
        client.close()


async def local(
    home: Path,
    method: str,
    path: str,
    data: bytes = b"",
    mime: str = "application/json",
) -> tuple[int, bytes]:
    """Fixed loopback destination. Do not follow redirects or retry a lost write."""
    return await asyncio.to_thread(_local, home, method, path, data, mime)


def get(home: Path, machine: str | None, path: str) -> tuple[int, bytes]:
    """Blocking replica GET, called off the supervisor's event loop."""
    if not re.fullmatch(r"/[^ \x00-\x1f]*", path):
        raise ValueError("invalid API path")
    auth = ""
    if machine is None:
        port, token = _endpoint(home)
        host = f"127.0.0.1:{port}"
        auth = f"Authorization: Bearer {token}\r\n"
        client = socket.create_connection(("127.0.0.1", port), timeout=15)
    else:
        host = "mesh.invalid"
        client = socket.socket(socket.AF_UNIX)
    with client:
        client.settimeout(30)
        if machine is not None:
            client.connect(str(home / "mesh/control.sock"))
            command = {"op": "dial", "name": machine, "service": "api"}
            client.sendall(json.dumps(command).encode() + b"\n")
            _line(client)
        client.sendall(
            f"GET {path} HTTP/1.1\r\nHost: {host}\r\n"
            f"{auth}Connection: close\r\n\r\n".encode()
        )
        with http.client.HTTPResponse(client) as response:
            response.begin()
            return _body(response)
