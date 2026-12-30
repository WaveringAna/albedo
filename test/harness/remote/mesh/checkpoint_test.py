"""A checkpoint publishes selected work without changing either checkout."""

import asyncio
import os
from pathlib import Path

import pytest

import subproc
from mesh.git.checkpoint import checkpoint, remote_id
from mesh.membership import Peer
from mesh.wire import Message


def git(repo: Path, *args: str) -> str:
    return subproc.check_output(["git", "-C", repo, *args], text=True).rstrip("\n")


def repository(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    for key in list(os.environ):
        if key.startswith("GIT_"):
            monkeypatch.delenv(key)
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("XDG_CONFIG_HOME", str(tmp_path))
    monkeypatch.setenv("ALBEDO_HOME", str(tmp_path / "home"))
    git(tmp_path, "init", "--bare", "-b", "main", "remote")
    git(tmp_path, "init", "-b", "main", "source")
    root = tmp_path / "source"
    git(root, "config", "user.name", "test")
    git(root, "config", "user.email", "test@example.invalid")
    git(root, "remote", "add", "origin", str(tmp_path / "remote"))
    (root / "file").write_text("original")
    (root / "deleted").write_text("original")
    git(root, "add", "--", "file", "deleted")
    git(root, "commit", "-m", "base")
    git(root, "push", "origin", "main")
    return root


def publish(repo: Path, **options: object) -> dict[str, object]:
    return asyncio.run(
        checkpoint(
            {
                "op": "git-checkpoint",
                "cwd": str(repo),
                "session": "s",
                "consent": True,
                "branch": "albedo/s",
                "paths": [],
                **options,
            }
        )
    )


def test_restore_exact_worktree_snapshot(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    repo = repository(tmp_path, monkeypatch)
    git(tmp_path, "clone", "remote", "other")
    git(repo, "commit", "--allow-empty", "-m", "local")
    head = git(repo, "rev-parse", "HEAD")
    (repo / "file").write_text("staged")
    (repo / "secret").write_text("do not publish")
    git(repo, "add", "--", "file", "secret")
    (repo / "file").write_text("unstaged")
    (repo / "deleted").unlink()
    (repo / "*.txt").write_text("literal")
    (repo / "private.txt").write_text("do not publish")
    index = repo / ".git" / "index"
    before = index.read_bytes()
    status = asyncio.run(checkpoint({"op": "git-status", "cwd": str(repo)}))
    assert isinstance(status.pop("status_id"), str)
    assert status == {
        "ok": True,
        "head": head,
        "dirty": ["deleted", "file", "secret"],
        "untracked": ["*.txt", "private.txt"],
        "kept": ["secret"],
        "unpushed": 1,
        "remote": "origin",
        "cwd": str(repo),
    }
    result = publish(repo, paths=["file", "*.txt", "deleted"])
    assert result["ok"], result
    assert index.read_bytes() == before
    assert git(repo, "rev-parse", "HEAD") == head
    assert (repo / "file").read_text() == "unstaged"
    assert not (repo / "deleted").exists()

    dest = tmp_path / "fresh"
    other = tmp_path / "other"
    restore = {
        "op": "git-restore",
        "repo": str(other),
        "cwd": str(dest),
        "remote": result["remote"],
        "branch": result["branch"],
        "commit": result["commit"],
    }
    assert not asyncio.run(checkpoint({**restore, "commit": head}))["ok"]
    assert not dest.exists()
    reply = asyncio.run(checkpoint(restore))
    assert reply == {**result, "cwd": str(dest)}
    assert git(dest, "rev-parse", "HEAD") == result["commit"]
    assert git(dest, "branch", "--show-current") == "albedo/s"
    assert git(dest, "config", "branch.albedo/s.merge") == "refs/heads/albedo/s"
    assert git(dest, "ls-files") == "*.txt\nfile"
    assert (dest / "file").read_text() == "unstaged"
    assert (other / "file").read_text() == "original"
    assert git(other, "for-each-ref", "refs/albedo/") == ""
    (dest / "file").write_text("local edit")
    assert not asyncio.run(checkpoint(restore))["ok"]
    assert (dest / "file").read_text() == "local edit"


def test_publish_requires_consent_and_new_branch(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    repo = repository(tmp_path, monkeypatch)
    remote = tmp_path / "remote"
    (repo / ".gitignore").write_text(".env\n")
    (repo / ".env").write_text("secret")
    for invalid in [
        {"consent": 1},
        {"branch": "main"},
        {"branch": "albedo/a:main"},
        {"remote": str(remote)},
        {"remote": "missing"},
        {"paths": ["."]},
        {"paths": [".env"]},
        {"paths": ["../other"]},
    ]:
        assert not publish(repo, **invalid)["ok"], invalid
    assert git(remote, "for-each-ref", "refs/heads/albedo/") == ""
    head = git(repo, "rev-parse", "HEAD")
    assert publish(repo)["commit"] == head
    assert not publish(repo)["ok"]
    git(repo, "commit", "--allow-empty", "-m", "fast forward")
    assert not publish(repo)["ok"]
    assert git(remote, "rev-parse", "refs/heads/albedo/s") == head


PEER = Peer("a" * 64, "fern", "127.0.0.1:1")


def lookup(label: str) -> Peer:
    assert label in (PEER.id, PEER.name)
    return PEER


async def notify(target: str, message: Message) -> Message:
    assert target == PEER.id
    assert message["op"] in ("git-check", "git-restore", "git-clone")
    assert "paths" not in message
    assert "source_cwd" not in message
    result = await checkpoint(message)
    if not result["ok"]:
        raise ValueError(result["error"])
    return result


def handoff(root: Path) -> Message:
    git(root.parent, "clone", "remote", "other")
    session: Message = {"source_cwd": str(root), "session": "session"}
    report = asyncio.run(checkpoint({**session, "op": "git-status"}))
    assert report["ok"], report
    return {
        **session,
        "op": "git-handoff",
        "head": report["head"],
        "status_id": report["status_id"],
        "target": PEER.name,
        "repo": str(root.parent / "other"),
        "cwd": str(root.parent / "fresh"),
        "branch": "albedo/s",
        "paths": ["file"],
        "consent": True,
    }


def test_handoff_only_publishes_reviewed_work(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    repo = repository(tmp_path, monkeypatch)
    (repo / "file").write_text("reviewed")
    (repo / ".env").write_text("private")
    (repo / "link").symlink_to(".env")
    (repo / "alias").hardlink_to(repo / ".env")
    request = handoff(repo)
    review = asyncio.run(checkpoint({**request, "op": "git-status"}))
    assert review["kept"] == [".env", "alias", "link"]
    for change in [
        {"session": "another"},
        {"consent": False},
        {"paths": [".env"]},
        {"paths": ["link"]},
        {"paths": ["alias"]},
        {"paths": ["deleted"]},  # tracked but not in the review
        {"cwd": str(repo)},
        {"head": "0" * 40},
    ]:
        rejected = asyncio.run(checkpoint({**request, **change}, lookup, notify))
        assert not rejected["ok"], change
    (repo / "file").write_text("replaced")
    stale = asyncio.run(checkpoint(request, lookup, notify))
    assert "source changed" in str(stale["error"])
    assert git(tmp_path / "remote", "for-each-ref", "refs/heads/albedo/") == ""
    (repo / "file").write_text("reviewed")
    before = git(repo, "show-ref")
    result = asyncio.run(checkpoint(request, lookup, notify))
    dest = tmp_path / "fresh"
    assert result["ok"], result
    assert result == {
        "ok": True,
        "target": PEER.id,
        "commit": git(dest, "rev-parse", "HEAD"),
        "branch": "albedo/s",
        "cwd": str(dest),
        "remote": "origin",
    }
    assert git(repo, "show-ref") == before
    assert (dest / "file").read_text() == "reviewed"
    assert not (dest / ".env").exists()


def test_check_remote_before_push_and_report_restore_failure(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    repo = repository(tmp_path, monkeypatch)
    request = {**handoff(repo), "paths": []}
    other = tmp_path / "other"
    remote = tmp_path / "remote"
    git(other, "remote", "set-url", "origin", str(repo))
    mismatch = asyncio.run(checkpoint(request, lookup, notify))
    assert "destination check failed" in str(mismatch["error"])
    assert git(remote, "for-each-ref", "refs/heads/albedo/") == ""
    git(other, "remote", "set-url", "origin", str(remote))

    async def disconnect(target: str, message: Message) -> Message:
        if message["op"] == "git-restore":
            raise ConnectionResetError
        return await notify(target, message)

    failed = asyncio.run(checkpoint(request, lookup, disconnect))
    head = git(remote, "rev-parse", "refs/heads/albedo/s")
    assert head == request["head"]
    assert f"pushed {head} to albedo/s" in str(failed["error"])
    assert not (tmp_path / "fresh").exists()


def test_checkpoint_refuses_line_ending_conversion(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    repo = repository(tmp_path, monkeypatch)
    git(repo, "config", "core.autocrlf", "input")
    (repo / "file").write_bytes(b"updated\r\n")
    index = repo / ".git" / "index"
    before = index.read_bytes()
    failed = publish(repo, paths=["file"])
    assert "selected bytes changed" in str(failed["error"])
    assert git(tmp_path / "remote", "for-each-ref", "refs/heads/albedo/") == ""
    assert index.read_bytes() == before


def test_credential_urls_are_rejected_without_echo(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    repo = repository(tmp_path, monkeypatch)
    git(repo, "remote", "set-url", "origin", "https://name:private@example.invalid/r")
    status = asyncio.run(checkpoint({"op": "git-status", "cwd": str(repo)}))
    assert not status["ok"]
    assert "private" not in str(status)


def test_handoff_without_a_repository_clones_the_pushed_branch(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    repo = repository(tmp_path, monkeypatch)
    (repo / "file").write_text("reviewed")
    request = handoff(repo)
    del request["repo"]
    remote = tmp_path / "remote"

    async def unreadable(target: str, message: Message) -> Message:
        return await notify(target, {**message, "url": str(tmp_path / "home")})

    refused = asyncio.run(checkpoint(request, lookup, unreadable))
    assert "destination check failed" in str(refused["error"])
    assert git(remote, "for-each-ref", "refs/heads/albedo/") == ""

    result = asyncio.run(checkpoint(request, lookup, notify))
    assert result["ok"], result
    dest = tmp_path / "fresh"
    assert git(dest, "rev-parse", "HEAD") == result["commit"]
    assert git(dest, "branch", "--show-current") == "albedo/s"
    assert git(dest, "remote", "get-url", "origin") == str(remote)
    assert (dest / "file").read_text() == "reviewed"
    # Moving there again needs a new folder.
    assert not asyncio.run(
        checkpoint({**request, "branch": "albedo/t"}, lookup, notify)
    )["ok"]


def test_find_answers_the_main_checkout_with_the_same_remote(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    repo = repository(tmp_path, monkeypatch)
    git(tmp_path, "clone", "remote", "other")
    git(tmp_path / "other", "worktree", "add", "-b", "topic", str(tmp_path / "tree"))
    git(tmp_path, "init", "-b", "main", "unrelated")
    (tmp_path / "plain").mkdir()
    source: Message = {"source_cwd": str(repo), "session": "s", "op": "git-copies"}
    remote, url_id = asyncio.run(remote_id(source))
    find: Message = {"op": "git-find", "remote": remote, "url_id": url_id}
    elsewhere = [str(tmp_path / name) for name in ("missing", "plain", "unrelated")]

    found = asyncio.run(
        checkpoint({**find, "folders": [*elsewhere, str(tmp_path / "tree")]})
    )
    assert found["copy"] == {"repo": str(tmp_path / "other"), "branch": "main"}
    absent = asyncio.run(checkpoint({**find, "folders": elsewhere}))
    assert absent == {"ok": True, "copy": None, "parent": str(tmp_path)}
