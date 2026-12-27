"""Offline cleanup and daemon startup must exclude each other, even without HTTP.

The home lock is shared by three binaries: the daemon's startup, the storage
maintenance helper and the CLI's cleanup. A helper outliving its CLI is caught
by test/harness/daemon/storage_maintenance_test.py, the CLI's online and offline
report selection by the Go tests in cli/internal/cli and cli/internal/storage,
and the reports themselves by
apps/albedo/test/albedo/records/storage/storage_report_test.gleam.
"""

import hashlib
import json
import os
import select
import signal
import sqlite3
import subprocess
import sys
from collections.abc import Iterable
from contextlib import ExitStack, closing
from pathlib import Path
from types import TracebackType
from typing import Any, Self

import pytest

import subproc
import wait
from harness import ROOT, Albedo
from storage_helper_support import maintenance_command

# Fixed timestamp well before the 30-day backup retention cutoff (2020-01-01 UTC).
OLD_BACKUP_MTIME = 1_577_836_800


class Storage:
    """Processes the scenario starts, stopped when its block ends."""

    def __enter__(self) -> Self:
        self.stack = ExitStack()
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.stack.__exit__(exc_type, exc, tb)

    def helper(
        self, app: Albedo, paths: Iterable[Path | str] = ()
    ) -> subprocess.Popen[str]:
        helper = subproc.popen(
            maintenance_command(app.home, app.env["ALBEDO_DAEMON"]),
            env=app.env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.stack.callback(self.close_helper, helper)
        assert helper.stdin is not None and helper.stdout is not None
        helper.stdin.write(json.dumps({"paths": [str(path) for path in paths]}) + "\n")
        helper.stdin.flush()
        assert json.loads(helper.stdout.readline()) == {"ready": True}
        return helper

    def close_helper(self, helper: subprocess.Popen[Any]) -> None:
        if helper.stdin and not helper.stdin.closed:
            helper.stdin.close()
        try:
            helper.wait(timeout=10)
        finally:
            if helper.poll() is None:
                helper.kill()
                helper.wait()
            if helper.stdout:
                helper.stdout.close()
            if helper.stderr:
                helper.stderr.close()

    def backup(self, app: Albedo) -> Path:
        path = app.home / "backups/albedo-before-image-store-1.sqlite"
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(b"approved backup")
        os.utime(path, (OLD_BACKUP_MTIME, OLD_BACKUP_MTIME))
        return path

    def helper_holds_the_lock(self, app: Albedo, backup: Path) -> None:
        database = app.home / "albedo.sqlite"
        before = hashlib.sha256(database.read_bytes()).digest()
        helper = self.helper(app, [backup])
        refused = subproc.run(
            [app.env["ALBEDO_DAEMON"]],
            env=dict(app.env, ALBEDO_TOKEN="x" * 32),
            cwd=ROOT,
            capture_output=True,
            timeout=20,
            check=False,
        )
        assert refused.returncode != 0
        assert b"storage is in use" in refused.stdout + refused.stderr
        assert hashlib.sha256(database.read_bytes()).digest() == before
        cleanup = subproc.run(
            [
                str(ROOT / "cli/bin/albedo"),
                "storage",
                "prune",
                "--all",
                "--yes",
            ],
            env=app.env,
            cwd=ROOT,
            capture_output=True,
            timeout=20,
            check=False,
        )
        assert cleanup.returncode != 0
        assert b"storage is in use" in cleanup.stderr
        assert backup.read_bytes() == b"approved backup"
        self.close_helper(helper)
        assert helper.returncode == 0

    def startup_wins_over_an_approved_cleanup(self, app: Albedo, backup: Path) -> None:
        ready = app.home / "acquisition-ready"
        release = app.home / "acquisition-release"
        os.mkfifo(ready)
        os.mkfifo(release)
        descriptor = os.open(ready, os.O_RDWR | os.O_NONBLOCK)
        self.stack.callback(os.close, descriptor)
        tools = app.home / "test-tools"
        tools.mkdir()
        wrapper = tools / "albedo-daemon"
        wrapper.write_text(
            f"#!{sys.executable}\n"
            "import os, sys\n"
            "if sys.argv[1:3] == ['storage', 'maintain']:\n"
            f"    with open({str(ready)!r}, 'w') as pipe:\n"
            "        pipe.write('acquiring')\n"
            f"    with open({str(release)!r}) as pipe:\n"
            "        pipe.read(1)\n"
            f"os.execv({app.env['ALBEDO_DAEMON']!r}, [{app.env['ALBEDO_DAEMON']!r}, "
            "*sys.argv[1:]])\n"
        )
        wrapper.chmod(0o700)
        cleanup = subproc.popen(
            [
                str(ROOT / "cli/bin/albedo"),
                "storage",
                "prune",
                "--all",
                "--yes",
            ],
            env=dict(app.env, ALBEDO_DAEMON=str(wrapper)),
            cwd=ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self.stack.callback(self.close_helper, cleanup)
        readable, _, _ = select.select([descriptor], [], [], 20)
        assert readable == [descriptor], "cleanup never approved its preview"
        assert os.read(descriptor, 1024) == b"acquiring"
        # The CLI has previewed and approved storage, but has not claimed
        # ownership. Boot the runner's real daemon before releasing it.
        app.daemon.boot()
        with release.open("w") as pipe:
            pipe.write("x")
        _, stderr = cleanup.communicate(timeout=20)
        assert cleanup.returncode != 0
        assert b"storage is in use" in stderr
        assert backup.read_bytes() == b"approved backup"
        self.close_helper(cleanup)

    def suspended_daemon_keeps_cleanup_out(self, app: Albedo, backup: Path) -> None:
        pid = app.connection["pid"]
        with closing(sqlite3.connect(app.home / "albedo.sqlite")) as db, db:
            db.execute("CREATE TABLE reclaim(data BLOB)")
            db.execute("INSERT INTO reclaim VALUES(zeroblob(262144))")
            db.execute("DELETE FROM reclaim")
        os.kill(pid, signal.SIGSTOP)
        try:
            proc_status = Path(f"/proc/{pid}/status")
            wait.wait_until(
                lambda: "State:\tT" in proc_status.read_text(encoding="utf-8"),
                10,
                "daemon did not suspend",
                interval=0.02,
            )
            # Freeze before measuring: the normal checkpoint can backfill
            # the main database while an offline report is being assembled.
            before = app.cli("storage", "--offline", "--json")
            database_files = [
                app.home / name for name in ("albedo.sqlite", "albedo.sqlite-wal")
            ]
            before_bytes = [
                hashlib.sha256(path.read_bytes()).digest() for path in database_files
            ]
            unavailable = subproc.run(
                [str(ROOT / "cli/bin/albedo"), "storage", "--json"],
                env=dict(app.env, ALBEDO_DAEMON="/nonexistent/no-launch"),
                cwd=ROOT,
                capture_output=True,
                timeout=30,
                check=False,
            )
            assert unavailable.returncode != 0
            assert unavailable.stdout == b""
            cleanup = subproc.run(
                [
                    str(ROOT / "cli/bin/albedo"),
                    "storage",
                    "prune",
                    "--all",
                    "--yes",
                ],
                env=app.env,
                cwd=ROOT,
                capture_output=True,
                timeout=20,
                check=False,
            )
            assert cleanup.returncode != 0
            assert backup.read_bytes() == b"approved backup"
            assert json.loads(app.cli("storage", "--offline", "--json")) == json.loads(
                before
            )
            assert [
                hashlib.sha256(path.read_bytes()).digest() for path in database_files
            ] == before_bytes
        finally:
            os.kill(pid, signal.SIGCONT)


# startup against cleanup, and suspends it
@pytest.mark.skipif(
    not Path("/proc/self").is_dir(), reason="requires Linux process status"
)
def test_offline_maintenance_and_the_daemon_exclude_each_other() -> None:
    """The home lock, shared by the daemon's startup, the maintenance
    helper and the CLI's cleanup, is a contract between three binaries
    only the assembled system has. With the daemon stopped: a helper that
    holds the lock refuses startup and a second cleanup and changes
    nothing; a cleanup that previewed before the daemon booted is refused
    before it removes anything. With the daemon suspended, so it cannot
    answer: cleanup stays out and the offline report changes nothing."""
    with Storage() as storage, Albedo(providers={}) as app:
        backup = storage.backup(app)

        def maintenance(app: Albedo) -> None:
            storage.helper_holds_the_lock(app, backup)
            # Boots the daemon before the cleanup claims the lock.
            storage.startup_wins_over_an_approved_cleanup(app, backup)

        app.restart(prepare=maintenance)
        assert backup.read_bytes() == b"approved backup"
        assert app.api("/server").status == 200
        storage.suspended_daemon_keeps_cleanup_out(app, backup)
