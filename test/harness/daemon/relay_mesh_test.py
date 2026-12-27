"""One control dial per HTTP request, without a daemon bearer on the wire."""

import http.client
import json
import socket
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

from albedo_transfer_relay import Mesh

PEER = "1b" * 32
SEGMENT = "/transfers/a/import/segments/5?offset=524288"
CHUNK = bytes(range(256)) * 2048


def accept(listener: socket.socket) -> socket.socket:
    stream, _ = listener.accept()
    stream.settimeout(5)
    with stream.makefile("rb") as source:
        assert json.loads(source.readline()) == {
            "op": "dial",
            "name": PEER,
            "service": "api",
        }
    return stream


def serve(listener: socket.socket) -> None:
    for request, body in [
        (f"PUT {SEGMENT}", CHUNK),
        ("POST /mail/forwarded/collect", b"{}"),
    ]:
        with accept(listener) as stream, stream.makefile("rb") as source:
            stream.sendall(b'{"ok":true,"home":"/there"}\n')
            assert source.readline() == f"{request} HTTP/1.1\r\n".encode()
            headers = http.client.parse_headers(source)
            assert "authorization" not in headers
            assert headers["connection"] == "close"
            assert source.read(int(headers["content-length"])) == body
            stream.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")
    with accept(listener) as stream:
        stream.sendall(b'{"ok":false,"error":"revoked"}\n')
        assert stream.recv(1) == b""


def test_single_use_streams_and_revocation() -> None:
    with (
        tempfile.TemporaryDirectory(dir="/tmp") as home,
        socket.socket(socket.AF_UNIX) as listener,
    ):
        control = Path(home) / "mesh" / "control.sock"
        control.parent.mkdir()
        listener.bind(str(control))
        listener.listen()
        listener.settimeout(5)
        with ThreadPoolExecutor(max_workers=1) as pool:
            done = pool.submit(serve, listener)
            mesh = Mesh(home, PEER, 5)
            assert mesh.home == "/there"
            assert mesh.call("PUT", SEGMENT, "application/octet-stream", CHUNK, 5) == (
                200,
                b"{}",
            )
            assert mesh.call(
                "POST", "/mail/forwarded/collect", "application/json", b"{}", 5
            ) == (200, b"{}")
            with pytest.raises(OSError, match="revoked"):
                mesh.call("POST", "/mail/forwarded", "application/json", b"private", 5)
            done.result()
