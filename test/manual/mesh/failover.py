"""Resume one session after an owner crash and fence its old home on restart.

Only three real daemons exercise the election, transfer activation and admission
on a restarted home together. In nix develop, set ALBEDO_TEST_DAEMON (snapshot
launcher), ALBEDO_TEST_CLI and ALBEDO_IROH_BIN to absolute paths, then run:

    python3 -m pytest test/manual/mesh/failover.py
"""

import http.client
import json
import os
import tempfile
import threading
import urllib.error
from contextlib import ExitStack
from pathlib import Path
from typing import Any

import pytest

from harness import (
    Albedo,
    Daemon,
    Provider,
    Reply,
    conversation,
    error,
    latest_user,
    python,
    text,
)
from manual.mesh.homes import cli, enroll, peers, prepare, request
from wait import wait_until


def ready(
    home: Daemon, session: str, *, op: str = "failover-status", after: int = 0
) -> dict[str, Any]:
    last: dict[str, Any] = {}

    def read() -> bool:
        nonlocal last
        try:
            last = request(home, op, session=session)
        except AssertionError as refusal:
            # The CLI exits nonzero while Ra has no leader. Retry reads only.
            last = {"error": str(refusal)}
            return False
        if op == "quorum-query":
            return bool(last["leader"])
        return last["phase"] == "idle" and last["revision"] > after

    wait_until(read, 60, lambda: f"{home.root.name} {op}: {last}", interval=0.5)
    return last


def agreed(homes: list[Daemon], session: str, *, after: int = 0) -> dict[str, Any]:
    first, *others = [ready(home, session, after=after) for home in homes]
    for view in others:
        assert view["owner"] == first["owner"]
        assert view["checkpoint"] == first["checkpoint"]
        assert view["revision"] == first["revision"]
    return first


def protect(
    app: Albedo, session: str, targets: dict[str, Daemon]
) -> tuple[dict[str, Any], dict[str, Daemon]]:
    homes = {"hub": app.daemon, **targets}
    voters = {enroll(app.daemon, home, name): home for name, home in targets.items()}
    wait_until(lambda: all(len(peers(home)) == 2 for home in homes.values()), 20)
    for name, home in homes.items():
        request(home, "quorum-enable", peers=sorted(homes.keys() - {name}))
    for home in homes.values():
        ready(home, session, op="quorum-query")

    workspaces = {name: str(home.root / "work") for name, home in targets.items()}
    request(app.daemon, "failover-enable", session=session, targets=workspaces)
    saved = agreed(list(homes.values()), session)
    assert saved["owner"] == saved["local"]
    assert saved["checkpoint"]
    assert set(saved["holders"]) == {saved["owner"], *voters}
    return saved, voters


def continue_turn(
    app: Albedo, session: str, voters: dict[str, Daemon], saved: dict[str, Any]
) -> None:
    promoted = agreed(list(voters.values()), session, after=saved["revision"])
    assert promoted["checkpoint"] == saved["checkpoint"]
    survivor = voters[promoted["owner"]]
    (observer,) = (home for home in voters.values() if home is not survivor)
    with survivor.api(f"/sessions/{session}?tail=0") as response:
        assert json.load(response)["workspace"] == str(survivor.root / "work")

    release = threading.Event()

    def blocked(_request: dict[str, Any]) -> Reply:
        release.wait(60)
        return text("second answer")

    app.provider.script = blocked
    try:
        survivor.cli("sessions", "send", session, "second prompt")
        wait_until(lambda: len(app.provider.requests) >= 2, 30, "no survivor request")
        state = request(observer, "failover-status", session=session)
        assert state["phase"] == "busy", state
        assert state["owner"] == promoted["owner"]
        assert state["revision"] > promoted["revision"]
    finally:
        release.set()

    sealed = ready(observer, session, after=state["revision"])
    assert sealed["owner"] == promoted["owner"]
    assert sealed["checkpoint"] and sealed["checkpoint"] != saved["checkpoint"]
    assert "second answer" in survivor.cli("sessions", "read", session)
    turn = app.provider.requests[1]["request"]
    assert latest_user(turn) == "second prompt"
    history = json.dumps(conversation(turn))
    assert "first prompt" in history and "first answer" in history


def status(home: Daemon, session: str) -> str:
    try:
        with home.api(f"/sessions/{session}?tail=0") as response:
            snapshot = json.load(response)
        return f"{snapshot['status']} pending={len(snapshot['pending_inputs'])}"
    except urllib.error.HTTPError as failure:
        return f"HTTP {failure.code}: {failure.read().decode(errors='replace')}"
    except (OSError, http.client.HTTPException) as failure:
        return str(failure)


