"""The `albedo acp` adapter over real stdio pipes against a real daemon.

Two journeys only the assembled system has: mixed turns streamed over the
daemon's HTTP and event stream and replayed by session/load, including a load
by a second adapter while the first one's turn still runs; and an editor's MCP
server, which the daemon starts as a process, living as long as its session.
The adapter's protocol rules are cli/internal/acp's tests against a fake
daemon; the daemon's ownership, block, and overlay rules are
apps/albedo/test/albedo/assembly/acp. Session tests use private daemons because ACP
selects the global default provider.
"""

import base64
import contextlib
import http.server
import json
import os
import sys
import threading
from collections.abc import Callable, Sequence
from pathlib import Path
from types import TracebackType
from typing import Any, Self, override
from urllib.parse import quote

import pytest

from harness import (
    ROOT,
    Albedo,
    Provider,
    Reply,
    alive,
    latest_user,
    mcp_call,
    mcp_operations,
    python,
    release_fifo,
    stored_with,
    text,
    wait_until,
)
from scenario_support._imagegen_support import png
from scenario_support.acp_support import AcpClient, Exchange, answered

PROTOCOL = 1
# The literal env value an editor supplies for the overlay server. It must reach
# the server and never reach a file under ALBEDO_HOME or the daemon log.
SECRET = "acp-secret-value"
SERVER = ROOT / "e2e/fake_mcp_server.py"


def tool_names(request: dict[str, Any]) -> list[str | None]:
    return [
        tool.get("name") or tool.get("function", {}).get("name")
        for tool in request.get("tools", [])
    ]


def overlay_operation(request: dict[str, Any]) -> str:
    """The overlay server's first operation in the request's MCP context."""
    return next(name for name in mcp_operations(request) if name.startswith("overlay/"))


def user_messages(request: dict[str, Any]) -> str:
    """The user turns of a request as JSON, so a check can find each block's fields."""
    items = request.get("messages", request.get("input", []))
    return json.dumps([item for item in items if item.get("role") == "user"])


def chunks(updates: list[dict[str, Any]], kind: str) -> list[dict[str, Any]]:
    return [update for update in updates if update["sessionUpdate"] == kind]


