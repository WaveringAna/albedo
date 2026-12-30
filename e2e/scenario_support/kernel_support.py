"""Shared editable daemon and model-driven cells for kernel E2E scenarios."""

import json
import shutil
import tempfile
from pathlib import Path
from typing import Any

import harness
from harness import Albedo, Provider, prompt_text, turn_notes
from manual.mesh import mail

MARKER = '\nMARKER = "new bundle"\n'


def editable_daemon(root: str | Path) -> tuple[Path, Path]:
    """A copy of the test daemon whose python bundle is ours to edit: every
    package links back to the snapshot except albedo's priv/python."""
    source = Path(harness.snapshot_daemon()).parent
    out = Path(tempfile.mkdtemp(prefix="daemon-", dir=root))
    for package in source.iterdir():
        if package.is_dir() and package.name != "albedo":
            (out / package.name).symlink_to(package)
    albedo = out / "albedo"
    (albedo / "priv").mkdir(parents=True)
    (albedo / "ebin").symlink_to(source / "albedo" / "ebin")
    priv = (source / "albedo" / "priv").resolve()
    for entry in priv.iterdir():
        if entry.name == "python":
            shutil.copytree(
                entry,
                albedo / "priv" / "python",
                ignore=shutil.ignore_patterns("__pycache__"),
            )
        else:
            (albedo / "priv" / entry.name).symlink_to(entry)
    launcher = out / "albedo-daemon"
    launcher.write_text(
        "#!/bin/sh\n"
        f"exec erl -pa {out}/*/ebin -eval 'albedo@@main:run(albedo)' -noshell -extra\n"
    )
    launcher.chmod(0o755)
    return launcher, albedo / "priv" / "python"


class ModelCells:
    """Run queued Python cells through a fixture's provider and session. The
    provider's script pops `cells` for each turn that should run one."""

    def __init__(self) -> None:
        self.cells: list[str] = []
        self.app: Albedo
        self.provider: Provider
        self.session: str

    def start(self, app: Albedo, session: str | None = None) -> str:
        """Run cells for `session` on `app`: a new session when none is given."""
        self.app, self.provider = app, app.provider
        self.session = session or app.session()
        return self.session

    def cell(self, code: str) -> tuple[Any, str]:
        """Run one cell through a model turn; its result, and the turn's prompt
        followed by the notes the model saw with it or after the cell."""
        self.cells.append(code)
        self.app.prompt(self.session, "run it").close()
        self.app.idle(self.session)
        results = [
            json.loads(part["value"])
            for entry in self.app.history(self.session)["items"]
            if entry["kind"] == "tool" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        request = next(
            r["request"]
            for r in reversed(self.provider.requests)
            if any(i.get("role") == "user" for i in r["request"]["input"])
        )
        prompt = prompt_text(request) + "".join(turn_notes(request))
        return results[-1], prompt


def prepare_handoff(app: Albedo) -> None:
    """A daemon whose sessions can mail their parent and keep hooks."""
    mail.prepare(app)
    app.write_extensions({"enabled": {"hooks": True}})


def hand_off(
    model: ModelCells, app: Albedo, *, first: str, again: str, project: Path, home: Path
) -> None:
    """Hand an idle visiting kernel to a child, opened at `first` and reached
    again at `again`, and see it keep its process, folder, hooks and mail
    through the parent's close and restart. `project` is the remote folder
    and `home` the remote HOME."""
    parent = model.start(app)
    result, _ = model.cell(
        f"rem = await remote.connect({first!r})\n"
        "await agents.models()\n"
        "kid = await agents.self.spawn('check in', name='kid', "
        "model='fixture/fixture-model', cwd=rem.workspace)\n"
        "print(kid.id)"
    )
    assert result["status"] == "ok", result
    child = result["output"].strip()
    app.idle(child)
    mail.receive(app, parent, child, "ready")
    result, _ = model.cell(
        f"assert (await rem.run('pwd').text()).strip() == {str(project)!r}\n"
        "await rem.close()\nprint(os.getpid())"
    )
    assert result["status"] == "ok", result
    before = int(result["output"])

    result, _ = model.cell(
        "seed = (await cells.list(1))[0].id\n"
        "if os.environ.get('ALBEDO_REMOTE_TARGET'):\n"
        f"    os.chdir({str(project)!r})\n"
        "seen = []\n"
        "def remember(event):\n"
        "    seen.append('parent')\n"
        "await hooks.set('remember', 'PreToolUse', remember, matcher='^Write$')\n"
        "files.write('before', 'visit')\n"
        "assert seen == ['parent']\n"
        "before_handoff = agents.self\n"
        "sentinel = object()\n"
        "(os.getpid(), id(sentinel))"
    )
    assert result["status"] == "ok", result
    result, _ = model.cell(
        f"rem = await remote.connect({again!r})\n"
        f"alias = await remote.connect({again!r})\n"
        "assert rem is alias\n"
        "try:\n"
        "    await agents.self.spawn('duplicate', name='kid', "
        "model='fixture/fixture-model', kernel=rem)\n"
        "except AgentsError:\n"
        "    pass\n"
        "else:\n"
        "    raise AssertionError('duplicate child admitted')\n"
        "pid, token = await rem.cells.run(seed, allow_partial=True)\n"
        "heir = await agents.self.spawn('take over', name='heir', "
        "model='fixture/fixture-model', kernel=rem)\n"
        "try:\n"
        "    await alias.tools()\n"
        "except RemoteError:\n"
        "    pass\n"
        "else:\n"
        "    raise AssertionError('parent retained the visit')\n"
        "print(heir.id, pid, token)"
    )
    assert result["status"] == "ok", result
    heir, pid, token = result["output"].split()
    app.idle(heir)
    app.api(f"/sessions/{parent}/kernel/restart", {}, method="POST").close()
    result, _ = model.cell("print(os.getpid())")
    assert result["status"] == "ok", result
    assert int(result["output"]) != before

    model.start(app, child)
    result, _ = model.cell(
        "assert started == os.getpid()\n"
        "await mail.submit('parent', os.environ['HOME'] + ':' + cwd)"
    )
    assert result["status"] == "ok", result
    mail.receive(app, parent, child, f"{home}:{project}")

    model.start(app, heir)
    result, _ = model.cell(
        f"assert os.getpid() == {pid} and id(sentinel) == {token}\n"
        f"assert os.getcwd() == {str(project)!r}\n"
        f"assert agents.self.id == {heir!r}\n"
        f"assert agents.self.parent.id == {parent!r}\n"
        "try:\n"
        "    await before_handoff.spawn('forbidden', name='no')\n"
        "except PermissionError:\n"
        "    pass\n"
        "else:\n"
        "    raise AssertionError('parent authority retained')\n"
        "files.write('after', 'child')\n"
        "assert seen == ['parent']\n"
        "await mail.submit('parent', 'still here')"
    )
    assert result["status"] == "ok", result
    mail.receive(app, parent, heir, "still here")
