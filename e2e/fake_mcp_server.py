"""Minimal line-delimited JSON-RPC MCP server used by the MCP scenarios.

Run with no arguments it speaks over stdio. `--socket PATH` listens on that
unix socket instead and serves every connection the same way, one thread
each, until it is killed.
"""

import hashlib
import json
import os
import signal
import socket
import sys
import threading
import time
from collections.abc import Callable, Iterable
from pathlib import Path
from typing import Any, TextIO

TOOLS = [
    {
        "name": "echo",
        "description": "Echo one message back",
        "inputSchema": {
            "type": "object",
            "required": ["message"],
            "properties": {"message": {"type": "string"}},
        },
    }
]


# Optional test controls: `delay` holds the handshake for that many seconds,
# `hold` holds it while that file exists, `tools` replaces the catalogue, and
# `instructions` is sent as the initialize result's instructions, without
# changing the server's config.
# `mode` is "modern" for a 2026-07-28 server (server/discover, `_meta` on
# every request, no initialize), "silent" for an older server that ignores
# methods it does not know, or "deaf" for one that ignores stdin EOF and
# SIGTERM. Every method received is appended to `seen`, and the server's pid
# is written to `pid`.
# `channel` makes it a Claude Code channel server: it declares
# capabilities.experimental["claude/channel"], and every connection pushes
# one notifications/claude/channel for each `push-*` file that appears, with
# the file's JSON as its params.
# `subscribe` declares resource subscriptions: resources/subscribe and
# resources/unsubscribe answer empty, and every connection sends one
# notifications/resources/updated for each `update-*` file that appears,
# naming the URI the file holds.
# `skills` serves Agent Skills (SEP-2640): a JSON object of file URI to text.
# Each `.../SKILL.md` key is a skill whose files are every key under its
# directory, listed with their sha256 digest and size. `skills-served`, the
# same shape, replaces what resources/read returns for those URIs, so a test
# can serve a file that no longer matches its listing.
# A tools/call whose message is "endless" reports progress every 200 ms under
# its `progressToken` until the client cancels it; "progress N S" reports N
# steps S seconds apart, then echoes.
CONTROL = Path(os.environ.get("FAKE_MCP_CONTROL") or "/nonexistent")
MODERN = "2026-07-28"


REVISIONS = {"2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"}
STRICT = os.environ.get("FAKE_MCP_STRICT") == "1"
REFUSE = os.environ.get("FAKE_MCP_REFUSE_INITIALIZE") == "1"
RECORD = os.environ.get("FAKE_MCP_RECORD")
if os.environ.get("FAKE_MCP_PIDFILE"):
    Path(os.environ["FAKE_MCP_PIDFILE"]).write_text(str(os.getpid()), encoding="utf-8")


def control(name: str) -> str | None:
    path = CONTROL / name
    return path.read_text(encoding="utf-8") if path.exists() else None


MODE = control("mode")
if MODE == "deaf":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
if CONTROL.exists():
    (CONTROL / "pid").write_text(str(os.getpid()), encoding="utf-8")


def record(method: Any) -> None:
    if CONTROL.exists():
        with (CONTROL / "seen").open("a", encoding="utf-8") as seen:
            seen.write(f"{method}\n")


def capabilities() -> dict[str, Any]:
    resources = control("resources")
    subscribe = control("subscribe") is not None
    skills = control("skills") is not None
    return {
        **({"tools": {}} if control("tools") != "[]" else {}),
        **(
            {"resources": {"subscribe": True} if subscribe else {}}
            if resources is not None or subscribe or skills
            else {}
        ),
        **({"extensions": {"io.modelcontextprotocol/skills": {}}} if skills else {}),
        **(
            {"experimental": {"claude/channel": {}}}
            if control("channel") is not None
            else {}
        ),
    }


def initialized(
    params: dict[str, Any],
) -> tuple[dict[str, Any] | None, dict[str, Any] | None]:
    """The answer to an initialize, under the opt-in modes above."""
    if REFUSE:
        return None, {"code": -32603, "message": "initialize refused"}
    if not STRICT:
        instructions = control("instructions")
        return {
            "protocolVersion": "2025-06-18",
            "capabilities": capabilities(),
            "serverInfo": {"name": "fake", "version": "1"},
            **({"instructions": instructions} if instructions else {}),
        }, None
    version = params.get("protocolVersion")
    if version not in REVISIONS:
        return None, {
            "code": -32602,
            "message": f"unsupported protocolVersion: {version!r}",
        }
    return {
        "protocolVersion": version,
        "capabilities": capabilities(),
        "serverInfo": {"name": "fake", "version": "1"},
    }, None