def turn_updates(updates: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Exclude session snapshots that can arrive independently of turn output."""
    return [
        update
        for update in updates
        if update["sessionUpdate"]
        not in ("available_commands_update", "session_info_update", "plan")
    ]


def chunk_text(updates: list[dict[str, Any]], kind: str) -> str:
    return "".join(update["content"]["text"] for update in chunks(updates, kind))


def text_block(value: str) -> dict[str, str]:
    return {"type": "text", "text": value}


def link_block(uri: str, name: str) -> dict[str, str]:
    return {"type": "resource_link", "uri": uri, "name": name}


def position(client: AcpClient, message: dict[str, Any]) -> int:
    """Where a message object sits in the adapter's stdout, by identity."""
    return next(
        index for index, item in enumerate(client.messages()) if item is message
    )


def gate_code(started: Path, gate: Path) -> str:
    """A python cell that announces it started, then blocks until the gate is
    released."""
    return (
        "import pathlib\n"
        f"pathlib.Path({str(started)!r}).touch()\n"
        f"open({str(gate)!r}, 'rb').read(1)\n"
    )


def chat_event(delta: dict[str, Any], finish: str | None = None) -> dict[str, Any]:
    return {
        "id": "fixture",
        "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
    }


def tool_call(index: int, call_id: str, code: str) -> dict[str, Any]:
    return {
        "index": index,
        "id": call_id,
        "type": "function",
        "function": {
            "name": "python",
            "arguments": json.dumps({"code": code, "timeout_ms": 60000}),
        },
    }


def two_tool_calls(first: str, second: str) -> Reply:
    """One assistant message that makes two python tool calls at once."""
    events = [
        chat_event({"tool_calls": [tool_call(0, "call-a", first)]}),
        chat_event({"tool_calls": [tool_call(1, "call-b", second)]}),
        chat_event({}, "tool_calls"),
    ]
    return Reply("text", "", events=events)


def text_then_tool(value: str, code: str) -> Reply:
    """One assistant message that says ``value`` and then makes a python tool call."""
    events = [
        chat_event({"content": value}),
        chat_event({"tool_calls": [tool_call(0, "call-a", code)]}),
        chat_event({}, "tool_calls"),
    ]
    return Reply("text", "", events=events)


def wait_until_file(path: Path, timeout: float) -> str:
    """Read a file once it exists, for a server that writes it as it starts."""
    return wait_until(
        lambda: (
            path.exists() and path.stat().st_size and path.read_text(encoding="utf-8")
        ),
        timeout,
        f"{path} was not written",
    )


def heard(client: AcpClient, session: str) -> None:
    """Wait for the editor to be told, as agent text, that the `broken`
    server did not start."""
    client.wait_for(
        lambda: any(
            "MCP server 'broken' is unavailable"
            in update.get("content", {}).get("text", "")
            for update in client.updates(session)
            if update["sessionUpdate"] == "agent_message_chunk"
        ),
        timeout=15,
        message="the editor to hear that its server did not start",
    )


def overlay_server(root: Path) -> Path:
    """An absolute executable that records its cwd and env, then runs the fake MCP
    server."""
    record = root / "overlay-record.json"
    script = root / "overlay-server"
    script.write_text(
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "with open(%r, 'w') as file:\n"
        "    json.dump({'cwd': os.getcwd(), 'secret': os.environ.get('FAKE_SECRET'),\n"
        "               'ambient': os.environ.get('ALBEDO_MCP_AMBIENT')}, file)\n"
        "os.execv(sys.executable, [sys.executable, %r])\n" % (str(record), str(SERVER))
    )
    script.chmod(0o755)
    return script


class AcpCase:
    """Shared helpers: an adapter per scenario, and the JSON-RPC results it
    returns. A scenario's resources are released when its block ends."""

    app: Albedo

    def __init__(self) -> None:
        self.cleanup = contextlib.ExitStack()

    def __enter__(self) -> Self:
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.cleanup.__exit__(exc_type, exc, tb)

    def connect(self, env: dict[str, str] | None = None) -> AcpClient:
        client = AcpClient(self.app.daemon.env if env is None else env)
        self.cleanup.callback(client.kill)
        return client

    def initialize(self, client: AcpClient) -> dict[str, Any]:
        return self.result(
            client.request(
                "initialize", {"protocolVersion": PROTOCOL, "clientCapabilities": {}}
            )
        )

    def result(self, exchange: Exchange) -> dict[str, Any]:
        assert "error" not in exchange.response, exchange.response
        return exchange.response["result"]

    def expect_error(
        self,
        exchange: Exchange,
        code: int,
        reason: str | None = None,
        *,
        codes: Sequence[int] | None = None,
    ) -> dict[str, Any]:
        response = exchange.response
        assert "result" not in response, response
        assert response["error"]["code"] in (codes or (code,)), response
        if reason is not None:
            assert response["error"].get("data", {}).get("reason") == reason, response
        return response["error"]


class AcpSessionCase(AcpCase):
    """A daemon of its own, a scripted model, and a workspace for one scenario."""

    def __init__(self, prepare: Callable[[Albedo], Any] | None = None) -> None:
        super().__init__()
        self.prepare = prepare
        self.script: Callable[[dict[str, Any]], Reply] = lambda request: text("ok")

    @override
    def __enter__(self) -> Self:
        try:

            def dispatch(request: dict[str, Any]) -> Reply:
                return self.script(request)

            self.provider = self.cleanup.enter_context(Provider(dispatch))
            self.app = self.cleanup.enter_context(
                Albedo(self.provider, prepare=self.prepare)
            )
        except BaseException:
            self.cleanup.close()
            raise
        self.workspace = self.app.workspace
        return self

    def new_session(
        self,
        client: AcpClient,
        *,
        servers: Sequence[dict[str, Any]] = (),
        cwd: Path | str | None = None,
    ) -> str:
        result = self.result(
            client.request(
                "session/new",
                {"cwd": str(cwd or self.workspace), "mcpServers": list(servers)},
            )
        )
        return result["sessionId"]

    def send_prompt(
        self, client: AcpClient, session: str, *blocks: dict[str, Any]
    ) -> Any:
        return client.send(
            "session/prompt", {"sessionId": session, "prompt": list(blocks)}
        )

    def prompt(
        self, client: AcpClient, session: str, *blocks: dict[str, Any]
    ) -> Exchange:
        return client.response(self.send_prompt(client, session, *blocks), timeout=60)

    def stop_reason(self, exchange: Exchange) -> str:
        return self.result(exchange)["stopReason"]

    def snapshot(self, session: str) -> dict[str, Any]:
        with self.app.api(f"/sessions/{session}?tail=0") as response:
            return json.load(response)

    def acp_state(self, session: str) -> dict[str, Any]:
        return self.snapshot(session)["acp"]

    def wait_detached(self, session: str, timeout: float = 15) -> dict[str, Any]:
        return self.wait_for_state(session, "detached", timeout)

    def wait_for_state(
        self, session: str, attachment: str, timeout: float
    ) -> dict[str, Any]:
        last: list[dict[str, Any]] = []

        def attached() -> dict[str, Any] | None:
            state = self.acp_state(session)
            last[:] = [state]
            return state if state["attachment"] == attachment else None

        try:
            return wait_until(attached, timeout, f"expected {attachment}")
        except AssertionError:
            pytest.fail(
                f"attachment is {last[0] if last else None}, expected {attachment}"
            )

    def release(self, gate: Path) -> None:
        wait_until(lambda: release_fifo(gate), 30, "the gated tool to start")

    def overlay(self, client: AcpClient) -> tuple[str, Path]:
        closed = self.app.root / "overlay-closed"
        script = overlay_server(self.app.root)
        servers = [
            {
                "name": "overlay",
                "command": str(script),
                "args": [],
                "env": [
                    {"name": "FAKE_SECRET", "value": SECRET},
                    {"name": "FAKE_MCP_CLOSED", "value": str(closed)},
                    {
                        "name": "FAKE_MCP_PIDFILE",
                        "value": str(self.app.root / "overlay-pid"),
                    },
                ],
            }
        ]
        session = self.new_session(client, servers=servers)
        self.overlay_servers = servers
        return session, self.app.root / "overlay-record.json"

    def call_overlay_tool(self) -> None:
        self.script = lambda request: (
            mcp_call(overlay_operation(request), message="fail")
            if not answered(request)
            else text("done")
        )


def test_mixed_turns_stream_in_order_and_load_replays_them() -> None:
    with AcpTurns() as case:
        case.mixed_turns_stream_in_order_and_load_replays_them()


def test_overlay_server_lifetime_follows_the_session() -> None:
    with AcpMcp() as case:
        case.overlay_server_lifetime_follows_the_session()


class AcpTurns(AcpSessionCase):
    """J1: the updates of mixed turns, live and as session/load replays them."""

    def __init__(self) -> None:
        def prepare(app: Albedo) -> None:
            app.provider.catalog = {
                "data": [{"id": "fixture-model"}, {"id": "other-model"}]
            }
            app.providers = {
                name: {
                    "extension": "openai",
                    "baseUrl": app.provider.url,
                    "apiKey": "fixture-key",
                    "model": "fixture-model",
                    "protocol": "chat_completions",
                }
                for name in ("first", "second")
            }

        super().__init__(prepare)

    def scripted(self, *replies: Reply) -> int:
        """The next turn's model requests answer ``replies`` in order, the last
        repeating."""
        start = len(self.provider.requests)
        self.script = lambda request: replies[
            min(len(self.provider.requests) - start, len(replies)) - 1
        ]
        return start

    def turn(
        self, client: AcpClient, session: str, *blocks: dict[str, Any]
    ) -> tuple[Exchange, list[dict[str, Any]], list[dict[str, Any]]]:
        """Run one prompt; return its new updates and its final tool updates."""
        before = len(client.updates(session))
        response = self.prompt(client, session, *blocks)
        assert self.stop_reason(response) == "end_turn"
        new = client.updates(session)[before:]
        finals = [
            update
            for update in new
            if update["sessionUpdate"] == "tool_call_update"
            and update["status"] in ("completed", "failed")
        ]
        return response, new, finals

    def _start_remote_fixture_server(self) -> tuple[str, list[str]]:
        hits: list[str] = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                hits.append(self.path)
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"fetched")

            @override
            def log_message(self, *args: Any, **kwargs: Any) -> None:
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.cleanup.callback(server.server_close)
        self.cleanup.callback(server.shutdown)
        return f"http://127.0.0.1:{server.server_port}/fetch-me", hits

    def _run_tool_output_turns(
        self, client: AcpClient, session: str, live: list[dict[str, Any]]
    ) -> None:
        # Turns 3 to 5: a tool-only turn whose output is truncated, a write to a
        # binary file (no diff), and a failed tool whose result is a reference.
        programs = [
            "print(" + repr("x" * (300 * 1024)) + ")",
            "files.write('binary', 'text')",
            "raise ValueError('tool-failure' + 'x' * (300 * 1024))",
        ]
        for code in programs:
            self.scripted(python(code), text(""))
            _, updates, finals = self.turn(client, session, text_block("run"))
            assert len(finals) == 1, updates
            live += finals
            for update in updates:
                assert len(json.dumps(update, separators=(",", ":")).encode()) <= (
                    256 * 1024
                )
        truncated, binary, failed = live[-3:]
        assert "[albedo: tool output truncated to fit 256 KiB]" in json.dumps(truncated)
        assert not any(part["type"] == "diff" for part in binary["content"])
        assert any(
            Path(location["path"]).name == "binary" for location in binary["locations"]
        )
        assert failed["status"] == "failed"
        assert "tool-failure" in json.dumps(failed)
        failure = next(
            row
            for row in self.app.history(session)["items"]
            if row["kind"] == "tool" and row["tool"]["status"] == "failed"
        )
        assert any(
            part["kind"] == "reference" and part["reference"]["field"] == "result"
            for part in failure["content"]
        ), failure

    def _verify_model_selection_and_skills(
        self, loader: AcpClient, session: str, marker: str
    ) -> None:
        # The editor's model choice is the session's alone and survives
        # reattachment; an unknown choice is refused.
        selection = {
            "sessionId": session,
            "configId": "model",
            "value": "second/other-model",
        }
        self.expect_error(
            loader.request(
                "session/set_config_option", {**selection, "value": "missing/model"}
            ),
            -32602,
        )
        changed = self.result(loader.request("session/set_config_option", selection))
        assert changed["configOptions"][0]["currentValue"] == selection["value"]
        self.scripted(text("switched"))
        self.turn(loader, session, text_block("use the selected model"))
        assert self.provider.requests[-1]["model"] == "other-model"
        assert self.snapshot(session)["provider_profile"] == "second"
        untouched = self.new_session(loader)
        assert self.snapshot(untouched)["model"] == "fixture-model"
        for method in ("session/resume", "session/load"):
            reattached = self.result(
                loader.request(
                    method,
                    {
                        "sessionId": session,
                        "cwd": str(self.workspace),
                        "mcpServers": [],
                    },
                )
            )
            assert reattached["configOptions"][0]["currentValue"] == selection["value"]

        # A workspace skill is a slash command and a $mention; only the exact
        # command or an unquoted mention activates it.
        loader.wait_for(
            lambda: any(
                command["name"] == "skill:compact"
                for update in loader.updates(session)
                for command in update.get("availableCommands", [])
            ),
            timeout=15,
            message="the session skill",
        )
        for message, active in [
            ("/skill:compact\ncheck the prefix", True),
            ("/skill:compact-other", False),
            ("use $compact", True),
            ("use `$compact`", False),
        ]:
            before = len(self.provider.requests)
            self.turn(loader, session, text_block(message))
            submitted = latest_user(self.provider.requests[before]["request"])
            assert (marker in submitted) == active, message
            if active and message.startswith("/"):
                assert "check the prefix" in submitted

    def mixed_turns_stream_in_order_and_load_replays_them(self) -> None:
        (self.workspace / "notes.txt").write_text("disk text\n")
        (self.workspace / "binary").write_bytes(bytes([0, 255]))
        linked = self.workspace / "with space" / "a+b 100%20.txt"
        linked.parent.mkdir()
        linked.write_text("notes")
        link_uri = "file://" + quote(str(linked), safe="/+")
        remote_uri, hits = self._start_remote_fixture_server()

        marker = "ACP_SKILL_INSTRUCTIONS"
        skill = self.workspace / ".agents" / "skills" / "compact" / "SKILL.md"
        skill.parent.mkdir(parents=True)
        skill.write_text(f"---\nname: compact\ndescription: example\n---\n{marker}\n")

        # An editor that advertises fs callbacks gets no fs/* requests: the
        # file tools use the disk like any other session.
        client = self.connect()
        self.result(
            client.request(
                "initialize",
                {
                    "protocolVersion": PROTOCOL,
                    "clientCapabilities": {
                        "fs": {"readTextFile": True, "writeTextFile": True}
                    },
                },
            )
        )
        session = self.new_session(client)

        # Turn 1: every block kind; two concurrent tool calls; thinking and text.
        image = base64.b64encode(png(3, 2)).decode()
        blob = base64.b64encode(b"\x00\xffresource").decode()
        image_uri = "file:///no-such-acp-image.png"
        text_uri = "file:///no-such-acp-context.txt"
        blob_uri = "file:///no-such-acp-context.bin"
        start = self.scripted(
            two_tool_calls(
                "print(files.read('notes.txt'))",
                "files.write('created.txt', 'one\\n')",
            ),
            text("both", reasoning="weighing options"),
        )
        response, updates, live = self.turn(
            client,
            session,
            text_block("review"),
            {"type": "image", "mimeType": "image/png", "data": image, "uri": image_uri},
            {
                "type": "resource",
                "resource": {
                    "uri": text_uri,
                    "mimeType": "text/plain",
                    "text": "embedded-only text",
                    "_meta": {"editor": "value"},
                },
            },
            {
                "type": "resource",
                "resource": {
                    "uri": blob_uri,
                    "mimeType": "application/octet-stream",
                    "blob": blob,
                },
            },
            {**link_block(link_uri, linked.name), "description": "editor notes"},
            link_block(remote_uri, "fetch-me"),
            text_block("trailing question"),
        )
        # Nothing of the turn arrives after its response; the adapter writes in
        # order, so this answer comes after any late update.
        after = position(client, response.response) + 1
        self.result(client.request("session/list", {"cwd": str(self.workspace)}))
        late = [
            message["params"]["update"]
            for message in client.messages()[after:]
            if message.get("method") == "session/update"
        ]
        assert turn_updates(late) == []

        request = self.provider.requests[start]["request"]
        user = next(
            message for message in request["messages"] if message["role"] == "user"
        )
        assert {
            "type": "image_url",
            "image_url": {"url": "data:image/png;base64," + image},
        } in user["content"]
        sent = user_messages(request)
        for value in (
            "review",
            text_uri,
            "embedded-only text",
            blob_uri,
            blob,
            str(linked),
            link_uri,
            "editor notes",
            remote_uri,
            "trailing question",
        ):
            assert value in sent
        assert sent.index("embedded-only text") < sent.index(blob)
        assert sent.index(blob) < sent.index("trailing question")
        assert hits == []

        assert chunk_text(updates, "agent_thought_chunk") == "weighing options"
        assert chunk_text(updates, "agent_message_chunk") == "both"
        calls = [
            update
            for update in updates
            if update["sessionUpdate"] in ("tool_call", "tool_call_update")
        ]
        announced = [
            update["toolCallId"]
            for update in calls
            if update["sessionUpdate"] == "tool_call"
        ]
        assert len(set(announced)) == 2
        assert len(announced) == 2
        for call in set(announced):
            mine = [update for update in calls if update["toolCallId"] == call]
            assert mine[0]["sessionUpdate"] == "tool_call"
            assert mine[0]["name"] == "python"
        assert {update["toolCallId"] for update in live} == set(announced)
        assert {update["status"] for update in live} == {"completed"}
        assert "disk text" in json.dumps(live)
        assert (self.workspace / "created.txt").read_text() == "one\n"
        assert client.requests_from_adapter() == []

        # Turn 2: the same text before and after a tool call is two messages.
        self.scripted(
            text_then_tool("same", "files.edit('created.txt', 'one', 'two')"),
            text("same"),
        )
        _, updates, finals = self.turn(client, session, text_block("twice"))
        live += finals
        assert chunk_text(updates, "agent_message_chunk") == "samesame"
        message_ids = {
            update["messageId"] for update in chunks(updates, "agent_message_chunk")
        }
        assert len(message_ids) >= 2
        diffs = [
            (part["path"], part["oldText"], part["newText"])
            for update in live
            for part in update["content"]
            if part["type"] == "diff"
        ]
        created = str(self.workspace / "created.txt")
        assert (created, None, "one\n") in diffs
        assert (created, "one\n", "two\n") in diffs

        self._run_tool_output_turns(client, session, live)

        # Live comes from actor events and replay from durable history: they
        # must agree. User blocks replay their URIs, never their payloads.
        client.close()
        self.wait_detached(session)
        replay = self.connect()
        self.initialize(replay)
        self.result(
            replay.request(
                "session/load",
                {"sessionId": session, "cwd": str(self.workspace), "mcpServers": []},
            )
        )
        loaded = [
            update
            for update in replay.updates(session)
            if update["sessionUpdate"] == "tool_call_update"
            and update["status"] in ("completed", "failed")
        ]
        assert loaded == live
        replayed = chunk_text(replay.updates(session), "user_message_chunk")
        for value in ("review", image_uri, text_uri, blob_uri, "trailing question"):
            assert value in replayed
        for payload in (image, "embedded-only text", blob):
            assert payload not in replayed
        self.scripted(text("noted"))
        self.turn(replay, session, text_block("follow up"))
        follow_up = user_messages(self.provider.requests[-1]["request"])
        for payload in (image, "embedded-only text", blob):
            assert payload in follow_up

        # A load during a running turn replays history through its prompt,
        # then observes the rest of the turn live; a successor prompt sent
        # meanwhile waits for it.
        gate = self.workspace / "load-gate"
        started = self.workspace / "load-gate-started"
        os.mkfifo(gate)
        code = gate_code(started, gate)
        self.script = lambda request: (
            python(code)
            if request["messages"][-1].get("role") == "user"
            and latest_user(request) == "work"
            else text("after-load")
        )
        self.send_prompt(replay, session, text_block("work"))
        wait_until(started.exists, 30, "the gated tool to start")
        replay.close()
        self.wait_detached(session)
        loader = self.connect()
        self.initialize(loader)
        self.result(
            loader.request(
                "session/load",
                {"sessionId": session, "cwd": str(self.workspace), "mcpServers": []},
            )
        )
        assert chunk_text(loader.updates(session), "user_message_chunk").endswith(
            "follow upwork"
        )
        replayed_text = chunk_text(loader.updates(session), "agent_message_chunk")
        successor = self.send_prompt(loader, session, text_block("after load"))
        self.release(gate)
        assert self.stop_reason(loader.response(successor)) == "end_turn"
        assert chunk_text(loader.updates(session), "agent_message_chunk") == (
            replayed_text + "after-load" * 2
        )
        self._verify_model_selection_and_skills(loader, session, marker)


