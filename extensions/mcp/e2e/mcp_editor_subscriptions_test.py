"""An ACP editor's MCP servers take the three subscriptions a configured
server does: a Claude Code channel the mcp settings name in `editorChannels`,
a resource it lets clients subscribe to, and an Events type it pushes. The
session's kernel subscribes by name, and what each server sends wakes the
idle session.

The ledgers, the managers and the routes are tested in process
(apps/albedo/test/albedo/assembly/composition/mcp/ledger, the channel and resource
managers in extensions/mcp/test/albedo_ext_mcp, and the editor tests in
event_server_changes_test and subscription_routes_test). Only the assembled daemon
reads the overlay the adapter installed for the session, opens its own
processes of the editor's servers, and posts what they send into that
session. Only a real older build shows that it opens a home holding an editor's
subscriptions, and that this build finds them again afterwards (the configured
tables' schema is pinned in
apps/albedo/test/albedo/assembly/composition/mcp/ledger/mcp_subscription_tables_test.gleam)."""

import contextlib
import json
import sys
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, Reply, cell_output, python, text, wait_until
from scenario_support.acp_support import AcpClient
from scenario_support.reference_support import run_current, run_reference

E2E = Path(__file__).resolve().parents[3] / "e2e"
URI = "file:///notes.md"

# Subscribes to each server, then waits until the daemon reports the channel
# and the resource listened to, and the Events stream open: nothing sent
# before then is replayed for the channel or the resource.
SUBSCRIBE = f"""
chat = await mcp.channels.subscribe("chat")
docs = await mcp.resources.subscribe("docs", {URI!r})
feed = await mcp.events.subscribe("feed", "note")
for _ in range(300):
    heard = {{s.server: s.status for s in await mcp.channels.subscriptions()}}
    watched = {{s.server: s.status for s in await mcp.resources.subscriptions()}}
    if heard.get("chat") == watched.get("docs") == "listening":
        break
    await asyncio.sleep(0.1)
streamed = {{s.server: s.status for s in await mcp.events.subscriptions()}}
print(chat.origin, docs.origin, feed.origin)
print(heard.get("chat"), watched.get("docs"), streamed.get("feed"))
"""

# What each server sends, as the events that wake the session show it.
SENT = ("deploy finished", f'uri="{URI}"', "build seven is green")


def prepare(app: Albedo) -> None:
    app.write_extensions({"mcp": {"editorChannels": ["chat"]}})
    # A standby started by one build must not serve the other's CLI.
    app.env["ALBEDO_STANDBY"] = "0"


# Lists the session's subscriptions of each kind as origin and server.
LIST = """
for kind in (mcp.events, mcp.channels, mcp.resources):
    print(sorted(f"{s.origin}:{s.server}" for s in await kind.subscriptions()))
"""


# Removes every subscription the session lists, of each kind.
DROP = """
for s in await mcp.events.subscriptions():
    await mcp.events.unsubscribe(s.id)
for s in await mcp.channels.subscriptions():
    await mcp.channels.unsubscribe(s.server)
for s in await mcp.resources.subscriptions():
    await mcp.resources.unsubscribe(s.server, s.uri)
print("dropped")
"""

# Subscribes to a configured server's Events and to the editor's.
BOTH = """
await mcp.events.subscribe("cfeed", "note")
await mcp.events.subscribe("feed", "note")
print("subscribed")
"""

# What the model runs for the words the test sends.
CELLS = {"list them": LIST, "drop them": DROP, "subscribe both": BOTH}


def model(request: dict[str, Any]) -> Reply:
    called = any(
        item.get("type") == "function_call_output" for item in request["input"][-1:]
    )
    if called or any(sent in json.dumps(request) for sent in SENT):
        return text("noted")
    asked = json.dumps(request["input"][-1:])
    for words, cell in CELLS.items():
        if words in asked:
            return python(cell)
    return python(SUBSCRIBE)


def server(name: str, script: str, control: Path) -> dict[str, Any]:
    return {
        "name": name,
        "command": sys.executable,
        "args": [str(E2E / script)],
        "env": [{"name": "FAKE_MCP_CONTROL", "value": str(control)}],
    }


