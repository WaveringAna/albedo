"""Regressions for remote FallbackJob.text(), write timeout scaling,
and NixOS Python discovery."""

import asyncio
import contextlib
import os
import shutil
import sys
import tempfile
from collections.abc import Generator
from pathlib import Path
from typing import Any
from unittest.mock import patch
from urllib.request import build_opener

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

import albedo_ssh
import hypothesis_profiles
import scratch
from albedo_api import HostError as FakeHostError
from albedo_plugins import remote
from albedo_plugins import run as local_run
from albedo_plugins.run import JobFailed
from fixtures.uv_release.uv_release_support import UvRelease

scratch.claim("harness")


def make_fake_ssh(directory: Path, path_override: str | None = None) -> str:
    script = directory / "ssh"
    override = f"export PATH={path_override!r}\n" if path_override is not None else ""
    script.write_text(
        "#!/bin/sh\n"
        "while [ $# -gt 0 ]; do\n"
        '  case "$1" in\n'
        "    -*) shift 2 ;;\n"
        "    *) break ;;\n"
        "  esac\n"
        "done\n"
        "shift\n"
        f"{override}"
        'exec sh -c "$*"\n'
    )
    script.chmod(0o755)
    return str(script)


async def noop_host(_method: str, _args: object) -> dict[str, object]:
    return {}


@contextlib.contextmanager
def fallback_connection() -> Generator[tuple[asyncio.AbstractEventLoop, Any]]:
    """A loop, and a degraded remote connection to this machine over a
    loopback ssh, beside the local run plugin on the same API."""
    with contextlib.ExitStack() as stack:
        home = tempfile.mkdtemp(prefix="albedo-rf-home-")
        ssh_dir = Path(tempfile.mkdtemp(prefix="albedo-rf-ssh-"))
        make_fake_ssh(ssh_dir)
        stack.enter_context(
            patch.dict(
                os.environ,
                {
                    "HOME": home,
                    "PATH": str(ssh_dir) + os.pathsep + os.environ["PATH"],
                    "ALBEDO_HOME": str(Path(home) / ".albedo"),
                    "ALBEDO_SSH": "loopback",
                    "SHELL": "/bin/sh",
                },
            )
        )
        stack.enter_context(patch("urllib.request._opener", build_opener(UvRelease())))
        loop = asyncio.new_event_loop()
        stack.callback(loop.close)
        from albedo_capture import Capture
        from fixtures.python_api import plugin_api

        api = plugin_api(
            loop,
            noop_host,
            FakeHostError,
            Capture,
            64 * 1024,
            lambda _event: None,
            lambda _close: None,
            lambda _cls: None,
            2,
            ["run", "files", "remote"],
        )
        remote.configured.clear()
        remote.connections.clear()
        local_run.setup(api)
        remote.setup(api)
        fallback = loop.run_until_complete(
            remote.Remote().connect(
                python=sys.executable, modules=["definitely-not-a-module"]
            )
        )
        assert fallback.degraded is not None
        stack.callback(lambda: loop.run_until_complete(fallback.close()))
        yield loop, fallback


def test_fallback_text_matches_local_job_contract() -> None:
    program = (
        "import sys; sys.stdout.write(sys.argv[1]); sys.stdout.flush(); "
        "sys.exit(int(sys.argv[2]))"
    )
    with fallback_connection() as (loop, fallback):

        @settings(max_examples=hypothesis_profiles.cases(10))
        @given(
            st.sampled_from(
                [
                    "plain\nlines\n",
                    "\x1b[31mred\x1b[0m\nprogress 1\rprogress 2\n",
                    "utf8 ümlaut\n",
                    "",
                ]
            ),
            st.integers(0, 5),
            st.booleans(),
        )
        def matches(payload: str, code: int, check: bool) -> None:
            async def run_both() -> dict[str, tuple[Any, ...]]:
                results: dict[str, tuple[Any, ...]] = {}
                for kind, start in (
                    ("local", local_run.run),
                    ("fallback", fallback.run),
                ):
                    job = start(sys.executable, "-c", program, payload, str(code))
                    pending = job.text(check=check)
                    sliced = job.text(check=check)[-6:]
                    rep = repr(pending)
                    try:
                        full = str(await pending)
                        part = str(await sliced)
                        results[kind] = ("ok", full, part, rep, job.exit_code)
                    except JobFailed as error:
                        results[kind] = (
                            "failed",
                            error.exit_code,
                            error.output,
                            type(error).__name__,
                            rep,
                        )
                return results

            seen = loop.run_until_complete(run_both())
            assert seen["fallback"] == seen["local"]

        matches()


def test_fallback_text_refuses_past_one_mib() -> None:
    with fallback_connection() as (loop, fallback):
        job = fallback.run(
            sys.executable, "-c", "import sys; sys.stdout.write('a' * 1048577)"
        )

        async def check() -> None:
            with pytest.raises(ValueError, match="1048576|1 MiB"):
                await job.text()

        loop.run_until_complete(check())


