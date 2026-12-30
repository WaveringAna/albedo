"""A remote ACP agent calls the local kernel through the Go proxy listener.

Only this assembled path catches a front that buffers the turn while the
agent waits for Python, or a relay that runs Python in the agent's workspace.
"""

import json
import subprocess
import sys
from pathlib import Path
from typing import Any

import wait
from harness import Albedo, alive, operation_id


def prepare(app: Albedo) -> None:
    app.write_extensions({"enabled": {"proxy": True}, "proxy": {"acpProfiles": "agy"}})


def front(far: Albedo) -> dict[str, Any]:
    process = far.daemon.start_cli(
        "proxy", "--foreground", "--port", "0", stdout=subprocess.DEVNULL
    )
    manifest = far.home / "proxy.json"
    wait.wait_until(lambda: manifest.exists() or process.poll() is not None, 10)
    assert process.poll() is None
    return {
        "extension": "albedo-proxy",
        "baseUrl": json.loads(manifest.read_text())["url"],
        "apiKey": (far.home / "proxy-key").read_text(),
        "model": "unselected",
        "protocol": "responses",
    }


def overlapping(near: Albedo, session: str, model: str, home: Path) -> None:
    other = near.workspace / "other"
    other.mkdir()
    blocked = near.session(other)
    near.patch_session(blocked, {"model": model})
    path = f"/sessions/{blocked}/inputs/{operation_id()}"
    near.api(path, {"kind": "message", "text": "block"}, method="PUT").close()
    wait.wait_until((other / "busy").exists, 20)
    near.prompt(session, "increment").close()
    near.idle(session)
    assert (near.workspace / "result").read_text() == "44"
    near.api(path + "/cancel", {}, method="POST").close()
    near.idle(blocked)
    wait.wait_until((home / "cancelled").exists, 5)
    near.prompt(blocked, "where").close()
    near.idle(blocked)
    assert f"agent saw {other}" in json.dumps(near.history(blocked))
    near.prompt(session, "increment").close()
    near.idle(session)
    assert (near.workspace / "result").read_text() == "46"


def test_remote_agent_uses_the_callers_kernel() -> None:
    agent = {
        "command": [
            sys.executable,
            str(Path(__file__).with_name("fake_agy.py")),
            "acp",
        ],
        "flavor": "antigravity",
        "mode": "plan",
        "models": ["gemini-test"],
    }
    agy = {
        "extension": "acp",
        "protocol": "responses",
        "model": "gemini-test",
        "agent": agent,
    }
    private = {**agy, "agent": {**agent, "command": [*agent["command"], "private"]}}
    with (
        Albedo(providers={"agy": agy, "private": private}, prepare=prepare) as far,
        Albedo(providers={"relay": front(far)}) as near,
    ):
        with near.api("/models?provider_profile=relay") as response:
            models = [row["id"] for row in json.load(response)["items"]]
        [model] = models
        assert model == "acp:antigravity/agy/gemini-test"
        session = near.session()
        near.patch_session(session, {"model": model})
        for prompt, expected in [
            ("where", str(near.workspace)),
            ("increment", "42"),
            ("reopen", "43"),
        ]:
            if prompt == "reopen":
                near.restart()
            near.prompt(session, prompt).close()
            near.idle(session)
            history = near.history(session)["items"]
            replies = [entry for entry in history if entry["kind"] == "assistant"]
            assert replies, history
            assert replies[-1]["content"][0]["text"] == f"agent saw {expected}", history
        assert (near.workspace / "result").read_text() == "42"
        home = Path(far.env["HOME"])
        manifest = ".gemini/config/agents.json"
        entries = json.loads((home / manifest).read_text())["entries"]
        assert {"path": str(far.home / "acp/agents")} in entries
        assert not (Path(near.env["HOME"]) / manifest).exists()
        pid, cwd, workspace = json.loads((home / "agent-launch").read_text())
        assert Path(cwd) == Path(workspace) == far.home / "acp/proxy"

        denied = near.session()
        near.patch_session(denied, {"model": "acp:antigravity/private/gemini-test"})
        near.prompt(denied, "where").close()
        near.idle(denied)
        assert not (home / "private-launched").exists()
        denied_history = json.dumps(near.history(denied))
        assert "agent saw" not in denied_history
        assert "profile private is not shared" in denied_history, denied_history

        mismatched = near.session()
        near.patch_session(mismatched, {"model": "acp:omp/agy/gemini-test"})
        near.prompt(mismatched, "where").close()
        near.idle(mismatched)
        mismatch = json.dumps(near.history(mismatched))
        assert "profile agy runs no omp agent" in mismatch, mismatch
        launched = json.loads((home / "agent-launch").read_text())[0]
        assert launched == pid, "a flavor mismatch launched an agent"

        overlapping(near, session, model, home)
        before = near.stream_page(session)
        far.write_extensions({"enabled": {"proxy": True}})
        near.prompt(session, "where").close()
        near.idle(session)
        after = json.dumps(near.stream_page(session, before))
        assert "profile agy is no longer shared" in after, after
        wait.wait_until(lambda: not alive(pid), 5, "agent survived unsharing")