def interrupt_tool(
    app: Albedo, session: str, targets: dict[str, Daemon], saved: dict[str, Any]
) -> None:
    marker = app.workspace / "effect"
    release = app.workspace / "release"
    code = f"""from pathlib import Path
with Path({str(marker)!r}).open('a') as dest:
    dest.write('once')
for tick in range(600):
    if Path({str(release)!r}).exists():
        break
    await asyncio.sleep(0.05)
"""
    app.provider.script = lambda _: python(code)
    app.prompt(session, "write the marker").close()
    wait_until(marker.is_file, 30, "tool did not write marker")
    busy = request(app.daemon, "failover-status", session=session)
    assert busy["phase"] == "busy" and busy["owner"] == saved["owner"]

    def cut(_: Albedo) -> None:
        release.touch()
        for home in targets.values():
            ready(home, session, op="quorum-query")
            view = request(home, "failover-status", session=session)
            assert view["revision"] == busy["revision"] and view["phase"] == "busy"
            assert view["owner"] == saved["owner"]
            with pytest.raises(urllib.error.HTTPError) as absent:
                home.api(f"/sessions/{session}?tail=0").close()
            assert absent.value.code == 404

    try:
        app.restart(crash=True, prepare=cut)
        ready(app.daemon, session, op="quorum-query")
        with pytest.raises(urllib.error.HTTPError) as denied:
            app.prompt(session, "do not retry").close()
        assert denied.value.code == 503
        assert (
            request(app.daemon, "failover-status", session=session)["phase"] == "busy"
        )
        assert marker.read_text() == "once"
        assert len(app.provider.requests) == 2
    finally:
        release.touch()


def review_failure(app: Albedo, session: str) -> None:
    app.provider.script = lambda _: error(400, "stop here")
    app.prompt(session, "do not replay").close()
    app.idle(session)
    state = json.loads(app.cli("failover", "status", session))
    assert state["phase"] == "busy", state
    review = ("failover", "reconcile", session, "--confirm-effects", "--revision")
    cli(app.daemon, *review, str(state["revision"] - 1), refused=True)
    saved = json.loads(app.cli(*review, str(state["revision"])))
    assert saved["phase"] == "idle" and saved["revision"] > state["revision"]
    assert len(app.provider.requests) == 2
    app.provider.script = lambda _: text("clean reply")
    app.prompt(session, "a new request").close()
    app.idle(session)
    ready(app.daemon, session, after=saved["revision"])
    assert len(app.provider.requests) == 3
    assert latest_user(app.provider.requests[-1]["request"]) == "a new request"


@pytest.mark.parametrize("crash_at", ["idle", "effect", "review"])
def test_failover_resumes_once_and_fences_the_restarted_owner(
    monkeypatch: pytest.MonkeyPatch,
    crash_at: str,
) -> None:
    for name in ("ALBEDO_TEST_DAEMON", "ALBEDO_TEST_CLI", "ALBEDO_IROH_BIN"):
        assert Path(os.environ[name]).is_absolute(), f"set {name} to a prebuilt path"
    assert not os.environ.get("ALBEDO_E2E_DAEMON_ENV")
    # Keep the private homes short enough for macOS Unix sockets.
    monkeypatch.setattr(tempfile, "tempdir", "/tmp")
    with (
        Provider(lambda _: text("first answer")) as provider,
        Albedo(provider, name="a", prepare=lambda app: prepare(app.daemon)) as app,
        ExitStack() as cleanup,
    ):
        cleanup.callback(app.cli, "daemon", "--stop")

        def standby(home: Daemon) -> None:
            prepare(home)
            (home.root / "work").mkdir()
            for name in ("config.json", "creds.json"):
                source = app.home / name
                if source.exists():
                    source.copy(home.home / name, preserve_metadata=True)

        targets = {name: app.peer(name, standby) for name in ("b", "c")}
        for home in targets.values():
            cleanup.callback(home.cli, "daemon", "--stop")
        session = app.session(name="protected")
        try:
            app.prompt(session, "first prompt").close()
            app.idle(session)
            saved, voters = protect(app, session, targets)
            if crash_at == "review":
                review_failure(app, session)
                return
            if crash_at == "effect":
                interrupt_tool(app, session, targets, saved)
                return
            app.restart(
                crash=True,
                prepare=lambda _: continue_turn(app, session, voters, saved),
            )
            restored = agreed([app.daemon, *targets.values()], session)
            assert restored["owner"] in voters
            assert restored["checkpoint"] != saved["checkpoint"]
            with pytest.raises(urllib.error.HTTPError) as refused:
                app.prompt(session, "second prompt").close()
            assert refused.value.code == 503
            assert json.load(refused.value)["code"] == "request_unavailable"
            assert "second prompt" not in json.dumps(app.history(session))
            assert len(provider.requests) == 2
        except Exception as failure:
            for home in [app.daemon, *targets.values()]:
                failure.add_note(f"{home.root.name}: {status(home, session)}")
            raise
