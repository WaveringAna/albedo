"""The environment run() gives a job, including direnv and command shims.

direnv loads only a file the person allowed, as in their shell: a blocked
file does not load, an edit blocks it again, leaving the folder unloads it,
and a denied file stays out. Runs the real direnv, with its allow list in the
test's own XDG directories. See extensions/direnv/README.md."""

import ast
import contextlib
import json
import os
import shutil
import sys
import tempfile
from pathlib import Path
from typing import Any, Self

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import subproc
from job_owner_support import Owner

ENVRC = "export ALBEDO_DIRENV_PROBE=from-envrc\nPATH_add bin\n"
PROBE = '#!/bin/sh\necho "probe:${ALBEDO_DIRENV_PROBE-unset}"\n'
FAKE_MBX = """#!/bin/sh
echo "mbx $* sdk=${SDKROOT-unset} cc=${CC-unset} \
mode=$MBX_CARGO_SHIM_MODE flags=$HOST_CFLAGS"
"""
FAKE_REX = """#!/bin/sh
panes="$(dirname "$0")/panes"
case "$1 $2" in
  "block ls") ls "$panes" ;;
  "block call") cat "$panes/$4" ;;
  *) echo "$* from ${REX_BLOCK-no pane}: $(cat)" ;;
esac
"""


class Kernel:
    """One kernel with the run plugin, driven a cell at a time."""

    def __init__(
        self, stack: contextlib.ExitStack, env: dict[str, str], *plugins: str
    ) -> None:
        self.owner = Owner(["run", *plugins], env)
        stack.callback(self.owner.close)
        self.owner.wait_for(lambda f: f.get("type") == "ready")
        self.workspace = Path(self.owner.workspace)
        self.cells = 0

    def value(self, code: str) -> Any:
        self.cells += 1
        id = f"c{self.cells}"
        self.owner.send({"type": "execute", "id": id, "code": code})
        done = self.owner.wait_for(
            lambda f: f.get("type") == "done" and f.get("id") == id, 30
        )
        assert done.get("status") == "ok", done
        return ast.literal_eval(done["value"])

    def job(self, program: str, folder: Path) -> str:
        """The output of `program` run as a job from `folder`."""
        return self.value(
            f"os.chdir({str(folder)!r})\n"
            f"job = run({program!r})\nawait job\njob.tail().strip()"
        )


class Direnv:
    """A run-plugin kernel whose direnv keeps its state in a private XDG tree."""

    def __enter__(self) -> Self:
        self.stack = contextlib.ExitStack()
        try:
            xdg = Path(tempfile.mkdtemp(prefix="albedo-direnv-"))
            self.stack.callback(shutil.rmtree, xdg, True)
            self.env = {
                name: str(xdg / name.lower())
                for name in ("XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME")
            }
            self.kernel = Kernel(self.stack, self.env, "direnv")
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stack.close()

    def direnv(self, *args: str) -> None:
        subproc.run(
            ["direnv", *args],
            env={**os.environ, **self.env},
            check=True,
            capture_output=True,
        )