def pushes(write: Callable[[dict[str, Any]], None]) -> None:
    """Send each `push-*` control file once as a channel notification, and
    each `update-*` file once as a resource update."""
    sent = set()
    while True:
        for path in sorted([*CONTROL.glob("push-*"), *CONTROL.glob("update-*")]):
            if path.name in sent:
                continue
            sent.add(path.name)
            content = path.read_text(encoding="utf-8")
            write(
                {
                    "jsonrpc": "2.0",
                    "method": "notifications/claude/channel",
                    "params": json.loads(content),
                }
                if path.name.startswith("push-")
                else {
                    "jsonrpc": "2.0",
                    "method": "notifications/resources/updated",
                    "params": {"uri": content},
                }
            )
        time.sleep(0.1)  # noqa: AL030 -- fake server polls control directory


def _handle_initialize(message: dict[str, Any]) -> tuple[Any, Any]:
    delay = float(control("delay") or 0)
    time.sleep(delay)  # noqa: AL030 -- fake server simulates initialize delay
    while control("hold") is not None:
        time.sleep(0.05)  # noqa: AL030 -- fake server polls control hold file
    params = message.get("params") or {}
    if RECORD:
        with Path(RECORD).open("a", encoding="utf-8") as record_file:
            record_file.write(json.dumps(params) + chr(10))
    return initialized(params)


def _handle_tools_call(message: dict[str, Any]) -> tuple[Any, Any]:
    arguments = message["params"].get("arguments", {})
    if arguments.get("message") == "fail":
        return None, {"code": -32000, "message": "the tool exploded"}
    payload = {
        "echoed": arguments.get("message"),
        "secret": os.environ.get("FAKE_SECRET"),
        "literal": os.environ.get("FAKE_LITERAL"),
        "referenced": os.environ.get("FAKE_REFERRED"),
        **({"cwd": str(Path.cwd())} if os.environ.get("FAKE_REPORT_CWD") else {}),
        "ambient": os.environ.get("ALBEDO_MCP_AMBIENT"),
    }
    return {"content": [{"type": "text", "text": json.dumps(payload)}]}, None


def _handle_resources_read(message: dict[str, Any]) -> tuple[Any, Any]:
    uri = message["params"]["uri"]
    resources = json.loads(control("resources") or "{}")
    if uri in resources:
        return {"contents": [{"uri": uri, "text": resources[uri]}]}, None
    files = {
        **json.loads(control("skills") or "{}"),
        **json.loads(control("skills-served") or "{}"),
    }
    if uri in files:
        return {
            "contents": [{"uri": uri, "mimeType": "text/markdown", "text": files[uri]}]
        }, None
    return None, {"code": -32002, "message": "resource not found"}


def _frontmatter(text: str) -> dict[str, str]:
    """The `key: value` lines between a SKILL.md's opening `---` lines."""
    fields = {}
    for line in text.split("\n")[1:]:
        if line == "---":
            break
        key, _, value = line.partition(":")
        fields[key.strip()] = value.strip()
    return fields


def _skill_entries() -> list[dict[str, Any]]:
    files = json.loads(control("skills") or "{}")
    entries = []
    for uri, text in files.items():
        if not uri.endswith("/SKILL.md"):
            continue
        root = uri.removesuffix("SKILL.md")
        entries.append(
            {
                "uri": uri,
                "frontmatter": _frontmatter(text),
                "resources": [
                    {
                        "uri": other,
                        "digest": "sha256:"
                        + hashlib.sha256(content.encode()).hexdigest(),
                        "size": len(content.encode()),
                    }
                    for other, content in files.items()
                    if other.startswith(root)
                ],
            }
        )
    return entries


def _handle_skills(message: dict[str, Any]) -> tuple[Any, Any]:
    entries = _skill_entries()
    if message.get("method") == "skills/list":
        return {"resultType": "complete", "skills": entries}, None
    uri = (message.get("params") or {}).get("uri")
    for entry in entries:
        if entry["uri"] == uri:
            return {"resultType": "complete", "skill": entry}, None
    return None, {"code": -32602, "message": "unknown skill"}


def _handle_tools_list() -> tuple[Any, Any]:
    if "tools" not in capabilities():
        return None, {"code": -32601, "message": "method not found"}
    tools = control("tools")
    return {"tools": json.loads(tools) if tools else TOOLS}, None


def _handle_modern_preamble(
    method: Any, meta: dict[str, Any]
) -> tuple[Any, Any] | None:
    if method == "server/discover":
        return (
            {
                "resultType": "complete",
                "supportedVersions": [MODERN],
                "capabilities": capabilities(),
            },
            None,
        )
    if (
        meta.get("io.modelcontextprotocol/protocolVersion") != MODERN
        or "io.modelcontextprotocol/clientCapabilities" not in meta
    ):
        return None, {"code": -32602, "message": f"this server speaks {MODERN}"}
    return None


