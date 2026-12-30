"""Lost replies and duplicated kernel writes need both ends of a live byte pipe."""

import asyncio
import socket
from pathlib import Path
from typing import override

import pytest

from albedo_visits import VisitHost
from mesh import reattach
from mesh.reattach import Visits
from mesh.wire import Message, Stream, receive, send

HEADER = b'{"version":1,"op":"kernel"}\n'
HOST = "a" * 64
CLIENT = "b" * 64


async def pair() -> tuple[Stream, Stream]:
    left, right = socket.socketpair()
    first = await asyncio.open_unix_connection(sock=left)
    return first, await asyncio.open_unix_connection(sock=right)


def test_only_the_visiting_peer_can_promote_its_kernel(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("ALBEDO_HOME", str(tmp_path))
    host = VisitHost("box", tmp_path, ["run", "remote"])
    header = {"version": 1, "bundle": host.bundle}
    directory = tmp_path / ".albedo-remote/run" / ("f" * 16)
    directory.mkdir(parents=True)

    async def run() -> None:
        (reader, writer), peer = await pair()
        host.accept(*peer, CLIENT)
        send(
            writer, {**header, "op": "kernel", "parent": "session", "modules": ["run"]}
        )
        visit = await receive(reader)
        body = {
            "visit": visit["visit"],
            "parent": "session",
            "cwd": visit["cwd"],
            "modules": ["remote", "run"],
            "run_dir": str(directory),
            "token": "example",
        }

        async def promote(identity: str, **changes: object) -> object:
            (reply, request), incoming = await pair()
            host.accept(*incoming, identity)
            action = {**header, "op": "session", "action": "promote"}
            send(request, {**action, "body": {**body, **changes}})
            response = await receive(reply)
            request.close()
            return response["error"]

        try:
            mismatch = "visit does not match child session"
            assert await promote(HOST) == mismatch
            assert await promote(CLIENT, parent="other") == mismatch
            assert await promote(CLIENT, cwd="/") == mismatch
            assert await promote(CLIENT, modules=["remote"]) == mismatch
            assert await promote(CLIENT) == "visiting kernel busy"
        finally:
            writer.close()
            await host.stop()

    asyncio.run(run())


class Kernels(VisitHost):
    def __init__(self) -> None:
        self.opened: asyncio.Queue[Stream] = asyncio.Queue()

    @override
    def accept(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        identity: str = "",
    ) -> None:
        assert identity == CLIENT
        self.opened.put_nowait((reader, writer))


@pytest.mark.parametrize("close_client", [True, False])
def test_lost_receipt_and_lost_response_resume_one_kernel(close_client: bool) -> None:
    async def run() -> None:
        kernels = Kernels()
        host = Visits(kernels)
        visitor = Visits(kernels)
        client, local = await pair()
        outgoing, upstream = await pair()
        downstream, incoming = await pair()
        attempts = 0

        async def dial(service: str) -> Stream:
            nonlocal attempts
            assert service == "reattach"
            attempts += 1
            if attempts == 1:
                return outgoing
            if attempts == 2:
                raise ValueError("unreachable")
            link, peer = await pair()
            tasks.create_task(host.incoming(CLIENT, peer))
            return link

        async with asyncio.timeout(15), asyncio.TaskGroup() as tasks:
            first = tasks.create_task(host.incoming(CLIENT, incoming))
            tasks.create_task(visitor.connect(HOST, local, dial))
            client[1].write(HEADER)
            downstream[1].write(await upstream[0].readline())
            upstream[1].write(await downstream[0].readline())
            kernel = await kernels.opened.get()
            downstream[1].write(await upstream[0].readuntil(HEADER))
            assert await kernel[0].readline() == HEADER
            kernel[1].write(b"ready!")
            # Lose every byte in this direction since the handshake.
            await downstream[0].readuntil(b"ready!")
            downstream[1].close()
            await first
            upstream[1].close()
            assert await client[0].readexactly(6) == b"ready!"
            data = bytes(range(256)) * 5000
            client[1].write(data)
            kernel[1].write(data)
            received = await asyncio.gather(
                *(stream[0].readexactly(len(data)) for stream in (client, kernel))
            )
            assert received == [data, data]
            closing, other = (client, kernel) if close_client else (kernel, client)
            closing[1].close()
            assert await other[0].read() == b""
            other[1].close()
        assert kernels.opened.empty()
        assert not host.slots

    asyncio.run(run())


@pytest.mark.parametrize("cleanup", ["revoke", "expire", "stop"])
def test_detached_visit_requires_same_identity_and_ends(
    cleanup: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    async def run() -> None:
        kernels = Kernels()
        host = Visits(kernels)

        async def open_link(
            identity: str, handle: object
        ) -> tuple[Stream, asyncio.Task[None], Message]:
            client, incoming = await pair()
            task = tasks.create_task(host.incoming(identity, incoming))
            send(client[1], {"id": CLIENT, "handle": handle, "received": 0})
            return client, task, await receive(client[0])

        async with asyncio.timeout(15), asyncio.TaskGroup() as tasks:
            client, first, response = await open_link(CLIENT, None)
            handle = response["handle"]
            kernel = await kernels.opened.get()
            duplicate, _, refusal = await open_link(CLIENT, handle)
            assert refusal["ok"] is False and refusal["busy"] is True
            duplicate[1].close()
            if cleanup == "expire":
                monkeypatch.setattr(reattach, "GRACE", 0)
            client[1].close()
            await first
            if cleanup != "expire":
                stranger, _, refusal = await open_link(HOST, handle)
                assert refusal["ok"] is False and not refusal["busy"]
                stranger[1].close()
            if cleanup == "revoke":
                host.revoke(CLIENT)
            elif cleanup == "stop":
                await host.stop()
            assert await kernel[0].read() == b""
            kernel[1].close()
            retry, _, refusal = await open_link(CLIENT, handle)
            assert refusal["ok"] is False
            retry[1].close()
        assert kernels.opened.empty()

    asyncio.run(run())


def test_file_is_raw_and_revocation_closes_both_sockets() -> None:
    async def run() -> None:
        visitor = Visits(Kernels())
        client, local = await pair()
        link, peer = await pair()

        async def dial(service: str) -> Stream:
            assert service == "kernel"
            return link

        async with asyncio.timeout(15), asyncio.TaskGroup() as tasks:
            tasks.create_task(visitor.connect(HOST, local, dial))
            upload = b'{"version":1,"op":"write","size":3}\nabc'
            client[1].write(upload)
            assert await peer[0].readexactly(len(upload)) == upload
            visitor.revoke(HOST)
            for reader, writer in (client, peer):
                assert await reader.read() == b""
                writer.close()

    asyncio.run(run())


@pytest.mark.parametrize("failure", ["forgot", "switched", "skipped"])
def test_uncertain_kernel_write_never_restarts(failure: str) -> None:
    async def run() -> None:
        visitor = Visits(Kernels())
        client, local = await pair()
        links: asyncio.Queue[Stream] = asyncio.Queue()
        handle = "c" * 64

        async def dial(service: str) -> Stream:
            link, peer = await pair()
            links.put_nowait(peer)
            return link

        async with asyncio.timeout(15):
            task = asyncio.create_task(visitor.connect(HOST, local, dial))
            client[1].write(HEADER)
            reader, writer = await links.get()
            assert (await receive(reader))["handle"] is None
            send(writer, {"ok": True, "handle": handle, "received": 0})
            await reader.readuntil(HEADER)
            writer.close()
            reader, writer = await links.get()
            assert (await receive(reader))["handle"] == handle
            send(
                writer,
                {
                    "ok": failure != "forgot",
                    "handle": "d" * 64 if failure == "switched" else handle,
                    "received": len(HEADER) + int(failure == "skipped"),
                },
            )
            with pytest.raises(ValueError):
                await task
            assert await reader.read() == b""
            assert await client[0].read() == b""
            writer.close()
            client[1].close()
            assert links.empty()

    asyncio.run(run())