@pytest.mark.skipif(not shutil.which("direnv"), reason="needs direnv")
def test_jobs_load_only_the_envrc_direnv_allows() -> None:
    with Direnv() as case:
        project = case.kernel.workspace / "project"
        (project / "bin").mkdir(parents=True)
        envrc = project / ".envrc"
        envrc.write_text(ENVRC)
        probe = project / "bin" / "probe"
        probe.write_text(PROBE)
        probe.chmod(0o755)

        # blocked: the job starts without it
        assert case.kernel.job(str(probe), project).endswith("probe:unset")

        # allowed: loaded, PATH_add included, and quiet while unchanged
        case.direnv("allow", str(envrc))
        # A spare can import the plugin even when its session omits it.
        plain = Kernel(case.stack, case.env)
        plain.value("import albedo_plugins.direnv\nTrue")
        assert plain.job(str(probe), project) == "probe:unset"
        assert case.kernel.job("probe", project).endswith("probe:from-envrc")
        assert case.kernel.job("probe", project) == "probe:from-envrc"

        # an edit blocks it again. direnv stores watched mtimes at one-second
        # resolution, so the edit moves the mtime past the watched one.
        watched = envrc.stat().st_mtime
        envrc.write_text(ENVRC + "export SECOND=1\n")
        os.utime(envrc, (watched + 2, watched + 2))
        assert case.kernel.job(str(probe), project).endswith("probe:unset")

        # leaving the folder unloads it
        case.direnv("allow", str(envrc))
        assert case.kernel.job("probe", project).endswith("probe:from-envrc")
        elsewhere = case.kernel.workspace / "elsewhere"
        elsewhere.mkdir()
        assert case.kernel.job(str(probe), elsewhere).endswith("probe:unset")

        # denied: never loads, and direnv has nothing to say
        case.direnv("deny", str(envrc))
        assert case.kernel.job(str(probe), project) == "probe:unset"


def test_a_job_starts_where_the_kernel_was_when_run_was_called() -> None:
    with contextlib.ExitStack() as stack:
        kernel = Kernel(stack, {})
        for name in ("a/target", "b", "elsewhere/inside", "elsewhere/target"):
            (kernel.workspace / name).mkdir(parents=True)
        (kernel.workspace / "a" / "link").symlink_to("../elsewhere/inside")
        assert kernel.value(
            "import os\n"
            "os.chdir('a')\n"
            "handles = [run('pwd'), run('pwd', cwd='target'), "
            "run('pwd', cwd='link/../target')]\n"
            "os.chdir('../b')\n"
            "[(await job).tail().strip() for job in handles]"
        ) == [
            str(kernel.workspace / "a"),
            str(kernel.workspace / "a" / "target"),
            str(kernel.workspace / "elsewhere" / "target"),
        ]
        assert kernel.value("os.rmdir('../b')\n(await run('true')).exit_code") == 0


def test_only_selected_shims_wrap_the_jobs_own_path() -> None:
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory).resolve()
        # A tool manager can use the same directory layout as Albedo.
        tools = root / "tools" / "shims" / "nix"
        tools.mkdir(parents=True)
        for name in ("nix", "cargo", "mbx"):
            (tools / name).write_text("#!/bin/sh\n")
            (tools / name).chmod(0o755)
        probe = tools / "probe"
        probe.write_text("#!/bin/sh\ncommand -v nix\ncommand -v cargo\n")
        probe.chmod(0o755)
        # Jobs can inherit wrappers from a different Albedo home.
        first = root / "first"
        inherited = os.pathsep.join(
            [str(first / "shims" / "nix"), str(first / "shims" / "mbx"), str(tools)]
        )
        home, path = first, str(tools)
        for plugins in (("nix", "mbx"), ("nix",), ("mbx",), ()):
            with contextlib.ExitStack() as stack:
                kernel = Kernel(stack, {"ALBEDO_HOME": str(home)}, *plugins)
                found = kernel.value(
                    "import albedo_plugins.nix, albedo_plugins.mbx\n"
                    f"job = run('probe', env={{'PATH': {path!r}}})\n"
                    "await job\njob.tail().splitlines()"
                )
                assert found == [
                    str((home / "shims" / owner if owner in plugins else tools) / name)
                    for owner, name in (("nix", "nix"), ("mbx", "cargo"))
                ]
                home, path = root / "second", inherited


