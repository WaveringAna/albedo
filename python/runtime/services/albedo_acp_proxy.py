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
            raise ValueError
        return header


def endpoint(base: str) -> str:
    if not re.fullmatch(r"[!-~]+", base):
        raise ValueError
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
        raise ValueError
    scheme = {"http": "ws", "https": "wss"}[url.scheme]
    return f"{scheme}://{url.netloc}{url.path.rstrip('/')}/acp"


def reject_constant(_value: str) -> None:
    raise ValueError


def message(raw: bytes) -> dict[str, object]:
    value = json.loads(raw.decode(), parse_constant=reject_constant)
    if not isinstance(value, dict):
        raise TypeError
    return value


def encode(value: dict[str, object]) -> str:
    text = json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
    if len(text.encode()) > LIMIT:
        raise ValueError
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
                raise ValueError
            params["mcpServers"] = [True]
            return target
    raise ValueError


def post(target: urllib.parse.SplitResult, body: str) -> str:
    data = body.encode()
    if len(data) > 8 * 1024 * 1024:  # http_agent_mcp.body_limit
        raise ValueError
    message(data)
    conn = http.client.HTTPConnection("127.0.0.1", target.port, timeout=3600)
    with closing(conn):
        conn.request("POST", target.path, data, {"Content-Type": "application/json"})
        with conn.getresponse() as response:
            if response.status == 202:
                return ""
            if response.status != 200:
                raise ValueError
            raw = response.read(LIMIT + 1)
            if len(raw) > LIMIT:
                raise ValueError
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
                    raise ValueError
                target = session(params, target)
            await ws.send(encode(frame))
        raise EOFError

    async with asyncio.TaskGroup() as tasks:
        tasks.create_task(upstream())
        while True:
            frame = message(await ws.recv_bytes())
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
                raise ValueError
            task = tasks.create_task(callback(ws, target, request, body))
            pending.add(task)
            task.add_done_callback(pending.discard)


async def main() -> None:
    loop = asyncio.get_running_loop()
    stdin = asyncio.StreamReader(limit=LIMIT)
    transport, _ = await loop.connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(stdin), sys.stdin.buffer
    )
    with closing(transport):
        config = message(await stdin.readline())
        base, key = config["baseUrl"], config["key"]
        if not isinstance(base, str) or not isinstance(key, str):
            raise TypeError
        if not re.fullmatch(r"[!-~]+", key):
            raise ValueError
        out, protocol = await loop.connect_write_pipe(
            asyncio.streams.FlowControlMixin, sys.stdout.buffer
        )
        stdout = asyncio.StreamWriter(out, protocol, None, loop)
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
            stdout.close()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except* EOFError:
        pass
    except* Exception:  # noqa: BLE001 -- errors may contain credentials
        sys.exit(1)