def supply(app: Albedo) -> tuple[dict[str, Path], list[dict[str, Any]]]:
    """The editor's three servers, each with its control directory."""
    controls = {name: app.root / name for name in ("chat", "docs", "feed")}
    for control in controls.values():
        control.mkdir()
    (controls["chat"] / "channel").write_text("")
    (controls["docs"] / "subscribe").write_text("")
    supplied = [
        server("chat", "fake_mcp_server.py", controls["chat"]),
        server("docs", "fake_mcp_server.py", controls["docs"]),
        server("feed", "fake_events_server.py", controls["feed"]),
    ]
    return controls, supplied


def attach(stack: contextlib.ExitStack, app: Albedo) -> AcpClient:
    """An initialized editor, killed with `stack`."""
    client = AcpClient(app.daemon.env)
    stack.callback(client.kill)
    client.request("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
    return client


def prompt(client: AcpClient, provider: Provider, session: str, words: str) -> str:
    """What the cell the model ran for `words` printed."""
    exchange = client.request(
        "session/prompt",
        {"sessionId": session, "prompt": [{"type": "text", "text": words}]},
        timeout=90,
    )
    assert exchange.response["result"]["stopReason"] == "end_turn", exchange
    answered = provider.requests[-1]["request"]["input"][-1]
    return cell_output(answered["output"])


def detach(app: Albedo, client: AcpClient, session: str) -> None:
    """Closes the editor and waits until the daemon releases its attachment."""
    client.close()

    def attachment() -> str:
        with app.api(f"/sessions/{session}?tail=0") as response:
            return json.load(response)["acp"]["attachment"]

    wait_until(lambda: attachment() == "detached", 15, "the editor to detach")


def reattach(stack: contextlib.ExitStack, app: Albedo, session: str) -> AcpClient:
    """An editor that loads `session` again, supplying no server."""
    editor = attach(stack, app)
    loaded = editor.request(
        "session/load",
        {"sessionId": session, "cwd": str(app.workspace), "mcpServers": []},
    )
    assert "result" in loaded.response, loaded.response
    return editor


def defaults(app: Albedo, **enabled: bool) -> None:
    """Sets the daemon's defaults for the named extensions, which an editor's
    session follows since its editor owns its own selection."""
    route = "/settings/extensions"
    with app.api(route) as response:
        json.load(response)
        etag = response.headers["ETag"]
    chosen = {name.replace("_", "-"): on for name, on in enabled.items()}
    with app.api(
        route, {"defaults": chosen}, method="PATCH", headers={"If-Match": etag}
    ) as response:
        json.load(response)


def test_an_editors_servers_wake_their_session() -> None:
    with contextlib.ExitStack() as stack:
        provider = stack.enter_context(Provider(model))
        app = stack.enter_context(
            Albedo(provider, protocol="responses", prepare=prepare)
        )
        controls, supplied = supply(app)
        client = attach(stack, app)
        session = client.request(
            "session/new", {"cwd": str(app.workspace), "mcpServers": supplied}
        ).response["result"]["sessionId"]
        printed = prompt(client, provider, session, "subscribe")
        assert printed.split() == [
            "editor",
            "editor",
            "editor",
            "listening",
            "listening",
            "active",
        ], printed

        before = len(provider.requests)
        (controls["chat"] / "push-1").write_text(
            json.dumps({"content": "deploy finished", "meta": {"chat_id": "42"}})
        )
        (controls["docs"] / "update-1").write_text(URI)
        (controls["feed"] / "emit-1").write_text(
            json.dumps({"note": "build seven is green"})
        )

        def events() -> str:
            """The event blocks the woken turns were given."""
            return "\n".join(
                item["content"]
                for entry in provider.requests[before:]
                for item in entry["request"]["input"]
                if item.get("role") == "user"
                and isinstance(item.get("content"), str)
                and "<event" in item["content"]
            )

        def woken() -> str | None:
            seen = events()
            return seen if all(sent in seen for sent in SENT) else None

        seen = wait_until(woken, 60, "each server's message to wake the session")
        assert '[mcp:chat chat_id="42"]\ndeploy finished' in seen
        assert f'[mcp:docs uri="{URI}"]' in seen
        assert '"data":{"note":"build seven is green"}' in seen


def test_an_older_build_keeps_an_editors_subscriptions_for_this_one() -> None:
    """The reference build opens a home holding an editor's subscriptions,
    which it has no table for, and this build finds them again after it."""
    with contextlib.ExitStack() as stack:
        provider = stack.enter_context(Provider(model))
        app = stack.enter_context(
            Albedo(provider, protocol="responses", prepare=prepare)
        )
        _, supplied = supply(app)
        client = attach(stack, app)
        session = client.request(
            "session/new", {"cwd": str(app.workspace), "mcpServers": supplied}
        ).response["result"]["sessionId"]
        prompt(client, provider, session, "subscribe")
        client.kill()
        daemon = app.daemon
        with daemon.api("/server") as response:
            upgraded_by = json.load(response)["digest"]

        daemon.restart(prepare=lambda: run_reference(daemon))
        with daemon.api("/server") as response:
            assert json.load(response)["digest"] != upgraded_by
        with daemon.api(f"/sessions/{session}") as response:
            assert json.load(response)["id"] == session

        daemon.restart(prepare=lambda: run_current(daemon))
        editor = attach(stack, app)
        editor.request(
            "session/load",
            {"sessionId": session, "cwd": str(app.workspace), "mcpServers": supplied},
        )
        assert prompt(editor, provider, session, "list them").splitlines() == [
            "['editor:feed']",
            "['editor:chat']",
            "['editor:docs']",
        ]


LISTED = ["['editor:feed']", "['editor:chat']", "['editor:docs']"]
NONE = ["[]", "[]", "[]"]


def test_a_session_keeps_its_editor_subscriptions_when_its_editor_supplies_none() -> (
    None
):
    """The editor attaches again with no server, before and after a daemon
    restart: the session still lists its editor's subscriptions and removes
    them. Until its editor attaches again after a restart, an editor's session
    runs no turn at all."""
    with contextlib.ExitStack() as stack:
        provider = stack.enter_context(Provider(model))
        app = stack.enter_context(
            Albedo(provider, protocol="responses", prepare=prepare)
        )
        _, supplied = supply(app)
        client = attach(stack, app)
        session = client.request(
            "session/new", {"cwd": str(app.workspace), "mcpServers": supplied}
        ).response["result"]["sessionId"]
        prompt(client, provider, session, "subscribe")
        detach(app, client, session)

        editor = reattach(stack, app, session)
        assert prompt(editor, provider, session, "list them").splitlines() == LISTED
        detach(app, editor, session)

        app.daemon.restart()
        editor = reattach(stack, app, session)
        assert prompt(editor, provider, session, "list them").splitlines() == LISTED
        assert prompt(editor, provider, session, "drop them") == "dropped\n"
        assert prompt(editor, provider, session, "list them").splitlines() == NONE


def prepare_configured(app: Albedo) -> None:
    """`prepare`, with a configured Events server beside the editor's, and
    `mcp` on for every session."""
    control = app.root / "cfeed"
    control.mkdir()
    app.write_extensions(
        {
            "enabled": {"mcp": True},
            "mcp": {
                "editorChannels": ["chat"],
                "servers": {
                    "cfeed": {
                        "type": "stdio",
                        "command": sys.executable,
                        "args": [str(E2E / "fake_events_server.py")],
                        "env": {"FAKE_MCP_CONTROL": str(control)},
                    }
                },
            },
        }
    )
    app.env["ALBEDO_STANDBY"] = "0"


def test_turning_either_extension_back_on_lists_both_sources() -> None:
    """With `mcp` and `editor-mcp` both off nothing lists the session's
    subscriptions; turning either back on lists and removes those of both
    sources."""
    with contextlib.ExitStack() as stack:
        provider = stack.enter_context(Provider(model))
        app = stack.enter_context(
            Albedo(provider, protocol="responses", prepare=prepare_configured)
        )
        _, supplied = supply(app)
        client = attach(stack, app)
        session = client.request(
            "session/new", {"cwd": str(app.workspace), "mcpServers": supplied}
        ).response["result"]["sessionId"]
        for back_on in ("mcp", "editor_mcp"):
            defaults(app, mcp=True, editor_mcp=True)
            assert prompt(client, provider, session, "subscribe both") == (
                "subscribed\n"
            )
            defaults(app, mcp=False, editor_mcp=False)
            defaults(app, **{back_on: True})
            listed = prompt(client, provider, session, "list them").splitlines()
            assert listed == ["['configured:cfeed', 'editor:feed']", "[]", "[]"]
            assert prompt(client, provider, session, "drop them") == "dropped\n"
            assert prompt(client, provider, session, "list them").splitlines() == NONE
