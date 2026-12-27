"""Human shell execution through the person's login shell, and a daemon crash
that interrupts a running command without replaying its effect.

The daemon keeps what only the assembled system shows: the login shell's
environment and crash durability. A command's group ending with the daemon's
SIGTERM is in `kernel_detach_test.py`. Receipt delivery, retries, paging,
capture bounds, and capture failure are in-process tests in
apps/albedo/test/albedo/session/turns/shell_delivery_test.gleam.
"""

import json
import os
import shlex
import shutil
import sys
from contextlib import ExitStack
from pathlib import Path
from types import TracebackType
from typing import Any, Self

from harness import (
    Albedo,
    Provider,
    operation_id,
    text,
    wait_until,
)


def python_command(source: str) -> str:
    return shlex.join([sys.executable, "-c", source])


def publish_pid_marker(name: str, value: str) -> str:
    """Build child Python source that publishes a complete PID marker."""
    temporary = name + ".tmp"
    return (
        f"Path({temporary!r}).write_text({value}); "
        f"Path({temporary!r}).replace({name!r}); "
    )


def process_running(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        stat = Path(f"/proc/{pid}/stat")
        return (
            not stat.exists()
            or stat.read_text(encoding="utf-8").rsplit(")", 1)[1].split()[0] != "Z"
        )
    except ProcessLookupError, FileNotFoundError:
        return False


class Shell:
    # Shell startup reads HOME and SHELL: every daemon needs a private environment.
    def __enter__(self) -> Self:
        self.stack = ExitStack()
        try:
            self.script = lambda _: text("reported")

            def dispatch(request: dict[str, Any]) -> Any:
                return self.script(request)

            self.provider = self.stack.enter_context(Provider(dispatch))

            def prepare(app: Albedo) -> None:
                app.daemon.env["HOME"] = str(app.home)
                bash = shutil.which("bash")
                assert bash is not None
                app.daemon.env["SHELL"] = bash
                for key in ("BASH_ENV", "ENV", "ZDOTDIR"):
                    app.daemon.env.pop(key, None)
                (app.home / ".bash_profile").write_text(
                    "export BANG_LOGIN_PROFILE=loaded\n"
                )

            self.app = self.stack.enter_context(
                Albedo(self.provider, protocol="responses", prepare=prepare)
            )
            self.session = self.app.session()
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.stack.__exit__(exc_type, exc, tb)

    def url(self, command_id: str) -> str:
        return f"/sessions/{self.session}/shell-commands/{command_id}"

    def put(self, command_id: str, command: str) -> dict[str, Any]:
        with self.app.api(
            self.url(command_id), {"command": command}, method="PUT"
        ) as response:
            return json.load(response)["shell_command"]

    def read(self, command_id: str) -> dict[str, Any]:
        with self.app.api(self.url(command_id)) as response:
            return json.load(response)["shell_command"]

    def done(
        self, command_id: str, *, committed: bool = True, seconds: float = 15
    ) -> dict[str, Any]:
        observed: list[dict[str, Any]] = []

        def ready() -> bool:
            observed[:] = [self.read(command_id)]
            command = observed[0]
            return command["status"] != "running" and (
                not committed or command["history_seq"] is not None
            )

        wait_until(ready, seconds, f"shell command {command_id} did not finish")
        return observed[0]

    def shell_history(self) -> list[dict[str, Any]]:
        return [
            item
            for item in self.app.history(self.session)["items"]
            if item["kind"] == "shell_command"
        ]


def test_login_shell_cwd_stdin_and_exit_status_without_model_generation() -> None:
    with Shell() as shell:
        command_id = operation_id()
        command = (
            'printf "%s\\n" "$PWD" "$BANG_LOGIN_PROFILE"; '
            + python_command(
                'import os,sys; print("tty",os.isatty(0)); '
                'print("stdin",len(sys.stdin.buffer.read()))'
            )
            + '; printf "stderr-marker\\n" >&2; exit 7'
        )
        shell.put(command_id, command)
        result = shell.done(command_id)
        assert result["status"] == "completed"
        assert result["exit_code"] == 7
        assert str(shell.app.workspace) in result["output"]
        assert "loaded" in result["output"]
        assert "tty False" in result["output"]
        assert "stdin 0" in result["output"]
        assert "stderr-marker" in result["output"]
        assert shell.provider.requests == []
        assert len(shell.shell_history()) == 1
        assert shell.app.idle(shell.session)["status"]["phase"] == "idle"


def test_daemon_crash_interrupts_command_without_replaying_its_effect() -> None:
    with Shell() as shell:
        command_id = operation_id()
        command = python_command(
            "import os,time; from pathlib import Path; "
            'Path("effect").open("a").write("x"); '
            + publish_pid_marker("pid", "str(os.getpid())")
            + "time.sleep(120)"
        )
        shell.put(command_id, command)
        marker = shell.app.workspace / "pid"
        wait_until(marker.exists, 10, "shell process did not start")
        pid = int(marker.read_text())
        shell.app.restart(crash=True)
        assert shell.done(command_id, committed=False)["status"] == "interrupted"
        shell.app.idle(shell.session)  # reconnect materializes the idle actor
        result = shell.done(command_id)
        assert result["status"] == "interrupted"
        assert shell.put(command_id, command)["status"] == "interrupted"
        assert (shell.app.workspace / "effect").read_text() == "x"
        wait_until(
            lambda: not process_running(pid), 10, "shell process survived daemon crash"
        )
        assert len(shell.shell_history()) == 1
        assert shell.provider.requests == []