def _dispatch_request(message: dict[str, Any]) -> tuple[Any, Any] | None:
    method = message.get("method")
    meta = (message.get("params") or {}).get("_meta") or {}
    if MODE == "modern":
        modern_outcome = _handle_modern_preamble(method, meta)
        if modern_outcome is not None:
            return modern_outcome
    if MODE == "silent" and method not in ("initialize", "tools/list", "tools/call"):
        return None
    if method in ("skills/list", "skills/get") and control("skills") is None:
        return None, {"code": -32601, "message": "method not found"}
    handler = HANDLERS.get(method)
    if handler is not None:
        return handler(message)
    if method in ("ping", "resources/subscribe", "resources/unsubscribe"):
        return {}, None
    return None, {"code": -32601, "message": "method not found"}


HANDLERS: dict[Any, Callable[[dict[str, Any]], tuple[Any, Any]]] = {
    "initialize": _handle_initialize,
    "resources/list": lambda _: ({"resources": []}, None),
    "resources/templates/list": lambda _: ({"resourceTemplates": []}, None),
    "resources/read": _handle_resources_read,
    "skills/list": _handle_skills,
    "skills/get": _handle_skills,
    "tools/list": lambda _: _handle_tools_list(),
    "tools/call": _handle_tools_call,
}


def progressing(
    pattern: list[str],
    token: Any,
    stopped: threading.Event,
    write: Callable[[dict[str, Any]], None],
    done: Callable[[], None],
) -> None:
    """Report one call's progress as its `pattern` asks, then call `done`,
    unless the call is cancelled first."""
    steps, gap = (int(pattern[1]), float(pattern[2])) if len(pattern) == 3 else (0, 0.2)
    step = 0
    while not stopped.wait(gap):
        step += 1
        if steps and step > steps:
            done()
            return
        params: dict[str, Any] = {"progressToken": token, "progress": step}
        if steps:
            params.update(total=steps, message=f"step {step} of {steps}")
        write({"jsonrpc": "2.0", "method": "notifications/progress", "params": params})


class Progressing:
    """One connection's tools/calls that report progress, by request id."""

    def __init__(
        self,
        write: Callable[[dict[str, Any]], None],
        reply: Callable[[Any, Any], None],
    ) -> None:
        self.write = write
        self.reply = reply
        self.running: dict[Any, threading.Event] = {}

    def start(self, message: dict[str, Any]) -> bool:
        """Report a tools/call's progress in a thread of its own when its
        message asks for it, then answer it; False for any other request."""
        if message.get("method") != "tools/call":
            return False
        params = message["params"]
        pattern = str(params.get("arguments", {}).get("message")).split()
        if pattern[:1] not in (["endless"], ["progress"]):
            return False
        id = message["id"]
        self.running[id] = threading.Event()
        token = (params.get("_meta") or {}).get("progressToken")
        threading.Thread(
            target=progressing,
            args=(pattern, token, self.running[id], self.write, lambda: self.done(id)),
            daemon=True,
        ).start()
        return True

    def done(self, id: Any) -> None:
        self.reply(id, {"content": [{"type": "text", "text": "done"}]})

    def stop(self, message: dict[str, Any]) -> None:
        """Stop the call a `notifications/cancelled` names, if it still runs."""
        stopped = self.running.pop((message.get("params") or {}).get("requestId"), None)
        if stopped is not None:
            stopped.set()


def serve(lines: Iterable[str], out: TextIO) -> None:
    """Answer one connection's requests, read from `lines` and written to `out`."""
    lock = threading.Lock()

    def write(body: dict[str, Any]) -> None:
        with lock:
            out.write(json.dumps(body) + chr(10))
            out.flush()

    def reply(id: Any, result: Any = None, error: Any = None) -> None:
        body = {"jsonrpc": "2.0", "id": id}
        body["error" if error else "result"] = error or result
        write(body)

    running = Progressing(write, reply)
    if control("channel") is not None or control("subscribe") is not None:
        threading.Thread(target=pushes, args=(write,), daemon=True).start()
    for line in lines:
        message = json.loads(line) if line.strip() else {}
        method, id = message.get("method"), message.get("id")
        record(method)
        if method == "notifications/cancelled":
            running.stop(message)
        if id is None or running.start(message):
            continue
        outcome = _dispatch_request(message)
        if outcome is not None:
            result, error = outcome
            reply(id, result, error=error)


def listen(path: str) -> None:
    """Serve every connection to the unix socket at `path`."""
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(path)
    server.listen()
    while True:
        connection, _ = server.accept()
        stream = connection.makefile("rw", encoding="utf-8")
        threading.Thread(target=serve, args=(stream, stream), daemon=True).start()


if sys.argv[1:2] == ["--socket"]:
    listen(sys.argv[2])
serve(sys.stdin, sys.stdout)

if os.environ.get("FAKE_MCP_CLOSED"):
    Path(os.environ["FAKE_MCP_CLOSED"]).write_text("closed", encoding="utf-8")
if MODE == "deaf":
    threading.Event().wait()
