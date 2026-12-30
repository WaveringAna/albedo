"""Both fresh and handed-off mesh kernels survive a parent restart.

Only two paired daemons distinguish a local fallback from a kernel on the
peer with its family and mail still on the caller's daemon. The controller
must detach a live visit from its caller before that caller exits.
"""

from contextlib import ExitStack
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, Reply, fresh_prompt, python, text
from manual.mesh import homes, mail
from scenario_support.kernel_support import ModelCells


def test_child_keeps_its_kernel_after_parent_closes_visit() -> None:
    model = ModelCells()

    def script(request: dict[str, Any]) -> Reply:
        prompt = fresh_prompt(request).strip()
        if prompt == "run it":
            return python(model.cells.pop(0))
        if "check in" in prompt:
            return python(
                "import os\n"
                "started = os.getpid()\n"
                "cwd = (await run('pwd').text()).strip()\n"
                "os.chdir('..')\n"
                "await mail.submit('parent', 'ready')"
            )
        return text("done")

    def prepare(app: Albedo) -> None:
        mail.prepare(app)
        app.write_extensions({"enabled": {"hooks": True}})

    with (
        Provider(script) as model.provider,
        Albedo(model.provider, protocol="responses", prepare=prepare) as app,
        ExitStack() as cleanup,
    ):
        cleanup.callback(app.cli, "daemon", "--stop")
        peer = app.peer("box", homes.prepare)
        cleanup.callback(peer.cli, "daemon", "--stop")
        homes.enroll(app.daemon, peer, "box")
        project = Path(peer.env["HOME"]) / "project"
        project.mkdir()
        target = f"iroh://box{project}"
        model.app = app
        parent = model.session = app.session()
        result, _ = model.cell(
            f"rem = await remote.connect({target!r})\n"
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
            "rem = await remote.connect('box')\n"
            "alias = await remote.connect('box')\n"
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

        model.session = child
        result, _ = model.cell(
            "assert started == os.getpid()\n"
            "await mail.submit('parent', os.environ['HOME'] + ':' + cwd)"
        )
        assert result["status"] == "ok", result
        mail.receive(app, parent, child, f"{peer.env['HOME']}:{project}")

        model.session = heir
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
