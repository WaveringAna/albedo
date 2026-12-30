"""Both fresh and handed-off mesh kernels survive a parent restart.

Only two paired daemons distinguish a local fallback from a kernel on the
peer with its family and mail still on the caller's daemon. The controller
must detach a live visit from its caller before that caller exits. The
scenario itself is shared with the staged ssh host.
"""

from contextlib import ExitStack
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, Reply, fresh_prompt, python, text
from manual.mesh import homes
from scenario_support.kernel_support import ModelCells, hand_off, prepare_handoff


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
        prepare_handoff(app)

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
        hand_off(
            model,
            app,
            first=f"iroh://box{project}",
            again="box",
            project=project,
            home=Path(peer.env["HOME"]),
        )
