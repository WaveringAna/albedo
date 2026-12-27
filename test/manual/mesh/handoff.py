"""Move a session to its approved Git checkpoint, then lose the new owner.

Only two real daemons exercise the CLI move and the read fallback after the
new owner exits. Git uses a private bare repository. Both peers use loopback.
In nix develop, set ALBEDO_TEST_DAEMON (snapshot launcher), ALBEDO_TEST_CLI
and ALBEDO_IROH_BIN to absolute paths, then run:

    python3 -m pytest test/manual/mesh/handoff.py
"""

import json
import os
from pathlib import Path
from typing import Any

import subproc
from harness import Albedo
from manual.mesh import homes
from wait import wait_until


def prepare(app: Albedo) -> None:
    homes.prepare(app.daemon)
    app.env["XDG_CONFIG_HOME"] = str(app.root)


def git(repo: Path, *args: str) -> str:
    return subproc.check_output(
        ["git", "-C", repo, *args],
        env={
            "PATH": os.environ["PATH"],
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_ALLOW_PROTOCOL": "file",
        },
        text=True,
        timeout=15,
    ).rstrip("\n")


def checkouts(source: Albedo, target: Albedo) -> Path:
    origin = source.root / "origin.git"
    repo = source.workspace
    git(source.root, "init", "--bare", "-b", "main", str(origin))
    git(repo, "init", "-b", "main")
    git(repo, "config", "user.name", "test")
    git(repo, "config", "user.email", "test@example.invalid")
    git(repo, "remote", "add", "origin", str(origin))
    (repo / "note").write_text("base")
    git(repo, "add", "note")
    git(repo, "commit", "-m", "base")
    git(repo, "push", "origin", "main")
    git(target.root, "clone", str(origin), str(target.workspace))
    git(repo, "commit", "--allow-empty", "-m", "local")
    (repo / "note").write_text("staged")
    git(repo, "add", "note")
    (repo / "note").write_text("first draft")
    (repo / "private").write_text("leave here")
    return origin


def move(source: Albedo, target: Albedo, owner: str) -> str:
    origin = checkouts(source, target)
    session = source.session(name="drafts")
    source.prompt(session, "before handoff").close()
    source.idle(session)

    repo = source.workspace
    dest = target.root / "review"
    head = git(repo, "rev-parse", "HEAD")
    review = json.loads(source.cli("handoff", session, "--json"))
    assert review["head"] == head
    assert review["dirty"] == ["note"]
    assert review["untracked"] == ["private"]
    assert review["unpushed"] == 1
    approve = (
        "handoff",
        session,
        "--json",
        "--to=desk",
        f"--repo={target.workspace}",
        f"--cwd={dest}",
        "--branch=albedo/review",
        "--path=note",
        "--push",
    )
    (repo / "note").write_text("second draft")
    homes.cli(source.daemon, *approve, review["status_id"], refused=True)
    assert not dest.exists()
    assert not git(origin, "for-each-ref", "refs/heads/albedo/")
    assert source.idle(session)["moved"] is None

    fresh = json.loads(source.cli("handoff", session, "--json"))
    result = json.loads(source.cli(*approve, fresh["status_id"]))
    assert result["target"] == owner
    assert result["move"]["target"] == f"iroh://{owner}{dest}"
    assert git(origin, "rev-parse", "refs/heads/albedo/review") == result["commit"]
    assert git(dest, "rev-parse", "HEAD") == result["commit"]
    assert git(dest, "rev-parse", "HEAD^") == head
    assert (dest / "note").read_text() == "second draft"
    assert not (dest / "private").exists()
    assert git(repo, "rev-parse", "HEAD") == head
    assert git(repo, "show", ":note") == "staged"
    assert (repo / "note").read_text() == "second draft"
    finish(source, result["move"]["id"])
    assert target.idle(session)["workspace"] == str(dest)
    return session


def finish(source: Albedo, transfer: str) -> None:
    def settled() -> dict[str, Any] | None:
        move = json.loads(source.cli("handoff", "status", transfer, "--json"))
        return move if move["state"] in ("checklist", "failed", "active") else None

    ready = wait_until(settled, 60, "move did not settle", interval=0.5)
    assert ready["state"] == "checklist", ready
    done = json.loads(source.cli("handoff", "finish", transfer, "--json"))
    assert done["state"] == "active", done


def test_handoff_and_saved_read() -> None:
    for name in ("ALBEDO_TEST_DAEMON", "ALBEDO_TEST_CLI", "ALBEDO_IROH_BIN"):
        assert os.environ.get(name), f"set {name} to the prebuilt executable"
    assert not os.environ.get("ALBEDO_E2E_DAEMON_ENV")
    with Albedo(prepare=prepare) as source, Albedo(prepare=prepare) as target:
        owner = homes.enroll(source.daemon, target.daemon, "desk")
        session = move(source, target, owner)

        target.prompt(session, "after handoff").close()
        target.idle(session)
        target.cli("replicate", session, "hub")
        homes.caught_up(source.daemon, target.history(session)["high_water"])
        read = ("sessions", "read", session, "2", "--on", "desk", "--json")
        live = json.loads(source.cli(*read))
        assert not live.get("read_only")
        target.cli("daemon", "--stop")
        target.daemon.shutdown()
        saved = json.loads(source.cli(*read))
        assert saved["read_only"] and saved["synced_at"]
        assert saved["owner"] == owner and saved["session"] == session
        for turns in (live, saved):
            users = [e["Text"] for e in turns["events"] if e["Type"] == "user"]
            assert users == ["before handoff", "after handoff"]
        send = ("sessions", "send", session, "offline", "--on", "desk")
        homes.cli(source.daemon, *send, refused=True)
        source.cli("daemon", "--stop")