def test_cargo_runs_through_mbx_without_what_keeps_builds_apart(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("ALBEDO_NIX_ENV", raising=False)
    with contextlib.ExitStack() as stack:
        home = stack.enter_context(tempfile.TemporaryDirectory())
        kernel = Kernel(stack, {"ALBEDO_HOME": home}, "mbx")
        bin_dir = kernel.workspace / "bin"
        bin_dir.mkdir()
        for name, script in (
            ("mbx", FAKE_MBX),
            ("cc", "#!/bin/sh\n"),
            ("gcc", "#!/bin/sh\n"),
        ):
            (bin_dir / name).write_text(script)
            (bin_dir / name).chmod(0o755)
        # the shell's compiler under another name, as clang is cc in a nix shell
        (bin_dir / "clang").symlink_to("cc")
        lines = kernel.value(
            f"path = {str(bin_dir)!r} + ':' + os.environ['PATH']\n"
            "lines = []\n"
            "for cc, extra in (('clang', {}), ('clang', {'ALBEDO_NIX_ENV': 'abc'}),\n"
            "                  ('gcc', {'ALBEDO_NIX_ENV': 'abc'})):\n"
            "    env = {'PATH': path, 'SDKROOT': '/nix/store/x-sdk', 'CC': cc, "
            "**extra}\n"
            "    job = run('cargo', 'build', env=env)\n"
            "    await job\n"
            "    lines.append(job.tail().strip())\n"
            "lines"
        )
        assert lines == [
            # outside a nix shell a chosen compiler stays
            "mbx build sdk=unset cc=clang mode=1 flags=",
            # inside one the shell's own cc goes to mbx, the wrapper keyed
            "mbx build sdk=unset cc=unset mode=1 flags= -DALBEDO_NIX_ENV_abc",
            # a shell that picks another compiler keeps it
            "mbx build sdk=unset cc=gcc mode=1 flags= -DALBEDO_NIX_ENV_abc",
        ]


def test_rex_acts_from_the_pane_that_last_opened_this_session() -> None:
    def record(session: str, at: str) -> str:
        return json.dumps(
            {
                "records": [
                    {"reported_at": at, "command": ["albedo", "resume", session]}
                ]
            },
            separators=(",", ":"),
        )

    with contextlib.ExitStack() as stack:
        home = stack.enter_context(tempfile.TemporaryDirectory())
        # the pane the daemon was started from
        kernel = Kernel(stack, {"ALBEDO_HOME": home, "REX_BLOCK": "daemon"}, "rex")
        bin_dir = kernel.workspace / "bin"
        panes = bin_dir / "panes"
        panes.mkdir(parents=True)
        (bin_dir / "rex").write_text(FAKE_REX)
        (bin_dir / "rex").chmod(0o755)
        (panes / "daemon").write_text(record("other", "2026-12-26T12:00:00Z"))
        (panes / "left").write_text(record("mine", "2026-12-26T11:00:00Z"))
        (panes / "right").write_text(record("mine", "2026-12-26T10:00:00Z"))
        (panes / "shell").write_text('{"records":[]}')
        split = (
            f"path = {str(bin_dir)!r} + ':' + os.environ['PATH']\n"
            "job = run('rex', 'split', env={'PATH': path}, stdin='text')\n"
            "await job\njob.tail().strip()"
        )

        # A daemon that cannot say which session this is costs the pane, not
        # the job, and the next job asks again.
        for answer, pane in (
            ({"ok": False, "code": "gone", "message": "restarting"}, "no pane"),
            ({"ok": True, "value": "mine"}, "left"),
        ):
            kernel.owner.send({"type": "execute", "id": pane, "code": split})
            call = kernel.owner.wait_for(lambda f: f.get("method") == "rex.session")
            kernel.owner.send({"type": "reply", "id": call["id"], "value": answer})
            done = kernel.owner.wait_for(
                lambda f, id=pane: f.get("type") == "done" and f.get("id") == id, 30
            )
            assert ast.literal_eval(done["value"]) == f"split from {pane}: text"

        # every command looks again, so a closed pane is never acted from
        (panes / "left").unlink()
        assert kernel.value(split) == "split from right: text"
        (panes / "right").unlink()
        assert kernel.value(split) == "split from no pane: text"
        # a changed environment would keep the idle kernel from being released
        assert not kernel.value("'ALBEDO_REX_SESSION' in os.environ")
