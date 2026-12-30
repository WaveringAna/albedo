"""A session whose kernel lives on another host, reached over ssh.

The daemon's PATH holds a loopback ssh that runs each command locally under
its own "remote" HOME, so the remote folder, the staged bundle and the run
directories are all distinct from the daemon's. This is the one scenario
through the real ssh process boundary: the bundle is staged on the host, the
bridge starts a kernel there, and a cell runs in the remote folder.

What the remote side does once started is checked without a daemon in
test/harness/remote/remote_kernel_test.py, remote_plugin_test.py, ssh_archive_test.py
and ssh_login_shell_test.py; the remote extension's own rules in
extensions/remote/test.
"""

import ast
import json
import os
import shlex
import shutil
import sys
import tempfile
from collections.abc import Callable
from pathlib import Path
from typing import Any

from harness import (
    ROOT,
    Albedo,
    Provider,
    Reply,
    fresh_prompt,
    operation_id,
    python,
    text,
)
from scenario_support.kernel_support import ModelCells, hand_off, prepare_handoff

FAKE_SSH = """#!/bin/sh
query=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -G) query=1; shift ;;
    -*) shift ;;
    *) break ;;
  esac
done
shift
# ssh -G only reads the config
[ -n "$query" ] && exit 0
exec env -i HOME={home} PATH={path} SHELL={bin}/loginsh /bin/sh -c "$*"
"""

# A login shell whose "profile" greets on stdout and stderr, as many do, and
# sources nothing else: /etc/profile would put the system python ahead of the
# fake host's. A greeting must never reach a framed stream, nor the daemon's
# log.
LOGIN_SHELL = """#!/bin/sh
if [ "$1" = -l ]; then
  shift
  echo "welcome to the fake host"
  echo "you have no mail" >&2
fi
exec /bin/sh "$@"
"""


def write(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)


class Remote:
    """A loopback ssh host for the daemon, and the cells the model runs."""

    def __init__(self) -> None:
        self.cells: list[str] = []
        self.remote_home = Path()
        self.project = Path()
        self.provider: Provider
        self.app: Albedo
        self.answer: Callable[[dict[str, Any]], Reply] = lambda _request: text("ok")

    def __call__(self, request: dict[str, Any]) -> Reply:
        if request["input"][-1].get("role") == "user" and self.cells:
            return python(self.cells.pop(0))
        return self.answer(request)

    def prepare(self, app: Albedo) -> None:
        self.remote_home = app.root / "remote-home"
        self.remote_home.mkdir(exist_ok=True)
        root = Path(tempfile.mkdtemp(prefix="host-", dir=app.root))
        local, remote = root / "local-bin", root / "remote-bin"
        local.mkdir()
        remote.mkdir()
        write(
            local / "ssh",
            FAKE_SSH.format(
                home=shlex.quote(str(self.remote_home)),
                bin=shlex.quote(str(remote)),
                path=shlex.quote(f"{remote}{os.pathsep}{app.daemon.env['PATH']}"),
            ),
        )
        write(remote / "loginsh", LOGIN_SHELL)
        Path(remote / "python3").symlink_to(shutil.which("python3") or sys.executable)
        # Astral's release download goes to an offline fixture.
        app.daemon.env["PYTHONPATH"] = str(ROOT / "test/fixtures/uv_release")
        app.daemon.env["PATH"] = f"{local}{os.pathsep}{app.daemon.env['PATH']}"

    def create(self, workspace: str) -> dict[str, Any]:
        session = operation_id()
        with self.app.api(
            f"/sessions/{session}",
            {
                "kind": "new",
                "workspace": workspace,
                "provider_profile": self.app.profile,
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        ) as response:
            return json.load(response)

    def cell(self, session: str, code: str) -> dict[str, Any]:
        """Run one cell through a model turn and return its tool result."""
        self.cells.append(code)
        self.app.prompt(session, "run it").close()
        self.app.idle(session, timeout=60)
        results = [
            json.loads(part["value"])
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        return results[-1]


def test_a_remote_kernel_runs_in_the_remote_folder_from_the_staged_bundle() -> None:
    remote = Remote()
    with (
        Provider(remote) as provider,
        Albedo(provider, protocol="responses", prepare=remote.prepare) as app,
    ):
        remote.provider, remote.app = provider, app
        remote.project = Path(tempfile.mkdtemp(prefix="proj-", dir=remote.remote_home))
        session = remote.create(f"fakehost:{remote.project}")["id"]
        result = remote.cell(
            session,
            (
                "import os, sys, albedo_bundle, pydantic\n"
                "from pathlib import Path\n"
                "(os.getcwd(), os.environ['HOME'], str(albedo_bundle.ROOT),"
                " pydantic.VERSION[:2],"
                " Path(pydantic.__file__).is_relative_to(Path(sys.prefix).resolve()))"
            ),
        )
        assert result["status"] == "ok", result
        cwd, home, bundle, *bundled = ast.literal_eval(result["value"])
        # the prepared environment carries the bundled Pydantic 2 itself
        assert bundled == ["2.", True]
        assert os.path.realpath(cwd) == os.path.realpath(remote.project)
        assert home == str(remote.remote_home)
        assert bundle.startswith(
            (
                f"{os.path.realpath(remote.remote_home)}/.albedo-remote/",
                f"{remote.remote_home}/.albedo-remote/",
            )
        ), bundle
        # The first turn names the host even while its OS probe is pending.
        system = json.dumps(provider.requests[0]["request"])
        assert "execute on fakehost" in system
        log = (app.home / "daemon.log").read_text(errors="replace")
        assert "welcome to the fake host" not in log
        assert "you have no mail" not in log


def test_a_child_keeps_a_kernel_handed_over_ssh() -> None:
    """The handoff the paired mesh gives, over the staged ssh bridge: the same
    process, folder, hooks and mail through the parent's close and restart."""
    remote = Remote()
    model = ModelCells()

    def answer(request: dict[str, Any]) -> Reply:
        if "check in" in fresh_prompt(request):
            return python(
                "import os\n"
                "started = os.getpid()\n"
                "cwd = (await run('pwd').text()).strip()\n"
                "os.chdir('..')\n"
                "await mail.submit('parent', 'ready')"
            )
        return text("done")

    remote.answer, remote.cells = answer, model.cells

    def prepare(app: Albedo) -> None:
        remote.prepare(app)
        prepare_handoff(app)

    with (
        Provider(remote) as provider,
        Albedo(provider, protocol="responses", prepare=prepare) as app,
    ):
        remote.provider, remote.app = provider, app
        project = Path(remote.remote_home) / "project"
        project.mkdir()
        hand_off(
            model,
            app,
            first=f"ssh://fakehost{project}",
            again=f"fakehost:{project}",
            project=project,
            home=Path(remote.remote_home),
        )
