"""Forward framed HTTP calls to a move target.

Over SSH this runs on the target. It reads ``daemon.json`` from
``$ALBEDO_HOME`` (default ``~/.albedo``) and calls the loopback daemon
with that token. With ``--mesh`` it runs on the source and dials the
paired machine through the local supervisor, without a token.

Every frame is a 4-byte big-endian length and its payload, on stdin and
stdout. The relay first writes the target home (also its port over SSH) or
``{"error"}`` when no daemon is recorded here. Each call is two frames, a
JSON header ``{"method", "path", "content_type", "timeout"}`` (``timeout``
in seconds, optional) and the raw body; each answer is two
frames, ``{"status"}`` (or ``{"error"}`` when the daemon did not answer)
and the raw response body. stdin closing ends the relay.
"""

import http.client
import json
import os
import socket
import struct
import sys
from pathlib import Path
from typing import BinaryIO, override

TIMEOUT = 60  # seconds a call to the local daemon may take, unless it says


def read_frame(stream: BinaryIO) -> bytes | None:
    header = stream.read(4)
    if len(header) < 4:
        return None
    (length,) = struct.unpack(">I", header)
    payload = stream.read(length)
    return payload if len(payload) == length else None


def write_frame(stream: BinaryIO, payload: bytes) -> None:
    stream.write(struct.pack(">I", len(payload)) + payload)
    stream.flush()


def write_json(stream: BinaryIO, value: object) -> None:
    write_frame(stream, json.dumps(value).encode())


def record(home: str) -> tuple[int, str] | str:
    """The port and token of this home's daemon, or why there are none."""
    path = Path(home) / "daemon.json"
    try:
        with path.open() as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return f"no albedo daemon has run here ({path} is missing)"
    except (OSError, ValueError) as error:
        return f"{path} is unreadable: {error}"
    if not isinstance(data, dict):
        return f"{path} names no daemon port and token"
    port, token = data.get("port"), data.get("token")
    if type(port) is not int or not isinstance(token, str):
        return f"{path} names no daemon port and token"
    return port, token


def exchange(
    connection: http.client.HTTPConnection,
    method: str,
    path: str,
    content_type: str,
    body: bytes,
    *,
    headers: dict[str, str],
    timeout: float,
) -> tuple[int, bytes]:
    if content_type:
        headers["Content-Type"] = content_type
    connection.timeout = timeout
    if connection.sock is not None:
        connection.sock.settimeout(timeout)
    connection.request(method, path, body or None, headers)
    with connection.getresponse() as response:
        return response.status, response.read()


class Daemon:
    """One keep-alive connection to the loopback daemon, reopened on failure."""

    def __init__(self, port: int, token: str) -> None:
        self.port = port
        self.token = token
        self.connection: http.client.HTTPConnection | None = None

    def call(
        self, method: str, path: str, content_type: str, body: bytes, timeout: float
    ) -> tuple[int, bytes]:
        headers = {"Authorization": f"Bearer {self.token}"}
        for attempt in (1, 2):
            if self.connection is None:
                self.connection = http.client.HTTPConnection(
                    "127.0.0.1", self.port, timeout=timeout
                )
            try:
                return exchange(
                    self.connection,
                    method,
                    path,
                    content_type,
                    body,
                    headers=headers,
                    timeout=timeout,
                )
            except OSError, http.client.HTTPException:
                self.close()
                # A kept-alive connection the daemon closed fails once.
                if attempt == 2:
                    raise
        raise AssertionError("unreachable")

    def close(self) -> None:
        if self.connection is not None:
            self.connection.close()
            self.connection = None


class Mesh(http.client.HTTPConnection):
    """The first dial supplies the hello. Each stream takes exactly one request."""

    def __init__(self, home: str, peer: str, timeout: float) -> None:
        super().__init__("mesh.invalid", timeout=timeout)
        self.control = str(Path(home) / "mesh" / "control.sock")
        self.command = json.dumps(
            {"op": "dial", "name": peer, "service": "api"}
        ).encode()
        self.home: str | None = None
        self.connect()

    @override
    def connect(self) -> None:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stream:
            stream.settimeout(self.timeout)
            stream.connect(self.control)
            stream.sendall(self.command + b"\n")
            # The peer cannot answer HTTP until we send the request.
            with stream.makefile("rb") as source:
                line = source.readline(65536)
            if not line.endswith(b"\n"):
                raise OSError("missing mesh reply")
            answer = json.loads(line)
            if not isinstance(answer, dict) or answer.get("ok") is not True:
                detail = answer.get("error") if isinstance(answer, dict) else None
                raise OSError(detail or "mesh dial refused")
            home = answer.get("home")
            if not isinstance(home, str) or not home.startswith("/"):
                raise OSError("missing target home")
            if self.home is not None and home != self.home:
                raise OSError("mesh target home changed")
            self.home = home
            self.sock = stream.dup()

    def call(
        self, method: str, path: str, content_type: str, body: bytes, timeout: float
    ) -> tuple[int, bytes]:
        try:
            return exchange(
                self,
                method,
                path,
                content_type,
                body,
                headers={"Connection": "close"},
                timeout=timeout,
            )
        finally:
            self.close()


def connect() -> tuple[Daemon | Mesh, dict[str, object]]:
    if sys.argv[1:2] == ["--mesh"]:
        home, peer, timeout = sys.argv[2:]
        mesh = Mesh(home, peer, int(timeout) / 1000)
        return mesh, {"home": mesh.home}
    home = os.environ.get("ALBEDO_HOME") or str(Path("~/.albedo").expanduser())
    found = record(home)
    if isinstance(found, str):
        raise OSError(found)
    return Daemon(*found), {"home": home, "port": found[0]}


def main() -> int:
    source, sink = sys.stdin.buffer, sys.stdout.buffer
    try:
        daemon, hello = connect()
    except (OSError, ValueError) as error:
        write_json(sink, {"error": str(error)})
        return 0
    try:
        write_json(sink, hello)
        while True:
            header = read_frame(source)
            body = read_frame(source)
            if header is None or body is None:
                return 0
            call = json.loads(header)
            try:
                status, answer = daemon.call(
                    call["method"],
                    call["path"],
                    call.get("content_type", ""),
                    body,
                    float(call.get("timeout") or TIMEOUT),
                )
            except (OSError, ValueError, http.client.HTTPException) as error:
                write_json(
                    sink,
                    {"error": f"the target daemon is not answering: {error}"},
                )
                write_frame(sink, b"")
                continue
            write_json(sink, {"status": status})
            write_frame(sink, answer)
    finally:
        daemon.close()


if __name__ == "__main__":
    sys.exit(main())