def test_fallback_text_handles_timeouts() -> None:
    with fallback_connection() as (loop, fallback):

        async def check() -> None:
            timed = fallback.shell(
                "printf 'partial\\n'; sleep 5",
                timeout=0.3,
            )
            with pytest.raises(JobFailed) as raised:
                await timed.text()
            assert "timed out" in str(raised.value)
            # The deadline must outlast the remote shell printing its first
            # line, which a busy machine stretches past any fixed wait: grow it
            # until the line arrived before the deadline did.
            text = ""
            for deadline in (0.3, 1, 3):
                unchecked = fallback.shell(
                    "printf 'partial\\n'; sleep 5",
                    timeout=deadline,
                )
                text = await unchecked.text(check=False)
                assert "deadline exceeded" in text
                if "partial" in text:
                    break
            assert "partial" in text

        loop.run_until_complete(check())


@contextlib.contextmanager
def ssh_home() -> Generator[str]:
    """A private home, with an ssh on PATH that runs its command here."""
    with contextlib.ExitStack() as stack:
        home = tempfile.mkdtemp(prefix="albedo-wt-home-")
        stack.callback(shutil.rmtree, home, ignore_errors=True)
        ssh_dir = Path(tempfile.mkdtemp(prefix="albedo-wt-ssh-"))
        stack.callback(shutil.rmtree, ssh_dir, ignore_errors=True)
        make_fake_ssh(ssh_dir)
        stack.enter_context(
            patch.dict(
                os.environ,
                {
                    "HOME": home,
                    "PATH": str(ssh_dir) + os.pathsep + os.environ["PATH"],
                    "ALBEDO_HOME": str(Path(home) / ".albedo"),
                    "SHELL": "/bin/sh",
                },
            )
        )
        yield home


@settings(max_examples=hypothesis_profiles.cases(20))
@given(st.integers(0, 512 * 1024 * 1024))
def test_transfer_timeout_is_bounded_and_scales_with_size(size: int) -> None:
    timeout = remote._transfer_timeout(size)
    assert timeout >= remote.COMMAND_TIMEOUT
    assert timeout <= remote.INVOKE_TIMEOUT
    if size <= 1024:
        assert timeout < remote.COMMAND_TIMEOUT + 1.0
    if size >= 32 * 1024 * 1024:
        assert timeout > remote.COMMAND_TIMEOUT


def test_large_write_scales_timeout_and_small_commands_stay_bounded() -> None:
    recorded: list[tuple[str, float, int | None]] = []

    async def fake_ssh_run(
        target: str,
        script: str,
        *,
        timeout: float | None = None,  # noqa: ASYNC109
        stdin: bytes | None = None,
    ) -> tuple[int | None, bytes, str]:
        effective = (
            remote._transfer_timeout(len(stdin) if stdin is not None else 0)
            if timeout is None
            else timeout
        )
        recorded.append((script, effective, len(stdin) if stdin is not None else None))
        return 0, b"", ""

    async def writes(home: str) -> None:
        conn = remote.RemoteConnection({"host": "loopback", "remote_cwd": home})
        # The plugin's loop is bound by its setup(), which this test skips.
        with (
            patch.object(remote, "ssh_run", fake_ssh_run),
            patch.object(remote, "loop", asyncio.get_running_loop(), create=True),
        ):
            await conn.write("small.txt", b"hi")
            await conn.write("big.bundle", b"x" * (32 * 1024 * 1024))
            await conn.write("explicit.bundle", b"x" * (32 * 1024 * 1024), timeout=42)
            await conn.read("small.txt")

    with ssh_home() as home:
        asyncio.run(writes(home))

    assert recorded[0][1] >= remote.COMMAND_TIMEOUT
    assert recorded[0][1] < remote.COMMAND_TIMEOUT + 1.0
    assert recorded[1][1] > remote.COMMAND_TIMEOUT
    assert recorded[2][1] == 42
    assert recorded[3][1] == remote.COMMAND_TIMEOUT


def test_ssh_run_defaults_and_honors_short_timeout() -> None:
    async def check() -> None:
        code, stdout, _ = await remote.ssh_run("loopback", "printf ok")
        assert (code, stdout) == (0, b"ok")
        with pytest.raises(remote.RemoteTimeout):
            await remote.ssh_run("loopback", "sleep 2", timeout=0.1)

    with ssh_home():
        asyncio.run(check())


