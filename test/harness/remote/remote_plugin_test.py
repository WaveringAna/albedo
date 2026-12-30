"""Check remote relay, streaming jobs and degraded boot without SSH credentials.

Malformed frames cannot come from the normal daemon. Feed them into the real
remote reader to catch abandoned handshake and call futures on reader exits.
"""

import asyncio
import contextlib
import hashlib
import inspect
import io
import json
import os
import shlex
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import tracemalloc
from collections.abc import Callable, Coroutine
from dataclasses import replace
from pathlib import Path
from typing import Any, Self, cast, override
from unittest.mock import patch
from urllib.request import build_opener

import pytest

import albedo_cells
import albedo_protocol
import albedo_ssh
import albedo_uv
import scratch
import subproc
from albedo_api import Host
from albedo_capture import Capture
from albedo_plugins import remote, remote_commands
from albedo_plugins import run as local_run
from albedo_protocol import RemoteMessage
from fixtures.python_api import plugin_api
from fixtures.remote_host.paired import paired
from fixtures.remote_host.remote_host_support import (
    FAKE_SSH,
    FakeHostError,
    SilentPipe,
    command_gate,
    daemon_host,
)
from fixtures.uv_release.uv_release_support import UvRelease

ROOT = Path(__file__).resolve().parents[3]

# Temporary workspaces and homes go under this run's scratch directory, which
# is removed at exit.
scratch.claim("harness")


BOOK_FIELDS = {
    "id",
    "command",
    "state",
    "exit_code",
    "timed_out",
    "service",
    "kind",
    "parent_id",
    "started_at",
    "ended_at",
    "bytes",
}  # what kernel/jobs.gleam decodes of a job record


class Kernel:
    """A kernel's remote plugin on its own event loop, with a private home and
    workspace, reaching this machine through the loopback ssh."""

    def __enter__(self) -> Self:
        self.stack = contextlib.ExitStack()
        try:
            remote.configured.clear()
            remote.connections.clear()
            self.home = tempfile.mkdtemp(prefix="albedo-remote-home-")
            self.workspace = tempfile.mkdtemp(prefix="albedo-remote-ws-")
            os.chdir(self.workspace)
            self.environment = patch.dict(
                os.environ,
                {
                    "HOME": self.home,
                    "PATH": str(Path(FAKE_SSH).parent)
                    + os.pathsep
                    + os.environ["PATH"],
                    "ALBEDO_HOME": str(Path(self.home) / ".albedo"),
                    "ALBEDO_SSH": "loopback",
                    "SHELL": "/bin/sh",
                },
            )
            self.stack.enter_context(
                patch("urllib.request._opener", build_opener(UvRelease()))
            )
            self.environment.start()
            self.stack.callback(self.environment.stop)
            self.stack.callback(os.chdir, ROOT)
            # Closed last: it cancels what the test left running.
            self.runner = self.stack.enter_context(asyncio.Runner())
            self.run(self.start())
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stack.close()

    def run[T](self, coroutine: Coroutine[Any, Any, T]) -> T:
        """Run a coroutine to completion on this kernel's loop."""
        return self.runner.run(coroutine)

    def add_cleanup(self, cleanup: Callable[..., object], *args: object) -> None:
        """Call `cleanup` when the fixture ends, awaiting it on this loop if
        it returns an awaitable."""

        def call() -> None:
            result = cleanup(*args)
            if inspect.isawaitable(result):

                async def wait() -> None:
                    await result

                self.run(wait())

        self.stack.callback(call)

    async def start(self) -> None:
        self.loop = asyncio.get_running_loop()
        self.events = []
        self.notices: list[dict[str, Any]] = []
        self.job_event = asyncio.Event()
        self.notice_event = asyncio.Event()
        self.host_override: Host | None = None
        self.api = plugin_api(
            self.loop,
            self.host,
            FakeHostError,
            Capture,
            64 * 1024,
            self.emit,
            lambda close: None,
            lambda cls: None,
            2,
            ["run", "files", "work", "skills", "remote"],
        )
        self.namespace = {}
        local_run.setup(self.api)
        remote.setup(self.api)
        self.remote = remote.Remote()

    async def host(self, method: str, args: dict[str, object]) -> object:
        if self.host_override is not None:
            return await self.host_override(method, args)
        if method == "jobs.completed":
            self.notices.append(args)
            self.notice_event.set()
        return await daemon_host(method, args)

    def emit(self, message: dict[str, object]) -> None:
        self.events.append(message)
        if message.get("type") == "jobs":
            self.job_event.set()

    async def wait_for_jobs(self, ready: Callable[[], bool]) -> None:
        """Wait until a job notification satisfies the test's condition."""
        async with asyncio.timeout(5):
            while not ready():
                await self.job_event.wait()
                self.job_event.clear()

    async def connect(self, **kwargs: Any) -> remote.RemoteConnection:
        return await self.remote.connect(python=sys.executable, **kwargs)

    def reader_connection(
        self,
    ) -> tuple[remote.RemoteConnection, asyncio.StreamReader, asyncio.Future[Any]]:
        connection = remote.RemoteConnection({"host": "loopback"})
        stream = asyncio.StreamReader()
        connection._stdout = stream
        connection._handshake = self.loop.create_future()
        call = self.loop.create_future()
        connection._pending["call"] = call
        return connection, stream, call

    async def assert_reader_lost(
        self,
        connection: remote.RemoteConnection,
        call: asyncio.Future[Any],
        *,
        cancel: bool = False,
    ) -> None:
        reader = self.loop.create_task(connection._read_frames())
        if cancel:
            await asyncio.sleep(0)
            reader.cancel()
            with pytest.raises(asyncio.CancelledError):
                await asyncio.wait_for(reader, 1)
        else:
            await asyncio.wait_for(reader, 1)
        assert connection._handshake is not None
        with pytest.raises(remote.RemoteBootError):
            await asyncio.wait_for(connection._handshake, 1)
        with pytest.raises(remote.RemoteLost):
            await asyncio.wait_for(call, 1)
        assert connection.closed

    async def job_book(self, **request: Any) -> dict[str, Any]:
        """What the daemon's job_list or job_read gets back with only this
        plugin's jobs in the book."""
        answers = []
        with (
            patch.object(albedo_cells, "JOB_VIEWS", [remote.view_jobs]),
            patch.object(albedo_cells, "send", answers.append),
        ):
            message = albedo_protocol.parse_incoming({"id": "ask", **request})
            assert message["type"] == "job_read" or message["type"] == "job_list"
            await albedo_cells.serve_job_view(message)
        [answer] = answers
        for record in answer.get(
            "jobs", [answer.get("job")] if "job" in answer else []
        ):
            assert set(record) - {"source"} == BOOK_FIELDS, record
            assert record["state"] in ("running", "exited")
        return answer


async def _an_idle_connection_closes_its_channel_and_reader(fx: Kernel) -> None:
    with patch.dict(os.environ, {"ALBEDO_REMOTE_IDLE_SECONDS": "1"}):
        connection = await fx.connect(modules=["run"])
    fx.add_cleanup(connection.close)
    assert connection._idle_watch is not None
    await asyncio.wait_for(asyncio.shield(connection._idle_watch), 10)
    assert connection.closed
    assert connection not in remote.connections
    assert connection._process is not None
    assert connection._process.returncode is not None
    with pytest.raises(remote.RemoteError, match="minutes idle.*connect again"):
        connection.run("echo", "do not run")


