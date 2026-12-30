"""A scripted relay peer can see exactly what leaves the daemon."""

import asyncio
import json
import sys
from contextlib import closing

import pytest

import albedo_acp_proxy as proxy
from ws_support import handshake, read_frame, server_frame


def test_only_the_daemon_callback_route_is_accepted() -> None:
    base = "http://127.0.0.1:8765/mcp/" + "a" * 32
    for invalid in (
        base.replace("127.0.0.1", "localhost"),
        base.replace("8765", "65536"),
        base + "?redirect",
        base + "\n",
        base[:-1],
    ):
        with pytest.raises(ValueError):
            proxy.session({"mcpServers": [{"url": invalid}]})


async def conversation(ending: str) -> None:
    close_stdin = ending == "stdin"
    connections = asyncio.Queue[tuple[asyncio.StreamReader, asyncio.StreamWriter]]()

    def accept(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        connections.put_nowait((reader, writer))

    async with (
        asyncio.timeout(10),
        await asyncio.start_server(accept, "127.0.0.1", 0) as server,
    ):
        base = f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}"
        helper = await asyncio.create_subprocess_exec(
            sys.executable,
            proxy.__file__,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        assert helper.stdin and helper.stdout and helper.stderr
        try:
            hello = {"profile": "agy", "flavor": "antigravity", "instructions": "abc"}
            target = "http://example.invalid:1234" if close_stdin else base
            route = {"url": base} if close_stdin else None
            config = dict(hello, baseUrl=target + "/v1", key="test", route=route)
            helper.stdin.write(json.dumps(config).encode() + b"\n")
            reader, writer = await connections.get()
            with closing(writer):
                if close_stdin:
                    assert (await reader.readline()).startswith(
                        b"CONNECT example.invalid:1234 "
                    )
                    await reader.readuntil(b"\r\n\r\n")
                    writer.write(b"HTTP/1.1 200 OK\r\n\r\n")
                assert await reader.readline() == b"GET /v1/acp HTTP/1.1\r\n"
                headers = await handshake(reader, writer)
                assert headers["authorization"] == "Bearer test"
                opcode, data = await read_frame(reader)
                assert opcode == 1 and json.loads(data) == hello
                path = "/mcp/" + "a" * 32
                params = {"cwd": "/private", "mcpServers": [{"url": base + path}]}
                frame = {"method": "session/new", "params": params}
                helper.stdin.write(json.dumps(frame).encode() + b"\n")
                _, data = await read_frame(reader)
                assert json.loads(data) == dict(frame, params={"mcpServers": [True]})
                params["mcpServers"] = []
                helper.stdin.write(json.dumps(frame).encode() + b"\n")
                _, data = await read_frame(reader)
                assert json.loads(data) == dict(frame, params={"mcpServers": []})
                writer.write(server_frame(1, b'{"mcp":1,"body":"{}"}'))
                request, stalled = await connections.get()
                with closing(stalled):
                    assert (
                        await request.readline() == f"POST {path} HTTP/1.1\r\n".encode()
                    )
                    writer.write(server_frame(1, b'{"mcp":2,"body":"{}"}'))
                    request, response = await connections.get()
                    with closing(response):
                        await request.readuntil(b"\r\n\r\n")
                        assert await request.readexactly(2) == b"{}"
                        response.write(b"HTTP/1.1 202 Accepted\r\n\r\n")
                        _, data = await read_frame(reader)
                        assert json.loads(data) == {"mcp": 2, "body": ""}
                    writer.write(server_frame(1, b'{\n"result": "a\\nb"}'))
                    assert json.loads(await helper.stdout.readline()) == {
                        "result": "a\nb"
                    }
                    if close_stdin:
                        helper.stdin.close()
                        assert await helper.wait() == 0
                    elif ending == "refused":
                        writer.write(server_frame(1, b'{"relay_error":"not shared"}'))
                        writer.write(server_frame(8, b"\x03\xe8"))
                        await helper.wait()
                        assert json.loads(await helper.stdout.read()) == {
                            "relay_error": "not shared"
                        }
                    else:
                        writer.close()
                        assert await helper.wait() != 0
                        frame = json.loads(await helper.stdout.readline())
                        detail = frame["relay_error"]
                        assert "1006" in detail and "abruptly" in detail
                    assert await helper.stderr.read() == b""
        finally:
            if helper.returncode is None:
                helper.kill()
                await helper.wait()


@pytest.mark.parametrize("ending", ["stdin", "refused", "abrupt"])
def test_private_session_with_concurrent_callbacks(ending: str) -> None:
    asyncio.run(conversation(ending))


async def rejected_upgrade(chunked: bool) -> None:
    async def reject(
        reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        with closing(writer):
            await reader.readuntil(b"\r\n\r\n")
            body = b'{"error":{"message":"profile unavailable for sample-key"}}'
            writer.write(b"HTTP/1.1 403 Forbidden\r\nSet-Cookie: private\r\n")
            if chunked:
                writer.write(b"Transfer-Encoding: chunked\r\n\r\n")
                for part in (body[:26], body[26:]):
                    writer.write(f"{len(part):x}\r\n".encode() + part + b"\r\n")
                writer.write(b"0\r\n\r\n")
            else:
                writer.write(f"Content-Length: {len(body)}\r\n\r\n".encode())
                writer.write(body)

    async with (
        asyncio.timeout(10),
        await asyncio.start_server(reject, "127.0.0.1", 0) as server,
    ):
        base = f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}"
        helper = await asyncio.create_subprocess_exec(
            sys.executable,
            proxy.__file__,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        config = {"baseUrl": base, "key": "sample-key", "route": None}
        out, err = await helper.communicate(json.dumps(config).encode() + b"\n")
        assert helper.returncode != 0 and not err
        reason = json.loads(out)["relay_error"]
        assert "403 Forbidden" in reason and "profile unavailable" in reason
        assert "private" not in reason and "sample-key" not in reason


@pytest.mark.parametrize("chunked", [True, False])
def test_refusal_omits_headers_and_key(chunked: bool) -> None:
    asyncio.run(rejected_upgrade(chunked))
