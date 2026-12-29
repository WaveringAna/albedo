"""Admission and persistence contract for the paired visit endpoint."""

import asyncio
import json
import os
import tempfile
from pathlib import Path

import pytest

import albedo_visits
from fixtures.remote_host.paired import helper, identity


async def request(
    socket: Path, body: bytes = b"", /, **values: object
) -> dict[str, object]:
    reader, writer = await asyncio.open_unix_connection(socket)
    try:
        writer.write(json.dumps({"version": 1, **values}).encode() + b"\n" + body)
        writer.write_eof()
        reply = json.loads(await asyncio.wait_for(reader.readline(), 5))
        assert isinstance(reply, dict)
        return reply
    finally:
        writer.close()
        await writer.wait_closed()


def test_reject_unavailable_kernel_and_interrupted_write(tmp_path: Path) -> None:
    dest = tmp_path / "original"
    dest.write_bytes(b"saved")
    host = albedo_visits.VisitHost("box", tmp_path, ["run"])

    async def exercise(socket: Path) -> None:
        async with host.listen(socket):
            bad = await request(socket, op="kernel", modules=["run"], bundle="other")
            assert bad == {"ok": False, "error": "incompatible kernel bundle"}
            refused = await request(
                socket, op="kernel", modules=["unknown"], bundle=host.bundle
            )
            assert refused == {"ok": False, "error": "kernel module unavailable"}
            for action, body in [
                ("remove", str(tmp_path)),
                ("gather", {"route": "run", "root": str(tmp_path)}),
                ("gather", {"route": "project", "dir": str(tmp_path.parent)}),
            ]:
                denied = await request(socket, op="session", action=action, body=body)
                assert denied["ok"] is False
            short = await request(
                socket, b"truncated", op="write", path=str(dest), size=50000
            )
            assert short["ok"] is False
            invalid = await request(
                socket, op="read", path=str(tmp_path / ".." / "sibling")
            )
            assert invalid == {"ok": False, "error": "outside the shared workspace"}

    with tempfile.TemporaryDirectory(dir="/tmp") as directory:
        asyncio.run(exercise(Path(directory) / "host.sock"))
    assert list(tmp_path.iterdir()) == [dest]
    assert dest.read_bytes() == b"saved"


def test_upload_preserves_executable_mode(tmp_path: Path) -> None:
    dest = tmp_path / "tool"
    dest.write_bytes(b"old")
    dest.chmod(0o750)
    host = albedo_visits.VisitHost("box", tmp_path, [])

    async def exercise(socket: Path) -> None:
        async with host.listen(socket):
            answer = await request(socket, b"new", op="write", path=str(dest), size=3)
            assert answer == {"ok": True}

    with tempfile.TemporaryDirectory(dir="/tmp") as directory:
        asyncio.run(exercise(Path(directory) / "host.sock"))
    assert dest.read_bytes() == b"new"
    assert dest.stat().st_mode & 0o777 == 0o750


async def check_identity(binary: str, home: Path) -> None:
    host, visitor, stranger = [home / name for name in ["host", "visitor", "stranger"]]
    host_id, visitor_id = await asyncio.gather(
        identity(binary, host), identity(binary, visitor)
    )
    attempts = 0

    def count(_reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        nonlocal attempts
        attempts += 1
        writer.close()

    bridge = home / "server.sock"
    async with (
        await asyncio.start_unix_server(count, bridge),
        helper(binary, "host", host, visitor_id, bridge) as address,
    ):
        denied = await asyncio.create_subprocess_exec(
            binary,
            "visit",
            str(stranger),
            host_id,
            address,
            str(home / "bad.sock"),
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        out, _ = await asyncio.wait_for(denied.communicate(), 10)
        assert denied.returncode != 0 and b"READY" not in out
        assert attempts == 0
        async with helper(
            binary, "visit", visitor, host_id, address, home / "good.sock"
        ):
            reader, writer = await asyncio.open_unix_connection(home / "good.sock")
            try:
                assert await asyncio.wait_for(reader.read(), 5) == b""
                assert attempts == 1
            finally:
                writer.close()


def test_rejected_peer_cannot_open_a_host_stream() -> None:
    binary = os.environ.get("ALBEDO_TEST_KERNEL_LINK")
    if not binary:
        pytest.skip("requires the opt-in iroh example")
    with tempfile.TemporaryDirectory(dir="/tmp") as directory:
        asyncio.run(check_identity(binary, Path(directory)))