def test_cancelling_a_handoff_waits_for_the_owners_decision() -> None:
    async def check() -> None:
        visit = remote.RemoteConnection({"host": "box", "remote_cwd": "/work"})
        visit._visit = "test"
        remote.connections.append(visit)
        deciding = asyncio.Event()
        answer = asyncio.Event()

        async def refuse(workspace: str, claim: str) -> None:
            deciding.set()
            await answer.wait()
            raise remote.RemoteError("refused")

        caller = asyncio.create_task(visit._handoff(refuse))
        await deciding.wait()
        caller.cancel()
        with pytest.raises(asyncio.CancelledError):
            await caller
        with pytest.raises(remote.RemoteError, match="handoff"):
            visit.touch()
        answer.set()
        await asyncio.sleep(0)
        visit.touch()
        assert not visit.closed
        await visit.close()

    with Kernel() as fx:
        fx.run(check())


def test_an_idle_connection_closes_its_channel_and_reader() -> None:
    with Kernel() as fx:
        fx.run(_an_idle_connection_closes_its_channel_and_reader(fx))


async def _reader_exits_fail_handshake_and_calls(fx: Kernel) -> None:
    frames = [
        [],
        None,
        {},
        {"type": "unknown"},
        {"type": "ready", "pid": True, "pgid": None, "leader": None},
        {"type": "startup_error"},
        {"type": "invoked", "id": "call", "ok": 1, "value": None},
        {"type": "invoked", "id": "call", "ok": True},
        {"type": "invoked", "id": [], "ok": True, "value": None},
        {"type": "invoked", "id": "call", "ok": False, "error": []},
        {
            "type": "invoked",
            "id": "call",
            "ok": False,
            "error": {"ename": "Error", "evalue": "bad", "traceback": [1]},
        },
        {"type": "invoked", "id": "call", "ok": True, "handle": 1},
        {"type": "invoked", "id": "call", "ok": True, "handle": "h", "state": []},
        {"type": "mirror", "handle": "h", "exit_code": True},
        {"type": "mirror", "handle": "h", "timed_out": 1},
        {"type": "introspected", "id": "call", "names": [], "handles": [None]},
        {"type": "call", "id": "x", "method": "work.list", "args": []},
        {"type": "trace", "id": []},
        {"type": "cleanup", "module": None},
        {"type": "job_stop", "id": "x", "ok": 1},
    ]
    payloads = [json.dumps(frame).encode() for frame in frames] + [b"{bad json"]
    wires = [struct.pack(">I", len(data)) + data for data in payloads]
    wires += [struct.pack(">I", remote.MAX_FRAME + 1), b"", b"\x00\x00"]
    for wire in wires:
        connection, stream, call = fx.reader_connection()
        stream.feed_data(wire)
        stream.feed_eof()
        await fx.assert_reader_lost(connection, call)


def test_reader_exits_fail_handshake_and_calls() -> None:
    with Kernel() as fx:
        fx.run(_reader_exits_fail_handshake_and_calls(fx))


def test_uv_staging_when_ssh_loses_remote_exit_status() -> None:
    with Kernel() as fx:
        # Some SSH routes return success even when the remote test -x failed.
        ssh = Path(fx.home) / "ssh"
        ssh.write_text(f'#!/bin/sh\n"{FAKE_SSH}" "$@"\nexit 0\n')
        ssh.chmod(0o755)
        data = io.BytesIO()
        payload = b"#!/bin/sh\necho staged-uv\n"
        with tarfile.open(fileobj=data, mode="w:gz") as archive:
            member = tarfile.TarInfo("uv-x86_64-unknown-linux-musl/uv")
            member.size = len(payload)
            archive.addfile(member, io.BytesIO(payload))
        with (
            patch.dict(os.environ, {"PATH": fx.home + os.pathsep + os.environ["PATH"]}),
            patch.object(
                albedo_uv, "latest_release", side_effect=["1.2.3", "1.2.3", "1.2.4"]
            ),
            patch.object(albedo_uv, "archive", return_value=data.getvalue()) as fetch,
        ):
            for release in ("1.2.3", "1.2.3", "1.2.4"):
                path = albedo_ssh.ensure_uv("loopback", "Linux", "x86_64", fx.home)
                assert release in Path(path).parts
                assert subproc.check_output([path]) == b"staged-uv\n"
            assert fetch.call_count == 2


def test_static_remote_renderer_stages_where_view_looks() -> None:
    with Kernel() as fx:
        assets = Path(fx.home) / "assets" / "linux-x86_64"
        assets.mkdir(parents=True)
        binary = assets / "albedo-render"
        binary.write_text("#!/bin/sh\necho staged-renderer\nexit 0\n" + " " * (8 << 20))
        binary.chmod(0o755)
        with patch.dict(
            os.environ, {"ALBEDO_RENDER_REMOTE": str(Path(fx.home) / "assets")}
        ):
            tracemalloc.start()
            try:
                link = albedo_ssh.stage_renderer("loopback", "Linux", "x86_64", fx.home)
                _, peak = tracemalloc.get_traced_memory()
            finally:
                tracemalloc.stop()
            assert peak < binary.stat().st_size // 2
            expected = f"{fx.home}/.albedo-remote/bin/albedo-render"
            assert link == expected
            assert Path(expected).is_symlink()
            assert subproc.check_output([expected]) == b"staged-renderer\n"
            digest = hashlib.sha256(binary.read_bytes()).hexdigest()[:16]
            staged = (
                Path(fx.home) / ".albedo-remote" / "render" / digest / "albedo-render"
            )
            assert Path(expected).resolve() == staged.resolve()
            # A reconnect reuses the content-addressed copy.
            assert (
                albedo_ssh.stage_renderer("loopback", "Linux", "x86_64", fx.home)
                == expected
            )
            assert albedo_ssh.renderer_asset("Darwin", "arm64") is None
            arm = Path(fx.home) / "assets" / "linux-aarch64"
            arm.mkdir()
            (arm / "albedo-render").write_text("#!/bin/sh\nexit 0\n")
            (arm / "albedo-render").chmod(0o755)
            assert albedo_ssh.renderer_asset("Linux", "arm64") == arm / "albedo-render"
            import gzip
            from compression import zstd

            sample = b"renderer-bytes" * 1000
            with albedo_ssh.compress_for(io.BytesIO(sample), "gzip -dc") as payload:
                assert gzip.decompress(payload.read()) == sample
            with albedo_ssh.compress_for(io.BytesIO(sample), "zstd -dc") as payload:
                assert zstd.decompress(payload.read()) == sample
            with albedo_ssh.compress_for(io.BytesIO(sample), "cat") as payload:
                assert payload.read() == sample
            assert albedo_ssh.remote_decompressor("loopback") in (
                "zstd -dc",
                "gzip -dc",
                "cat",
            )


async def _cancellation_and_unexpected_reader_errors_fail_futures(fx: Kernel) -> None:
    connection, _, call = fx.reader_connection()
    await fx.assert_reader_lost(connection, call, cancel=True)
    connection, stream, call = fx.reader_connection()
    stream.set_exception(RuntimeError("unexpected read failure"))
    await fx.assert_reader_lost(connection, call)


def test_cancellation_and_unexpected_reader_errors_fail_futures() -> None:
    with Kernel() as fx:
        fx.run(_cancellation_and_unexpected_reader_errors_fail_futures(fx))


