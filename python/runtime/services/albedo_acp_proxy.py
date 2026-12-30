"""Relay one ACP conversation. Only the daemon can supply a local MCP address."""

import asyncio
import http.client
import json
import re
import sys
import threading
import urllib.parse
from concurrent.futures import Future
from contextlib import closing
from typing import override

import albedo_proxy
import albedo_ws

LIMIT = 64 * 1024 * 1024
MAX_PENDING = 16


class TextSocket(albedo_ws.SimpleWebSocketClient):
    # recv_bytes loses the opcode
    @override
    async def _read_frame_header(self) -> tuple[bool, int, bool, int]:
        header = await super()._read_frame_header()
        final, opcode, _, _ = header
        if not final or opcode in (albedo_ws.BINARY, albedo_ws.CONTINUATION):
            raise ValueError("expected a single text frame")
        return header


def endpoint(base: str) -> str:
    if not re.fullmatch(r"[!-~]+", base):
        raise ValueError("invalid proxy address")
    url = urllib.parse.urlsplit(base)
    if (
        not re.fullmatch(
            r"(?:[a-zA-Z0-9._-]+|\[[a-fA-F0-9:]+\])(?::[0-9]+)?", url.netloc
        )
        or url.port == 0
        or not re.fullmatch(r"[/a-zA-Z0-9._~-]*", url.path)
        or "?" in base
        or "#" in base
    ):
        raise ValueError("invalid proxy address")
    if url.scheme not in ("http", "https"):
        raise ValueError("expected an http or https proxy address")
    scheme = {"http": "ws", "https": "wss"}[url.scheme]
    return f"{scheme}://{url.netloc}{url.path.rstrip('/')}/acp"


def reject_constant(_value: str) -> None:
    raise ValueError("invalid number in an ACP message")


def message(raw: bytes) -> dict[str, object]:
    value = json.loads(raw.decode(), parse_constant=reject_constant)
    if not isinstance(value, dict):
        raise TypeError("expected a JSON object from the ACP relay")
    return value


def encode(value: dict[str, object]) -> str:
    text = json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
    if len(text.encode()) > LIMIT:
        raise ValueError("ACP message exceeds 64 MiB")
    return text


def session(
    params: dict[str, object], previous: urllib.parse.SplitResult | None = None
) -> urllib.parse.SplitResult | None:
    params.pop("cwd", None)
    servers = params.setdefault("mcpServers", [])
    if servers == []:
        return previous
    match servers:
        case [{"url": str(url)}] if re.fullmatch(
            r"http://127\.0\.0\.1:[1-9][0-9]{0,4}/mcp/[0-9a-f]{32}", url
        ):
            target = urllib.parse.urlsplit(url)
            if target.port is None or (previous and target != previous):
                raise ValueError("local MCP address changed during the session")
            params["mcpServers"] = [True]
            return target
    raise ValueError("expected the local MCP callback address")


def post(target: urllib.parse.SplitResult, body: str) -> str:
    data = body.encode()
    if len(data) > 8 * 1024 * 1024:  # http_agent_mcp.body_limit
        raise ValueError("MCP callback exceeds 8 MiB")
    message(data)
    conn = http.client.HTTPConnection("127.0.0.1", target.port, timeout=3600)
    with closing(conn):
        conn.request("POST", target.path, data, {"Content-Type": "application/json"})
        with conn.getresponse() as response:
            if response.status == 202:
                return ""
            if response.status != 200:
                raise ValueError(f"local MCP returned HTTP {response.status}")
            raw = response.read(LIMIT + 1)
            if len(raw) > LIMIT:
                raise ValueError("MCP response exceeds 64 MiB")
            message(raw)
            return raw.decode()


async def callback(
    ws: albedo_ws.SimpleWebSocketClient,
    target: urllib.parse.SplitResult,
    request: int,
    body: str,
) -> None:
    reply = Future[str]()

    def worker() -> None:
        if not reply.set_running_or_notify_cancel():
            return
        try:
            reply.set_result(post(target, body))
        except Exception as error:  # noqa: BLE001 -- pass worker failures to the task
            reply.set_exception(error)

    # a stuck tool call must not keep the helper alive after stdin closes
    threading.Thread(target=worker, daemon=True).start()
    result = await asyncio.wrap_future(reply)
    await ws.send(encode({"mcp": request, "body": result}))