class AcpMcp(AcpSessionCase):
    """The per-session MCP overlay: what the server sees, and what is never stored."""

    def overlay_server_lifetime_follows_the_session(self) -> None:
        """J5: the overlay server runs in the workspace with the literal env and
        its tool reaches the model; a reattachment with the same servers keeps
        the same process; a reattachment that adds a server which cannot start
        is accepted, the other server still serves the model, and the editor
        is told which one is unavailable; forgetting the session ends the
        server. The secret is never stored."""
        self.call_overlay_tool()
        client = self.connect()
        self.initialize(client)
        session, record_path = self.overlay(client)
        record = json.loads(wait_until_file(record_path, 30))
        assert record["cwd"] == str(self.workspace)
        assert record["secret"] == SECRET
        assert record["ambient"] is None
        assert (
            self.stop_reason(
                self.prompt(client, session, text_block("use the overlay"))
            )
            == "end_turn"
        )
        request = self.provider.requests[0]["request"]
        assert tool_names(request) == ["python"]
        assert "overlay/echo" in mcp_operations(request)
        # The call reached the server, which answered with its error.
        # The daemon reports an MCP error to the model without the server's text.
        assert "MCP request failed" in json.dumps(self.provider.requests[1]["request"])
        pid = int(wait_until_file(self.app.root / "overlay-pid", 30))
        assert alive(pid)

        # The server's state lives in the session composition, not in the
        # attachment, so a reattachment with the same servers keeps it.
        client.close()
        self.wait_detached(session)
        second = self.connect()
        self.initialize(second)

        def resume(servers: Sequence[dict[str, Any]]) -> Exchange:
            return second.request(
                "session/resume",
                {
                    "sessionId": session,
                    "cwd": str(self.workspace),
                    "mcpServers": servers,
                },
            )

        self.result(resume(self.overlay_servers))
        assert alive(pid), "the overlay server ended on reattachment"
        assert (
            self.stop_reason(self.prompt(second, session, text_block("use it again")))
            == "end_turn"
        )
        assert int((self.app.root / "overlay-pid").read_text()) == pid

        # ACP session setup: "If a server fails to launch or connect, the
        # Agent SHOULD continue without that server and tell the user".
        broken = {
            **self.overlay_servers[0],
            "name": "broken",
            "command": "/nonexistent/editor-mcp",
        }
        self.result(resume([*self.overlay_servers, broken]))
        heard(second, session)
        before = len(self.provider.requests)
        assert (
            self.stop_reason(self.prompt(second, session, text_block("and again")))
            == "end_turn"
        )
        assert "overlay/echo" in mcp_operations(
            self.provider.requests[before]["request"]
        )
        # A new session's preparation warns at its first turn.
        self.script = lambda request: text("hello")
        fresh = self.new_session(second, servers=[broken])
        assert (
            self.stop_reason(self.prompt(second, fresh, text_block("hello")))
            == "end_turn"
        )
        heard(second, fresh)
        # Clients read why it did not open in the words the warning used.
        with self.app.api(f"/sessions/{fresh}?tail=0") as response:
            listed = json.load(response)["acp"]["mcp_servers"]
        assert listed == [
            {
                "name": "broken",
                "kind": "stdio",
                "origin": None,
                "auth": None,
                "availability": {
                    "state": "unavailable",
                    "kind": "unstartable",
                    "reason": "/nonexistent/editor-mcp is not a file",
                },
            }
        ]

        # The changed overlay restarted the overlay server.
        def running() -> int | None:
            current = int(wait_until_file(self.app.root / "overlay-pid", 30))
            return current if alive(current) else None

        pid = wait_until(running, 30, "the overlay server to run again")
        self.app.idle(session)
        assert stored_with(self.app.home, SECRET) == []

        outcome = self.app.delete_tree(session)
        assert outcome is not None
        assert outcome["state"] == "complete"
        wait_until(
            lambda: not alive(pid),
            30,
            "the overlay server outlived its forgotten session",
        )
        assert (self.app.root / "overlay-closed").exists()