async def _ignored_events_and_extra_fields_allow_a_following_reply(fx: Kernel) -> None:
    connection, stream, call = fx.reader_connection()
    frames = [
        {"type": "trace", "id": "cell", "trace": None},
        {"type": "done", "id": "cell", "unused": []},
        {"type": "cleanup", "module": "plugin", "failures": None},
        {"type": "ready", "pid": 1, "pgid": None, "leader": None, "extra": []},
        {
            "type": "invoked",
            "id": "call",
            "ok": True,
            "value": [None, True, {"x": 1}],
            "extra": [],
        },
    ]
    for frame in frames:
        data = json.dumps(frame).encode()
        stream.feed_data(struct.pack(">I", len(data)) + data)
    stream.feed_eof()
    await asyncio.wait_for(connection._read_frames(), 1)
    assert (await call)["value"] == [None, True, {"x": 1}]
    assert connection._handshake is not None
    assert (await connection._handshake)["type"] == "ready"


def test_ignored_events_and_extra_fields_allow_a_following_reply() -> None:
    with Kernel() as fx:
        fx.run(_ignored_events_and_extra_fields_allow_a_following_reply(fx))


def test_host_defaults_preserve_target_precedence() -> None:
    with Kernel() as fx:
        defaults = {
            "host": "settings-host",
            "remoteCwd": "/remote",
            "python": "python-custom",
        }
        fx.stack.enter_context(
            patch.object(
                remote._STATE, "api", replace(fx.api, host_now=lambda *_: defaults)
            )
        )
        assert remote.resolve()["host"] == "loopback"
        remote.remote.configure("configured:/configured")
        assert remote.resolve()["host"] == "configured"
        assert remote.resolve("explicit:/path", "/override", "python-explicit") == {
            "host": "explicit",
            "remote_cwd": "/override",
            "python": "python-explicit",
        }
        # ssh takes a URI target with a port; its path is the remote cwd
        assert remote.parse_target("ssh://me@box:2222/srv/app") == {
            "host": "ssh://me@box:2222",
            "remote_cwd": "/srv/app",
        }
        assert remote.parse_target("ssh://box:2222") == {
            "host": "ssh://box:2222",
            "remote_cwd": None,
        }


async def _workspace_python_sees_host_packages_after_locked_packages(
    fx: Kernel,
) -> None:
    def prepare_workspace() -> tuple[Path, Path]:
        workspace = Path(fx.workspace, "working directory")
        workspace.mkdir()
        host_env = workspace / "host venv"
        subproc.run(
            ["uv", "venv", "--python", sys.executable, str(host_env)],
            check=True,
            capture_output=True,
        )
        host_python = host_env / "bin/python"
        site = Path(
            subproc.check_output(
                [
                    host_python,
                    "-c",
                    "import sysconfig; print(sysconfig.get_path('purelib'))",
                ],
                text=True,
            ).strip()
        )
        (site / "host_only.py").write_text("value = 'from selected venv'\n")
        (site / "dill.py").write_text("raise RuntimeError('unlocked host dill')\n")
        extra_site = workspace / "nix packages" / "site-packages"
        extra_site.mkdir(parents=True)
        (extra_site / "nix_only.py").write_text(
            "value = 'from another site directory'\n"
        )
        (site / "nix_paths.pth").write_text(
            f"import site; site.addsitedir({str(extra_site)!r})\n"
        )
        return workspace, workspace.resolve()

    workspace, resolved_workspace = await asyncio.to_thread(prepare_workspace)
    candidate = "./host venv/bin/python"
    rem = await fx.remote.connect(python=candidate, remote_cwd=str(workspace))
    fx.add_cleanup(rem.close)
    assert rem.degraded is None
    result = await asyncio.to_thread(
        albedo_ssh.probe, "loopback", candidate=candidate, remote_cwd=str(workspace)
    )
    assert result["state"] == "ready", result
    job = rem.run(
        str(result["executable"]),
        "-c",
        "import os, dill, host_only, nix_only; "
        "print(os.getcwd(), host_only.value, nix_only.value, "
        "dill.__file__, sep=chr(10))",
    )
    await job
    cwd, host_value, extra_value, dill_file = job.tail().splitlines()
    assert Path(cwd) == resolved_workspace
    assert host_value == "from selected venv"
    assert extra_value == "from another site directory"
    env = Path(str(result["executable"])).parents[1]
    assert Path(dill_file).is_relative_to(env), dill_file


def test_workspace_python_sees_host_packages_after_locked_packages() -> None:
    with Kernel() as fx:
        fx.run(_workspace_python_sees_host_packages_after_locked_packages(fx))


async def _ambient_pythonpath_keeps_project_imports_behind_locked_dill(
    fx: Kernel,
) -> None:
    ambient = Path(fx.workspace, "ambient")
    package = ambient / "ambient_fixture"
    package.mkdir(parents=True)
    (ambient / "dill.py").write_text("raise RuntimeError('ambient dill was loaded')\n")
    (package / "check.py").write_text(
        "from pathlib import Path\n"
        "import sys, dill\n"
        "def setup(api):\n"
        "    assert Path(dill.__file__).is_relative_to(sys.prefix), dill.__file__\n"
        "    return {}\n"
    )
    with patch.dict(os.environ, PYTHONPATH=str(ambient), UV_LINK_MODE="symlink"):
        rem = await fx.connect(modules=["run", "ambient_fixture.check"])
        fx.add_cleanup(rem.close)
        assert rem.degraded is None
        job = rem.run("printenv", "PYTHONPATH")
        await job
        assert job.tail().strip() == str(ambient)


def test_ambient_pythonpath_keeps_project_imports_behind_locked_dill() -> None:
    with Kernel() as fx:
        fx.run(_ambient_pythonpath_keeps_project_imports_behind_locked_dill(fx))


async def _previous_healthy_interpreter_is_reused_without_uv_lookup(fx: Kernel) -> None:
    workspace = Path(fx.workspace)
    venvs = [workspace / name for name in ("first", "second")]
    for venv in venvs:
        await asyncio.to_thread(
            subprocess.run,
            ["uv", "venv", "--python", sys.executable, str(venv)],
            check=True,
            capture_output=True,
        )
    candidate = workspace / "selected-python"

    def select(venv: Path) -> None:
        candidate.write_text(f'#!/bin/sh\nexec "{venv}/bin/python" "$@"\n')
        candidate.chmod(0o755)

    def probe() -> dict[str, object]:
        return albedo_ssh.probe("loopback", candidate=str(candidate))

    select(venvs[0])
    first = probe()
    assert first["state"] == "ready", first
    select(venvs[1])
    second = probe()
    assert second["state"] == "ready", second
    assert first["executable"] != second["executable"]
    select(venvs[0])
    with patch.object(
        albedo_ssh, "ensure_uv", side_effect=OSError("uv unavailable")
    ) as ensure:
        warm = await asyncio.gather(*(asyncio.to_thread(probe) for _ in range(3)))
    ensure.assert_not_called()
    for result in warm:
        assert result["state"] == "ready", result
        assert result["executable"] == first["executable"]


def test_previous_healthy_interpreter_is_reused_without_uv_lookup() -> None:
    with Kernel() as fx:
        fx.run(_previous_healthy_interpreter_is_reused_without_uv_lookup(fx))


async def _explicit_missing_python_or_cwd_explains_degraded_boot(fx: Kernel) -> None:
    cases = [
        (
            "./missing-python",
            fx.workspace,
            "requested remote Python './missing-python'",
        ),
        (
            sys.executable,
            str(Path(fx.workspace, "missing cwd")),
            "cannot enter remote working directory",
        ),
    ]
    for python, cwd, expected in cases:
        with contextlib.redirect_stdout(io.StringIO()) as output:
            rem = await fx.remote.connect(python=python, remote_cwd=cwd)
        fx.add_cleanup(rem.close)
        assert rem.degraded is not None
        assert expected in output.getvalue()