class NixosHost:
    """A loopback ssh to a NixOS-shaped host with no python3 on its PATH."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self.home = root / "home"
        self.home.mkdir()
        self.remote_bin = root / "remote-bin"
        self.remote_bin.mkdir()
        # Expose standard POSIX tools, but NO python3 on PATH.
        for tool in (
            "sh",
            "uname",
            "mkdir",
            "mktemp",
            "tar",
            "gzip",
            "chmod",
            "touch",
            "mv",
            "rm",
            "cat",
            "grep",
            "test",
            "true",
            "pwd",
            "getconf",
            "nproc",
        ):
            found = shutil.which(tool)
            if found:
                target = self.remote_bin / tool
                if not target.exists():
                    target.symlink_to(found)
        self.login_shell = root / "loginsh"
        self.login_shell.write_text(
            '#!/bin/sh\nif [ "$1" = -l ]; then shift; fi\nexec /bin/sh "$@"\n'
        )
        self.login_shell.chmod(0o755)
        self.ssh_dir = root / "ssh-bin"
        self.ssh_dir.mkdir()
        make_fake_ssh(self.ssh_dir, path_override=str(self.remote_bin))
        self.nixos_marker = root / "etc_NIXOS"
        self.nixos_marker.write_text("")
        self.os_release = root / "os-release"
        self.os_release.write_text("ID=nixos\n")
        self.nix_store = root / "nix-store"
        self.nix_store.mkdir()
        self.sys_py = root / "sw-bin-python3"
        self.prof_py = root / "prof-bin-python3"

    def probe(self, **kwargs: Any) -> Any:
        with (
            patch.dict(
                os.environ,
                {
                    "HOME": str(self.home),
                    "PATH": str(self.ssh_dir) + os.pathsep + os.environ["PATH"],
                    "ALBEDO_HOME": str(self.home / ".albedo"),
                    "SHELL": str(self.login_shell),
                },
            ),
            patch("urllib.request._opener", build_opener(UvRelease())),
            patch.object(albedo_ssh, "NIXOS_MARKER", str(self.nixos_marker)),
            patch.object(albedo_ssh, "OS_RELEASE", str(self.os_release)),
            patch.object(albedo_ssh, "NIX_STORE_DIR", str(self.nix_store)),
            patch.object(albedo_ssh, "NIXOS_SYSTEM_PYTHON", str(self.sys_py)),
            patch.object(albedo_ssh, "NIX_PROFILE_PYTHON", str(self.prof_py)),
        ):
            return albedo_ssh.probe("loopback", **kwargs)


def test_prefers_nix_store_python_on_nixos_without_uv_python_install(
    tmp_path: Path,
) -> None:
    host = NixosHost(tmp_path)
    old_bin = host.nix_store / "aaaa-python3-3.9.18" / "bin"
    old_bin.mkdir(parents=True)
    (old_bin / "python3").write_text("#!/bin/sh\necho 3.9\n")
    (old_bin / "python3").chmod(0o755)
    good_bin = host.nix_store / "zzzz-python3-3.15.2" / "bin"
    good_bin.mkdir(parents=True)
    (good_bin / "python3").symlink_to(sys.executable)

    result = host.probe()
    assert result["state"] == "ready", result
    assert not (host.home / "installed").exists()


def test_uses_nix_fallback_when_store_has_no_python(tmp_path: Path) -> None:
    host = NixosHost(tmp_path)
    built = host.root / "nix-built-python"
    (built / "bin").mkdir(parents=True)
    (built / "bin" / "python3").symlink_to(sys.executable)
    nix_cmd = host.remote_bin / "nix"
    nix_cmd.write_text(f"#!/bin/sh\necho {str(built)!r}\n")
    nix_cmd.chmod(0o755)

    result = host.probe()
    assert result["state"] == "ready", result
    assert not (host.home / "installed").exists()


def test_prefers_system_python_path_before_nix_store(tmp_path: Path) -> None:
    host = NixosHost(tmp_path)
    Path(host.sys_py).symlink_to(sys.executable)

    result = host.probe()
    assert result["state"] == "ready", result
    assert not (host.home / "installed").exists()


def test_non_nixos_old_python_still_uses_uv_fallback(tmp_path: Path) -> None:
    host = NixosHost(tmp_path)
    host.nixos_marker.unlink()
    host.os_release.write_text("ID=ubuntu\n")
    old_py = host.remote_bin / "python3"
    old_py.write_text("#!/bin/sh\necho 3.9\n")
    old_py.chmod(0o755)

    result = host.probe()
    assert result["state"] == "ready", result
    assert (host.home / "installed").exists()


def test_explicit_missing_candidate_does_not_fall_back_to_nix_store(
    tmp_path: Path,
) -> None:
    host = NixosHost(tmp_path)
    good_bin = host.nix_store / "zzzz-python3-3.15.2" / "bin"
    good_bin.mkdir(parents=True)
    (good_bin / "python3").symlink_to(sys.executable)

    result = host.probe(candidate="./no-such-python")
    assert result["state"] == "unsupported", result
    assert "requested remote Python" in str(result["detail"])
