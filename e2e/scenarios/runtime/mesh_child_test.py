"""A child keeps its own kernel when its parent closes a mesh visit.

Only two paired daemons distinguish a local fallback from a kernel on the
peer with its family and mail still on the caller's daemon.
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

    with (
        Provider(script) as model.provider,
        Albedo(model.provider, protocol="responses", prepare=mail.prepare) as app,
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