def test_explicit_missing_python_or_cwd_explains_degraded_boot() -> None:
    with Kernel() as fx:
        fx.run(_explicit_missing_python_or_cwd_explains_degraded_boot(fx))


def test_failed_repair_reports_uv_error_and_preserves_previous_environment() -> None:
    with Kernel() as fx:

        def probe() -> dict[str, object]:
            return albedo_ssh.probe("loopback", candidate=sys.executable)

        first = probe()
        assert first["state"] == "ready", first
        previous = Path(str(first["executable"])).parents[1]
        # An interrupted or damaged publication can leave a launcher and a
        # marker while the locked package itself is unusable.
        dill = next(previous.glob("lib*/python*/site-packages/dill/__init__.py"))
        dill.rename(dill.with_suffix(".broken"))
        executable = shutil.which("uv")
        if executable is None:
            raise RuntimeError("loopback SSH tests need the development shell's uv")
        uv = Path(fx.home, "uv-fails-sync")
        uv.write_text(
            "#!/bin/sh\n"
            'if [ "$1" = sync ]; then '
            'echo "fixture wheel unavailable" >&2; exit 42; fi\n'
            f'exec {shlex.quote(executable)} "$@"\n',
            encoding="utf-8",
        )
        uv.chmod(0o755)
        with patch.object(albedo_ssh, "ensure_uv", return_value=str(uv)):
            failed = probe()
        assert failed["state"] == "unsupported", failed
        assert "uv sync exited with status 42" in str(failed["detail"])
        assert "fixture wheel unavailable" in str(failed["detail"])

        repaired = probe()
        assert repaired["state"] == "ready", repaired
        assert repaired["executable"] != first["executable"]
        assert (previous / "bin/python").exists()
        assert dill.with_suffix(".broken").exists()
        assert probe()["executable"] == repaired["executable"]


async def _a_host_that_needs_a_sign_in_names_the_command_for_it(fx: Kernel) -> None:
    locked = Path(tempfile.mkdtemp(prefix="albedo-locked-ssh-")) / "ssh"
    locked.write_text(
        "#!/bin/sh\necho 'box: Permission denied (publickey).' >&2\nexit 255\n",
        encoding="utf-8",
    )
    locked.chmod(0o755)
    with (
        patch.object(remote, "ssh_base", lambda target: [str(locked)]),
        pytest.raises(remote.RemoteError) as raised,
    ):
        await fx.connect(host="ssh://box:2222")
    message = str(raised.value)
    assert "needs a person to sign in" in message
    assert "ssh -M -fN -o ControlPath=" in message
    assert " ssh://box:2222`" in message


def test_a_host_that_needs_a_sign_in_names_the_command_for_it() -> None:
    with Kernel() as fx:
        fx.run(_a_host_that_needs_a_sign_in_names_the_command_for_it(fx))


def test_connection_identity_includes_cwd_user_python_and_modules() -> None:
    def dial(target: dict[str, str | None], *_: object) -> remote.RemoteConnection:
        return remote.RemoteConnection(target)

    with Kernel() as fx, patch.object(remote, "_open", side_effect=dial):
        fx.add_cleanup(fx.remote.close_all)
        first = fx.run(fx.connect(host="alice@box:/work"))
        first._used_at = 0
        same = fx.run(fx.connect(host="alice@box", remote_cwd="/work"))
        assert same is first and first._used_at > 0
        fx.run(fx.connect(host="bob@box:/work"))
        fx.run(fx.connect(host="alice@box:/other"))
        fx.run(fx.remote.connect("alice@box:/work", python="/other/python"))
        fx.run(fx.connect(host="alice@box:/work", modules=[]))
        assert len(fx.remote.connections()) == 5


async def _concurrent_visits(fx: Kernel) -> None:
    started, ready = asyncio.Event(), asyncio.Event()

    async def dial(
        target: dict[str, str | None], *_: object
    ) -> remote.RemoteConnection:
        started.set()
        await ready.wait()
        return remote.RemoteConnection(target)

    with patch.object(remote, "_open", side_effect=dial) as opening:
        first = asyncio.create_task(fx.connect())
        other = asyncio.create_task(fx.connect())
        await started.wait()
        first.cancel()
        with pytest.raises(asyncio.CancelledError):
            await first
        ready.set()
        connection = await other
        assert await fx.connect() is connection
        opening.assert_awaited_once()
        await fx.remote.close_all()
        assert connection.closed

        for shutdown in (False, True):
            started.clear()
            ready.clear()
            last = asyncio.create_task(fx.connect())
            await started.wait()
            if shutdown:
                await fx.remote.close_all()
            else:
                last.cancel()
            with pytest.raises(asyncio.CancelledError):
                await last
            assert not fx.remote.connections()


def test_cancel_boot_only_after_last_waiter_or_shutdown() -> None:
    with Kernel() as fx:
        fx.run(_concurrent_visits(fx))


async def _reconnect(fx: Kernel) -> None:
    fx.add_cleanup(fx.remote.close_all)
    degraded, first, second, third = [
        remote.RemoteConnection({"host": "loopback"}) for _ in range(4)
    ]
    degraded.degraded = remote.RemoteBootError("python unavailable")
    attempts = [remote.RemoteError("offline"), degraded, first, second, third]
    with patch.object(remote, "_open", side_effect=attempts):
        with pytest.raises(remote.RemoteError, match="offline"):
            await fx.connect()
        assert await fx.connect() is degraded
        assert await fx.connect() is first
        assert not degraded.closed
        first._lost()
        assert await fx.connect() is second
        closing = asyncio.create_task(second.close(), eager_start=True)
        assert await fx.connect() is third
        await closing
        second._lost()
        assert await fx.connect() is third


def test_retry_after_failure_degradation_loss_and_close() -> None:
    with Kernel() as fx:
        fx.run(_reconnect(fx))


