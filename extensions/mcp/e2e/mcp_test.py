"""A configured MCP stdio server through the daemon: the daemon starts the
server process with the configured and stored credentials and nothing else
from its own environment, lists its operations for the session, carries a
call from the session's kernel to the server and back, and stops the server
process when the session disables MCP.

The client's handshake, framing, and ownership are tested in process
(extensions/mcp/test, apps/albedo/test/albedo/assembly/composition/mcp_*_test.gleam),
and the launcher's process-group cleanup in test/harness/mcp/mcp_stdio_test.py.
Only the assembled daemon resolves the settings and secrets files into a real
child environment and connects the kernel's `mcp.call` to that child.
"""

import json
import sys
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    alive,
    cell_output,
    mcp_call,
    mcp_operations,
    text,
    wait_until,
)

SERVER = Path(__file__).resolve().parents[3] / "e2e" / "fake_mcp_server.py"


def script(request: dict[str, Any]) -> Reply:
    answered = any(
        item.get("type") == "function_call_output" for item in request["input"]
    )
    if "fake/echo" in mcp_operations(request) and not answered:
        return mcp_call("fake/echo", message="ping from albedo")
    return text("done")


def prepare(app: Albedo) -> None:
    app.env.update(
        ALBEDO_MCP_SECRET="configured-secret",
        # The name the server is given is the daemon variable it reads, as
        # grafana does with GRAFANA_URL: the removal list must not undo it.
        FAKE_REFERRED="referred-secret",
        ALBEDO_MCP_CLOSED=str(app.root / "closed"),
        ALBEDO_MCP_AMBIENT="must-not-reach-the-server",
        ALBEDO_MCP_CONTROL=str(app.root / "control"),
    )
    (app.root / "control").mkdir()
    path = app.home / "extensions.json"
    settings: dict[str, Any] = (
        json.loads(path.read_text())
        if path.exists()
        else {"models": {"refreshHours": 0}}
    )
    settings["mcp"] = {
        "servers": {
            "fake": {
                "type": "stdio",
                "command": sys.executable,
                "args": [str(SERVER)],
                "env": {
                    "FAKE_SECRET": {"env": "ALBEDO_MCP_SECRET"},
                    "FAKE_REFERRED": {"env": "FAKE_REFERRED"},
                    "FAKE_MCP_CLOSED": {"env": "ALBEDO_MCP_CLOSED"},
                    "FAKE_MCP_CONTROL": {"env": "ALBEDO_MCP_CONTROL"},
                    "FAKE_LITERAL": "configured-literal",
                },
            }
        }
    }
    path.write_text(json.dumps(settings))
    app.store_secrets("mcp", {"fake": {"env": {"FAKE_SECRET": "stored-secret"}}})


def set_mcp(app: Albedo, session: str, *, enabled: bool) -> dict[str, Any]:
    route = f"/sessions/{session}/configuration"
    with app.api(route) as response:
        json.load(response)
        etag = response.headers["ETag"]
    app.api(
        route,
        {"selection": {"extensions": {"mcp": enabled}}},
        method="PATCH",
        headers={"If-Match": etag},
    ).close()
    with app.api(f"/sessions/{session}/reload", {"target": "session"}) as response:
        return json.load(response)


def test_a_stdio_server_is_called_with_its_credentials_and_stopped() -> None:
    with (
        Provider(script) as provider,
        Albedo(provider, protocol="responses", prepare=prepare) as app,
    ):
        session = app.session()
        assert set_mcp(app, session, enabled=True)["session"]["state"] == "applied"
        before = len(provider.requests)
        app.prompt(session, "use the mcp server").close()
        app.idle(session, timeout=60)
        requests = [entry["request"] for entry in provider.requests[before:]]
        assert len(requests) == 2
        # MCP operations are reached from Python, never as model tools.
        assert [tool["name"] for tool in requests[0]["tools"]] == ["python"]
        assert mcp_operations(requests[0]) == ["fake/echo"]
        output = next(
            item["output"]
            for item in requests[-1]["input"]
            if item.get("type") == "function_call_output"
        )
        assert json.loads(json.loads(cell_output(output))["content"][0]["text"]) == {
            "echoed": "ping from albedo",
            "secret": "stored-secret",
            "literal": "configured-literal",
            "referenced": "referred-secret",
            "ambient": None,
        }

        pid = int((app.root / "control" / "pid").read_text())
        assert set_mcp(app, session, enabled=False)["session"]["state"] == "applied"
        wait_until(lambda: not alive(pid), 30, "the server outlived its session")
        assert (app.root / "closed").exists()