def received(raw: bytes) -> dict[str, object]:
    frame = message(raw)
    match frame:
        case {"relay_error": str(reason)}:
            raise ValueError(reason)
    return frame


class InputClosed(Exception):
    pass


async def relay(
    ws: albedo_ws.SimpleWebSocketClient,
    stdin: asyncio.StreamReader,
    stdout: asyncio.StreamWriter,
) -> None:
    target = None
    pending = set()

    async def upstream() -> None:
        nonlocal target
        while line := await stdin.readline():
            frame = message(line)
            if frame.get("method") in ("session/new", "session/resume"):
                params = frame["params"]
                if not isinstance(params, dict):
                    raise ValueError("invalid ACP session parameters")
                target = session(params, target)
            await ws.send(encode(frame))
        raise InputClosed

    async with asyncio.TaskGroup() as tasks:
        tasks.create_task(upstream())
        while True:
            frame = received(await ws.recv_bytes())
            if "mcp" not in frame:
                stdout.write(encode(frame).encode() + b"\n")
                await stdout.drain()
                continue
            request, body = frame["mcp"], frame["body"]
            if (
                not target
                or type(request) is not int
                or not isinstance(body, str)
                or len(frame) != 2
                or len(pending) >= MAX_PENDING
            ):
                raise ValueError("invalid or unexpected MCP callback")
            task = tasks.create_task(callback(ws, target, request, body))
            pending.add(task)
            task.add_done_callback(pending.discard)


def detail(error: BaseException, key: object) -> str:
    while isinstance(error, BaseExceptionGroup):
        error = error.exceptions[0]
    if isinstance(error, asyncio.IncompleteReadError):
        reason = "connection closed during a WebSocket frame"
    elif isinstance(error, albedo_ws.ConnectionClosed):
        reason = str(error)
    elif isinstance(error, KeyError):
        reason = f"missing proxy field {error}"
    elif isinstance(error, TimeoutError):
        reason = "connection timed out"
    elif isinstance(error, (OSError, ValueError, TypeError)):
        reason = str(error) or type(error).__name__
    else:
        reason = type(error).__name__
    if isinstance(key, str) and key:
        reason = reason.replace(key, "[redacted]")
    return " ".join(reason.split())[:4096]


async def connect(
    stdin: asyncio.StreamReader, stdout: asyncio.StreamWriter, config: dict[str, object]
) -> None:
    base, key = config["baseUrl"], config["key"]
    if not isinstance(base, str) or not isinstance(key, str):
        raise TypeError("invalid proxy settings")
    if not re.fullmatch(r"[!-~]+", key):
        raise ValueError("invalid proxy key")
    ws = await TextSocket.connect(
        endpoint(base),
        proxy=albedo_proxy.Route.parse(config["route"]),
        headers={"Authorization": f"Bearer {key}"},
        max_message_bytes=LIMIT,
    )
    try:
        hello = {k: config[k] for k in ("profile", "flavor", "instructions")}
        await ws.send(encode(hello))
        await relay(ws, stdin, stdout)
    finally:
        await ws.close()


async def main() -> None:
    loop = asyncio.get_running_loop()
    stdin = asyncio.StreamReader(limit=LIMIT)
    transport, _ = await loop.connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(stdin), sys.stdin.buffer
    )
    with closing(transport):
        out, protocol = await loop.connect_write_pipe(
            asyncio.streams.FlowControlMixin, sys.stdout.buffer
        )
        stdout = asyncio.StreamWriter(out, protocol, None, loop)
        config: dict[str, object] = {}
        try:
            if not (line := await stdin.readline()):
                return
            config = message(line)
            await connect(stdin, stdout, config)
        except* InputClosed:
            pass
        except* Exception as errors:  # noqa: BLE001 -- one failure frame for the daemon
            reason = detail(errors, config.get("key"))
            stdout.write(encode({"relay_error": reason}).encode() + b"\n")
            await stdout.drain()
            sys.exit(1)
        finally:
            stdout.close()


if __name__ == "__main__":
    asyncio.run(main())