async def _connect_boots_the_kernel_and_answers_every_tool(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    assert "kernel" in repr(rem)
    assert await fx.connect(host="loopback", modules=remote.default_modules()) is rem
    names = (await rem.tools())["names"]
    assert isinstance(names, list)
    assert "run" in names

    text = await rem.files.read("/etc/hosts")
    assert isinstance(text, str)

    # The call is synchronous like local run; the reference settles on await.
    job = rem.run(
        sys.executable,
        "-c",
        "import time; print('loopback-echo', flush=True); time.sleep(0.2)",
    )
    assert isinstance(job, remote.RemoteRef)
    assert "pending" in repr(job)
    assert job.poll() is None
    assert job.tail() == ""
    awaited = await job
    assert awaited is job
    assert job.poll() == 0
    assert job.exit_code == 0
    assert job.returncode == 0  # subprocess's spelling answers too
    assert not job.timed_out
    assert job.duration is not None
    assert job.duration >= 0.2
    assert job.tail() == "loopback-echo\n"
    assert job.id is not None
    assert "tail" in dir(job)  # dir() mixes local and mirrored names
    ending = await job.stop  # awaiting an uncalled method runs it
    assert ending.gone


def test_paired_name_and_uri_share_one_kernel_and_do_not_use_ssh() -> None:
    async def exercise(fx: Kernel, home: Path, cwd: Path) -> None:
        connect = fx.remote.connect
        async with paired(home, Path(fx.workspace)) as peer:
            rem, other = await asyncio.gather(
                connect("box", remote_cwd=fx.workspace),
                connect(f"iroh://box{fx.workspace}"),
            )
            try:
                assert rem is other
                assert peer.boots == 1
                pinned = f"iroh://{'a' * 64}{cwd}"
                assert rem.workspace == pinned
                subset = await connect("box", remote_cwd=fx.workspace, modules=["run"])
                try:
                    assert peer.boots == 2 and subset is not rem
                    assert await subset.run("pwd").text() == str(cwd) + "\n"
                finally:
                    await subset.close()
                await asyncio.wait_for(peer.stopped.wait(), 5)
                peer.stopped.clear()
                assert await rem.run("pwd").text() == str(cwd) + "\n"
                data = bytes(range(256)) * 1024
                await rem.write("blob", data)
                assert await other.read("blob") == data
                names = (await rem.tools())["names"]
                assert isinstance(names, list) and "files" in names
                (home / "iroh/peers/box/id").write_text("b" * 64)
                assert rem.workspace == pinned
            finally:
                await rem.close()
            with pytest.raises(remote.RemoteError, match="live remote kernel"):
                _ = rem.workspace
            await asyncio.wait_for(peer.stopped.wait(), 5)
        with pytest.raises(remote.RemoteError, match="visit failed"):
            await connect("box")
        with pytest.raises(remote.RemoteError, match="no paired machine"):
            await connect("iroh://unknown")
        assert remote.resolve("ssh://box")["host"] == "ssh://box"

    with (
        Kernel() as fx,
        tempfile.TemporaryDirectory(dir="/tmp") as short,
        patch.dict(os.environ, {"ALBEDO_HOME": short}),
        patch.object(remote, "ssh_run", side_effect=AssertionError("unexpected SSH")),
    ):
        fx.run(exercise(fx, Path(short), Path(fx.workspace).resolve()))


def test_connect_boots_the_kernel_and_answers_every_tool() -> None:
    with Kernel() as fx:
        fx.run(_connect_boots_the_kernel_and_answers_every_tool(fx))


@pytest.mark.parametrize("read_during_retry", [True, False])
def test_fallback_retries_leave_no_notice_after_read(read_during_retry: bool) -> None:
    async def exercise(fx: Kernel) -> None:
        stored: set[str] = set()
        attempts: list[str] = []
        posted = asyncio.Event()

        async def host(method: str, args: dict[str, Any]) -> None:
            if method == "jobs.withdraw":
                stored.difference_update(args["keys"])
                return
            assert method == "jobs.completed"
            attempts.append(args["key"])
            stored.add(args["key"])
            if len(attempts) == 1:
                posted.set()
                raise FakeHostError("unknown", "reply lost after commit")

        rem = remote.RemoteConnection({"host": "loopback"})
        rem.degraded = remote.RemoteBootError("command mode")
        fx.host_override = host
        with patch.object(remote_commands, "NOTICE_RETRY", 0):
            job = rem.run("true")
            async with asyncio.timeout(10):
                await posted.wait()
                if read_during_retry:
                    job.tail()
                assert job._announcer is not None
                await job._announcer
                await job
                await local_run.notices.withdraw()
        assert len(attempts) == (1 if read_during_retry else 2)
        assert not stored

    with Kernel() as fx:
        fx.run(exercise(fx))


async def _a_job_awaited_here_does_not_wake_the_session(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    # The await crosses a round trip after the call's own reply; over a slow
    # link a quick job is done by then, and its wake must not reach the
    # idle session a backgrounded cell's waiting loop leaves behind.
    send = rem._send
    wake = rem._wake
    tried_to_wake = asyncio.Event()

    async def delayed_await(frame: dict[str, Any]) -> None:
        if frame.get("await"):
            await asyncio.wait_for(tried_to_wake.wait(), 5)
        await send(frame)

    async def record_wake(args: dict[str, Any]) -> object:
        result = await wake(args)
        tried_to_wake.set()
        return result

    with (
        patch.object(rem, "_send", delayed_await),
        patch.object(rem, "_wake", record_wake),
    ):
        job = rem.run("true")
        await job
    assert job.exit_code == 0
    rem.run("echo", "left-unread")
    await asyncio.wait_for(fx.notice_event.wait(), 5)
    [notice] = fx.notices
    assert [fact["command"] for fact in notice["jobs"]] == ["echo left-unread"]
    # That job lives in the remote kernel's jobs, not the model's.
    assert "rem.output.read(" in notice["text"]
    assert "jobs[" not in notice["text"]


def test_a_job_awaited_here_does_not_wake_the_session() -> None:
    with Kernel() as fx:
        fx.run(_a_job_awaited_here_does_not_wake_the_session(fx))


async def _an_await_cut_short_leaves_the_job_waking_the_session(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    # A cell deadline cancels the await here; the interrupt must reach the
    # remote kernel's await too, or neither side ever sends the wake.
    send = rem._send
    dispatch = rem._dispatch
    sent_await: asyncio.Future[str] = fx.loop.create_future()
    cancelled = asyncio.Event()

    async def record_await(frame: dict[str, Any]) -> None:
        await send(frame)
        if frame.get("await"):
            sent_await.set_result(frame["id"])

    def record_cancel(frame: RemoteMessage) -> None:
        dispatch(frame)
        if (
            frame["type"] == "invoked"
            and frame.get("cancelled")
            and sent_await.done()
            and frame["id"] == sent_await.result()
        ):
            cancelled.set()

    async def wait_for_job(job: remote.RemoteRef) -> None:
        await job

    async with command_gate() as (program, connected), asyncio.timeout(5):
        job = rem.run(sys.executable, "-c", program)
        assert isinstance(job, remote.RemoteRef)
        child = await asyncio.shield(connected)
        with (
            patch.object(rem, "_send", record_await),
            patch.object(rem, "_dispatch", record_cancel),
        ):
            waiter = asyncio.create_task(wait_for_job(job))
            try:
                await asyncio.shield(sent_await)
                # This round trip lets the remote owner enter the await before
                # the interrupt races it.
                await rem.tools()
            finally:
                waiter.cancel()
            with pytest.raises(asyncio.CancelledError):
                await waiter
            await cancelled.wait()
        child.close()
        await fx.notice_event.wait()
    [notice] = fx.notices
    assert [fact["id"] for fact in notice["jobs"]] == [job.id]


def test_an_await_cut_short_leaves_the_job_waking_the_session() -> None:
    with Kernel() as fx:
        fx.run(_an_await_cut_short_leaves_the_job_waking_the_session(fx))


async def _a_call_that_fails_unawaited_says_so_on_its_reference(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    # Left to wake the session, a job that never started must not look
    # pending forever.
    job = rem.run("true", timeout=0)
    assert isinstance(job, remote.RemoteRef)
    assert job._task is not None
    async with asyncio.timeout(5):
        await asyncio.wait({job._task})
    assert "timeout is in seconds" in repr(job)
    with pytest.raises(remote.RemoteExecutionError, match="timeout is in seconds"):
        _ = job.id
    with pytest.raises(remote.RemoteExecutionError, match="timeout is in seconds"):
        await job


def test_a_call_that_fails_unawaited_says_so_on_its_reference() -> None:
    with Kernel() as fx:
        fx.run(_a_call_that_fails_unawaited_says_so_on_its_reference(fx))


async def _rejected_job(fx: Kernel) -> None:
    rem = await fx.connect(modules=["run"])
    fx.add_cleanup(rem.close)
    job = rem.run("cat", stdin=Path("note.txt"))
    assert isinstance(job, remote.RemoteRef)
    with pytest.raises(remote.RemoteError) as chained:
        await job.text()
    with pytest.raises(remote.RemoteError) as direct:
        await job
    assert str(chained.value) == str(direct.value)


def test_job_methods_report_the_original_encoding_error() -> None:
    with Kernel() as fx:
        fx.run(_rejected_job(fx))


async def _a_file_larger_than_a_command_line_writes_and_reads_back(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    # Past macOS's whole ARG_MAX and Linux's 128 KiB per argument, so the
    # text must travel on stdin rather than in the remote command.
    content = "".join(f"line {index} ü\n" for index in range(150_000))
    await rem.write("big.lock", content)
    assert (
        await asyncio.to_thread(Path(fx.workspace, "big.lock").read_text)
    ) == content
    assert (await rem.read("big.lock")) == content


def test_a_file_larger_than_a_command_line_writes_and_reads_back() -> None:
    with Kernel() as fx:
        fx.run(_a_file_larger_than_a_command_line_writes_and_reads_back(fx))


async def _binary_stdin_and_bytes_writes_cross_intact(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    # Vent 9: bytes arguments crossed as {"__bytes__": b64} markers that
    # the remote kernel passed through as dicts, so run(..., stdin=b"...")
    # refused its own stdin and rem.write(path, b"...") called .encode()
    # on bytes. Every byte value, so the round trip cannot pass by luck.
    payload = bytes(range(256)) * 64
    job = rem.run(
        sys.executable,
        "-c",
        "import hashlib, sys; d = sys.stdin.buffer.read();"
        "print(len(d), hashlib.sha256(d).hexdigest());"
        "open('sink.bin', 'wb').write(d)",
        stdin=payload,
    )
    await job
    assert job.exit_code == 0
    count, digest = job.tail().split()
    assert int(count) == len(payload)
    assert digest == hashlib.sha256(payload).hexdigest()
    assert (
        await asyncio.to_thread(Path(fx.workspace, "sink.bin").read_bytes)
    ) == payload
    blob = b"\x00\xff\xfe" + bytes(range(256))
    await rem.write("blob.bin", blob)
    assert (await asyncio.to_thread(Path(fx.workspace, "blob.bin").read_bytes)) == blob
    # A binary read decoded with errors="replace", so a PNG came back as
    # U+FFFD text and the model fell back to base64 through a capped read.
    assert (await rem.read("blob.bin")) == blob


def test_binary_stdin_and_bytes_writes_cross_intact() -> None:
    with Kernel() as fx:
        fx.run(_binary_stdin_and_bytes_writes_cross_intact(fx))


async def _awaiting_a_non_awaitable_remote_object_keeps_its_reference(
    fx: Kernel,
) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    # Vent 9: awaiting a call whose result is a live, non-awaitable object
    # (rem.browser.spawn() is the real case; a spawned Browser) made the
    # remote kernel `await` the settled object and raise TypeError, with
    # no handle back, so every retry leaked another process. The remote
    # jobs dict is the same shape: non-crossable, non-awaitable, retained.
    job = rem.run("echo", "vent-nine")
    live = await rem.jobs.copy()
    assert isinstance(live, remote.RemoteRef)
    assert "remote reference" in repr(live)
    found = await live.get(job.id)  # a method call on the live object
    assert found.exit_code == 0


def test_awaiting_a_non_awaitable_remote_object_keeps_its_reference() -> None:
    with Kernel() as fx:
        fx.run(_awaiting_a_non_awaitable_remote_object_keeps_its_reference(fx))


async def _an_unsettled_reference_argument_resolves_in_order(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    # Vent 9, the argument form: a reference still in flight crossed as
    # {"pending": id}, which the remote kernel passed through as a dict,
    # so run(..., stdin=<remote job>) saw stdin it refuses. It must
    # resolve to the producer's own object, like a pending target.
    producer = rem.run(sys.executable, "-c", "print('pending-arg-fed', flush=True)")
    consumer = rem.run("cat", stdin=producer)
    await consumer
    assert consumer.exit_code == 0
    assert consumer.tail().strip() == "pending-arg-fed"


def test_an_unsettled_reference_argument_resolves_in_order() -> None:
    with Kernel() as fx:
        fx.run(_an_unsettled_reference_argument_resolves_in_order(fx))


async def _session_tools_relay_to_this_daemon(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    items = await rem.work.list()
    assert isinstance(items, list)
    assert isinstance(items[0], dict)
    assert items[0]["title"] == "from-the-daemon"
    with pytest.raises(remote.RemoteExecutionError) as raised:
        await rem.work.get(99)
    assert raised.value.ename == "WorkError"


def test_session_tools_relay_to_this_daemon() -> None:
    with Kernel() as fx:
        fx.run(_session_tools_relay_to_this_daemon(fx))


async def _remote_jobs_pipe_and_read_lines_like_local_ones(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)

    def write_notes() -> None:
        Path(fx.workspace, "sub").mkdir()
        Path(fx.workspace, "sub", "notes.txt").write_text("b\na\nb\n", encoding="utf-8")

    await asyncio.to_thread(write_notes)
    producer = rem.run("cat", "notes.txt", cwd="sub")
    assert isinstance(producer, remote.RemoteRef)
    job = await producer.pipe("sort").pipe("uniq", "-c")
    assert job.exit_code == 0
    assert job.tail(lines=1).split() == ["2", "b"]
    assert (await job.head(lines=1)).split() == ["1", "a"]


def test_remote_jobs_pipe_and_read_lines_like_local_ones() -> None:
    with Kernel() as fx:
        fx.run(_remote_jobs_pipe_and_read_lines_like_local_ones(fx))


async def _a_whole_read_of_control_bytes_crosses_whole(fx: Kernel) -> None:
    # A whole read is at most 1 MiB, but JSON escapes a control byte to
    # six: 1 MiB of them was refused as over the remote result ceiling,
    # though the same read works locally.
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    job = rem.run(
        sys.executable,
        "-c",
        "import sys; sys.stdout.buffer.write(b'\\x00' * 1048575)",
    )
    await job
    assert (await job.read()) == "\x00" * 1048575


def test_a_whole_read_of_control_bytes_crosses_whole() -> None:
    with Kernel() as fx:
        fx.run(_a_whole_read_of_control_bytes_crosses_whole(fx))


async def _a_job_read_through_text_knows_how_it_ended(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    job = rem.run(sys.executable, "-c", "print('out'); raise SystemExit(3)")
    assert (await job.text(check=False)) == "out\n"
    assert job.exit_code == 3


def test_a_job_read_through_text_knows_how_it_ended() -> None:
    with Kernel() as fx:
        fx.run(_a_job_read_through_text_knows_how_it_ended(fx))


async def _a_cells_running_remote_jobs_are_named_for_its_cancel(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    previous_api = remote._STATE.api
    remote._STATE.api = replace(previous_api, cell=lambda: "cell-1")
    fx.add_cleanup(setattr, remote._STATE, "api", previous_api)
    job = rem.run("sleep", "30")
    await fx.wait_for_jobs(lambda: bool(remote.cell_jobs("cell-1")))
    [(_, command)] = remote.cell_jobs("cell-1")
    assert command.startswith("sleep 30 on "), command
    assert remote.cell_jobs("cell-2") == []
    await job.stop()


def test_a_cells_running_remote_jobs_are_named_for_its_cancel() -> None:
    with Kernel() as fx:
        fx.run(_a_cells_running_remote_jobs_are_named_for_its_cancel(fx))


async def _a_kernel_that_cannot_boot_degrades_with_a_warning(fx: Kernel) -> None:
    warning = io.StringIO()
    with contextlib.redirect_stdout(warning):
        rem = await fx.connect(modules=["definitely-not-a-module"])
    fx.add_cleanup(rem.close)
    assert "degraded" in repr(rem)
    assert (
        "for pipes or shell syntax use rem.shell('git log --oneline | rg fix')"
        in warning.getvalue()
    )
    await asyncio.to_thread(Path(fx.workspace, "sub").mkdir)
    parity = rem.run(
        sys.executable,
        "-c",
        "import os, sys; print(os.path.basename(os.getcwd()), "
        "os.environ['WHO'], sys.stdin.read())",
        cwd="sub",
        env={"WHO": "me"},
        stdin="fed",
    )
    await parity
    assert parity.tail() == "sub me fed\n"
    assert parity.head(lines=1) == "sub me fed\n"
    piped = await rem.shell("printf 'b\\na\\nb\\n' | sort | uniq -c", cwd="sub")
    assert piped.exit_code == 0
    assert piped.tail().split() == ["1", "a", "2", "b"]
    assert piped.command == "printf 'b\\na\\nb\\n' | sort | uniq -c"
    with pytest.raises(TypeError, match="stdin is text or bytes"):
        rem.shell("cat", stdin=piped)
    job = rem.run("echo", "degraded-echo")
    await job
    assert job.poll() == 0
    assert job.returncode == 0  # subprocess's spelling answers too
    assert job.duration is not None
    assert not job.timed_out
    assert job.tail() == "degraded-echo\n"
    with pytest.raises(AttributeError) as raised:
        _ = rem.files
    assert "degraded to ssh command mode" in str(raised.value)
    tools = await rem.tools()
    assert "degraded" in tools


def test_a_kernel_that_cannot_boot_degrades_with_a_warning() -> None:
    with Kernel() as fx:
        fx.run(_a_kernel_that_cannot_boot_degrades_with_a_warning(fx))


async def _stop_remote_job_routes_to_connection_and_resolves(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    job = rem.run(sys.executable, "-c", "import time; time.sleep(60)")
    await fx.wait_for_jobs(lambda: job.id in rem._live)
    assert job.id in rem._live
    result = await remote.stop_remote_job(job.id)
    assert result == {"ok": True}
    await fx.wait_for_jobs(lambda: job.id not in rem._live)
    assert job.id not in rem._live


def test_stop_remote_job_routes_to_connection_and_resolves() -> None:
    with Kernel() as fx:
        fx.run(_stop_remote_job_routes_to_connection_and_resolves(fx))


async def _remote_kernel_jobs_are_in_the_job_book(fx: Kernel) -> None:
    rem = await fx.connect()
    fx.add_cleanup(rem.close)
    previous_api = remote._STATE.api
    remote._STATE.api = replace(previous_api, cell=lambda: "cell-1")
    fx.add_cleanup(setattr, remote._STATE, "api", previous_api)
    done = rem.run("echo", "remote-book")
    await done
    running = rem.run("sleep", "30")
    await fx.wait_for_jobs(lambda: running.id in rem._live)
    listing = await fx.job_book(type="job_list")
    assert listing["ok"]
    jobs = {job["id"]: job for job in listing["jobs"]}
    assert jobs[running.id]["state"] == "running"
    assert jobs[done.id]["state"] == "exited"
    assert jobs[done.id]["exit_code"] == 0
    assert jobs[done.id]["command"] == "echo remote-book"
    page = await fx.job_book(type="job_read", job=done.id, limit=4000)
    assert page["text"] == "remote-book\n"
    assert page["job"]["id"] == done.id
    missing = await fx.job_book(type="job_read", job="a-local-job", limit=4000)
    assert missing["code"] == "not_found"
    await running.stop()


def test_remote_kernel_jobs_are_in_the_job_book() -> None:
    with Kernel() as fx:
        fx.run(_remote_kernel_jobs_are_in_the_job_book(fx))


async def _a_silent_host_never_holds_the_job_book(fx: Kernel) -> None:
    connection, stream, _ = fx.reader_connection()
    connection._stdin = cast("Any", SilentPipe())
    remote.connections.append(connection)
    reader = fx.loop.create_task(connection._read_frames())
    fx.add_cleanup(reader.cancel)
    start = {
        "type": "job_start",
        "id": "slow-job",
        "command": "make",
        "service": False,
    }
    data = json.dumps(start).encode()
    stream.feed_data(struct.pack(">I", len(data)) + data)
    await asyncio.sleep(0)
    used = connection._used_at
    with patch.object(remote, "VIEW_TIMEOUT", 0.2):
        listing = await asyncio.wait_for(fx.job_book(type="job_list"), 2)
        [job] = listing["jobs"]
        assert (job["id"], job["state"]) == ("slow-job", "running")
        page = await asyncio.wait_for(
            fx.job_book(type="job_read", job="slow-job", limit=4000), 2
        )
    assert page["code"] == "failed"
    assert "did not answer" in page["error"]
    assert connection._views == {}
    assert connection._used_at == used, "watching jobs is not using the link"


def test_a_silent_host_never_holds_the_job_book() -> None:
    with Kernel() as fx:
        fx.run(_a_silent_host_never_holds_the_job_book(fx))


async def _ssh_command_mode_jobs_are_in_the_job_book(fx: Kernel) -> None:
    rem = await fx.connect(modules=["definitely-not-a-module"])
    fx.add_cleanup(rem.close)
    running = rem.run(sys.executable, "-c", "import time; time.sleep(60)")
    done = rem.run("echo", "degraded-book")
    await done
    jobs = {j["id"]: j for j in (await fx.job_book(type="job_list"))["jobs"]}
    assert jobs[running.id]["state"] == "running"
    assert (jobs[done.id]["state"], jobs[done.id]["exit_code"]) == ("exited", 0)
    page = await fx.job_book(type="job_read", job=done.id, limit=4000)
    assert page["text"] == "degraded-book\n"
    await running.stop()


def test_ssh_command_mode_jobs_are_in_the_job_book() -> None:
    with Kernel() as fx:
        fx.run(_ssh_command_mode_jobs_are_in_the_job_book(fx))


async def _stop_remote_job_unknown_returns_none(fx: Kernel) -> None:
    result = await remote.stop_remote_job("unknown-id")
    assert result is None


def test_stop_remote_job_unknown_returns_none() -> None:
    with Kernel() as fx:
        fx.run(_stop_remote_job_unknown_returns_none(fx))


async def _lost_connection_clears_live_jobs_and_connections(fx: Kernel) -> None:
    connection, stream, call = fx.reader_connection()
    remote.connections.append(connection)
    start = {
        "type": "job_start",
        "id": "ghost-job",
        "command": "python3 /content/run.py",
        "service": False,
    }
    data = json.dumps(start).encode()
    stream.feed_data(struct.pack(">I", len(data)) + data)
    stream.feed_eof()
    await fx.assert_reader_lost(connection, call)
    assert connection._live == {}
    assert list(fx.remote.connections()) == []
    job_events = [e for e in fx.events if e.get("type") == "jobs"]
    assert [e["live"] for e in job_events] == [1, 0]
    assert job_events[-1]["items"] == []
    assert (await remote.stop_remote_job("ghost-job")) is None
    await asyncio.wait_for(fx.notice_event.wait(), 5)
    assert len(fx.notices) == 1, "a job lost with its connection must wake the session"
    [fact] = fx.notices[0]["jobs"]
    assert fact["id"] == "ghost-job"
    assert fact["summary"] == "connection lost, exit status unknown"
    assert fact["host"] == "loopback"
    assert "ghost-job" in fx.notices[0]["text"]


def test_lost_connection_clears_live_jobs_and_connections() -> None:
    with Kernel() as fx:
        fx.run(_lost_connection_clears_live_jobs_and_connections(fx))


async def _a_reference_on_a_lost_connection_says_so_instead_of_running(
    fx: Kernel,
) -> None:
    connection, stream, call = fx.reader_connection()
    reference = remote.RemoteRef(connection, handle="h")
    connection._mirrors["h"] = {
        "job": "ghost-job",
        "exit_code": None,
    }
    stream.feed_eof()
    await fx.assert_reader_lost(connection, call)
    with pytest.raises(remote.RemoteLost):
        reference.poll()


def test_a_reference_on_a_lost_connection_says_so_instead_of_running() -> None:
    with Kernel() as fx:
        fx.run(_a_reference_on_a_lost_connection_says_so_instead_of_running(fx))


async def _stop_remote_job_fallback_job_stops_locally(fx: Kernel) -> None:
    rem = await fx.connect(modules=["definitely-not-a-module"])
    fx.add_cleanup(rem.close)
    job = rem.run(sys.executable, "-c", "import time; time.sleep(60)")
    assert job.id in remote._STATE.command_jobs.active
    assert job.id in remote._STATE.command_jobs.live
    result = await remote.stop_remote_job(job.id)
    assert result == {"ok": True}
    assert "the remote command may still be running" in job.tail()
    assert job.id not in remote._STATE.command_jobs.active
    assert job.id not in remote._STATE.command_jobs.live


def test_stop_remote_job_fallback_job_stops_locally() -> None:
    with Kernel() as fx:
        fx.run(_stop_remote_job_fallback_job_stops_locally(fx))


async def _assert_fallback_retired(
    fx: Kernel, rem: remote.RemoteConnection, job: remote.FallbackJob
) -> dict[str, Any]:
    assert job.id not in remote._STATE.command_jobs.active
    assert job.id not in remote._STATE.command_jobs.live
    assert job.capture.finished
    assert job.duration is not None
    assert remote._collect_live_jobs() == []
    job_events = [e for e in fx.events if e.get("type") == "jobs"]
    assert job_events and job_events[-1]["live"] == 0
    assert (await remote.stop_remote_job(job.id)) is None
    assert rem._idle_delay(fx.loop.time() + 2 * rem._idle_seconds) == 0
    book = await fx.job_book(type="job_list")
    [entry] = [item for item in book["jobs"] if item["id"] == job.id]
    assert entry["state"] == "exited"
    assert entry["ended_at"] is not None
    return await fx.job_book(type="job_read", job=job.id, limit=4000)


async def _fallback_failed_spawn_retires_job_and_reports_launch_failure(
    fx: Kernel,
) -> None:
    rem = remote.RemoteConnection({"host": "loopback", "remote_cwd": None})
    rem.degraded = remote.RemoteBootError("command mode")
    previous_api = remote._STATE.api
    remote._STATE.api = replace(previous_api, cell=lambda: "cell-failed")
    fx.add_cleanup(setattr, remote._STATE, "api", previous_api)

    with patch.object(albedo_ssh, "base", lambda _target: ["/nonexistent/albedo-ssh"]):
        awaited = rem.run("true")
        assert isinstance(awaited, remote.FallbackJob)
        with pytest.raises(FileNotFoundError):
            await awaited
        page = await _assert_fallback_retired(fx, rem, awaited)
        assert "failed to launch" in page["text"]
        assert "FileNotFoundError" in page["text"]
        assert "may still be running" not in page["text"]
        assert remote.cell_jobs("cell-failed") == []
        assert fx.notices == []

        unawaited = rem.run("true")
        assert isinstance(unawaited, remote.FallbackJob)
        await asyncio.gather(unawaited._task, return_exceptions=True)
        assert unawaited._announcer is not None
        await unawaited._announcer
        await _assert_fallback_retired(fx, rem, unawaited)
    assert len(fx.notices) == 1
    assert "failed to launch" in fx.notices[0]["display"]
    assert "exit status unknown" not in fx.notices[0]["display"]
    assert "failed to launch" in fx.notices[0]["text"]
    assert "exit status unknown" not in fx.notices[0]["text"]
    with pytest.raises(FileNotFoundError):
        await unawaited


def test_fallback_failed_spawn_retires_job_and_reports_launch_failure() -> None:
    with Kernel() as fx:
        fx.run(_fallback_failed_spawn_retires_job_and_reports_launch_failure(fx))


async def _fallback_stdin_failure_closes_transport_and_keeps_unknown_outcome(
    fx: Kernel,
) -> None:
    rem = remote.RemoteConnection({"host": "loopback", "remote_cwd": None})
    rem.degraded = remote.RemoteBootError("command mode")
    real_exec = fx.loop.subprocess_exec
    acquired: list[asyncio.SubprocessTransport] = []

    class BrokenStdin(asyncio.WriteTransport):
        @override
        def write(self, data: bytes | bytearray | memoryview) -> None:
            raise BrokenPipeError("stdin pipe broke")

    async def exec_with_broken_stdin(*args: Any, **kwargs: Any) -> Any:
        transport, protocol = await real_exec(*args, **kwargs)
        acquired.append(transport)
        original_pipe = transport.get_pipe_transport

        def get_pipe(fd: int) -> Any:
            return BrokenStdin() if fd == 0 else original_pipe(fd)

        fx.stack.enter_context(patch.object(transport, "get_pipe_transport", get_pipe))
        return transport, protocol

    with patch.object(fx.loop, "subprocess_exec", exec_with_broken_stdin):
        job = rem.run("cat", stdin="hello")
        assert isinstance(job, remote.FallbackJob)
        with pytest.raises(BrokenPipeError, match="stdin pipe broke"):
            await job

    assert len(acquired) == 1
    assert acquired[0].is_closing()
    page = await _assert_fallback_retired(fx, rem, job)
    assert "the remote command may still be running" in page["text"]
    notice = job._notice()
    assert "exit status unknown" in str(notice["display"])
    assert "failed to launch" not in str(notice["display"])


def test_fallback_stdin_failure_closes_transport_and_keeps_unknown_outcome() -> None:
    with Kernel() as fx:
        fx.run(_fallback_stdin_failure_closes_transport_and_keeps_unknown_outcome(fx))


async def _fallback_cancellation_before_launch_retires_job(fx: Kernel) -> None:
    rem = remote.RemoteConnection({"host": "loopback", "remote_cwd": None})
    rem.degraded = remote.RemoteBootError("command mode")

    # Cancelled synchronously before _run ever starts executing.
    before_start = rem.run("true")
    assert isinstance(before_start, remote.FallbackJob)
    before_start._task.cancel()
    with pytest.raises(asyncio.CancelledError):
        await before_start
    page = await _assert_fallback_retired(fx, rem, before_start)
    assert "failed to launch" in page["text"]
    assert "failed to launch" in str(before_start._notice()["display"])


def test_fallback_cancellation_before_launch_retires_job() -> None:
    with Kernel() as fx:
        fx.run(_fallback_cancellation_before_launch_retires_job(fx))
