"""Verify quiet-turn guards and host-route fallback without a daemon.

E2E always pairs the kernel with the current daemon, which accepts
`cells.end_turn`; driving the kernel directly tests the fallback to
`cells.no_reply` when an older daemon refuses `cells.end_turn` as unknown,
and confirms real refusals like "no turn is running" do not fall back.
It also checks which turn each call names, down to a nested or backgrounded
cell.
"""

import contextlib
from collections.abc import Callable, Generator
from typing import Any

from kernel_owner_support import Kernel, OwnerChannel
from media_capture_support import IMAGE, PNG

REFUSAL = "end_turn cannot run when the cell has stdout/stderr output or attached media"


@contextlib.contextmanager
def ready_channel() -> Generator[OwnerChannel]:
    channel = OwnerChannel([])
    try:
        assert channel.recv()["type"] == "ready"
        yield channel
    finally:
        channel.close()


def run_and_serve(
    channel: OwnerChannel,
    id: str,
    code: str,
    handler: Callable[[str], dict[str, Any]] | None = None,
) -> tuple[dict[str, Any], list[str]]:
    channel.send({"type": "execute", "id": id, "code": code})
    calls = []
    while True:
        frame = channel.wait_for(
            lambda f: f["type"] == "call" or (f["type"] == "done" and f["id"] == id)
        )
        if frame["type"] == "done":
            return frame, calls
        method = frame["method"]
        calls.append(method)
        reply = {"ok": True, "value": None} if handler is None else handler(method)
        channel.send({"type": "reply", "id": frame["id"], "value": reply})


def test_falls_back_to_cells_no_reply_when_daemon_rejects_end_turn() -> None:
    def old_daemon(method: str) -> dict[str, Any]:
        if method == "cells.end_turn":
            return {
                "ok": False,
                "code": "cell",
                "message": "unknown cells operation",
            }
        if method == "cells.no_reply":
            return {"ok": True, "value": None}
        raise AssertionError(f"unexpected call {method!r}")

    with ready_channel() as channel:
        for index, code in enumerate(
            (
                "await end_turn('done')",
                "await no_reply('alias')",
            )
        ):
            done, calls = run_and_serve(channel, f"fallback-{index}", code, old_daemon)
            assert done["status"] == "ok", (code, done)
            assert calls == ["cells.end_turn", "cells.no_reply"], code


def test_idle_refusal_does_not_retry_legacy_route() -> None:
    def idle_daemon(method: str) -> dict[str, Any]:
        assert method == "cells.end_turn"
        return {"ok": False, "code": "cell", "message": "no turn is running"}

    with ready_channel() as channel:
        done, calls = run_and_serve(channel, "idle", "await end_turn()", idle_daemon)
    assert done["status"] == "error", done
    assert "no turn is running" in done["output"]
    assert calls == ["cells.end_turn"]


def test_silent_cells_can_quiet_the_turn() -> None:
    with ready_channel() as channel:
        for name in ("end_turn", "no_reply"):
            result, calls = run_and_serve(
                channel, f"silent-{name}", f"print('', end='')\nawait {name}()"
            )
            assert result["status"] == "ok", (name, result)
            assert result["output"] == "", name
            assert calls == ["cells.end_turn"], name


def test_refusal_returns_output_and_media() -> None:
    cases = (
        ("print('printed output')", "printed output\n", []),
        ("import sys; sys.stderr.write('stderr output')", "stderr output", []),
        ("import os; os.write(1, b'fd 1 output')", "fd 1 output", []),
        ("import os; os.write(2, b'fd 2 output')", "fd 2 output", []),
        ("import os; os.write(2, b'\\xe2')", "�", []),
        (IMAGE, "", [PNG]),
    )
    with ready_channel() as channel:
        for name in ("end_turn", "no_reply"):
            for index, (source, output, images) in enumerate(cases):
                case = (name, source)
                result, calls = run_and_serve(
                    channel, f"{name}-{index}", f"{source}\nawait {name}()"
                )
                assert result["status"] == "error", (case, result)
                assert REFUSAL in result["output"], case
                assert result["output"].startswith(output), (case, result)
                assert result["images"] == images, case
                assert calls == [], case


def test_force_quiets_the_turn_with_output_and_media() -> None:
    with ready_channel() as channel:
        for name in ("end_turn", "no_reply"):
            done, calls = run_and_serve(
                channel,
                f"forced-{name}",
                IMAGE + f"print('kept output')\nawait {name}(force=True)",
            )
            assert done["status"] == "ok", (name, done)
            assert done["output"] == "kept output\n", name
            assert done["images"] == [PNG], name
            assert calls == ["cells.end_turn"], name


NAMES_ITS_TURN = """
import albedo_cells as kernel
kernel.BACKGROUND_SECONDS = 0.05
go = asyncio.Event()
"""


def test_a_cell_names_the_turn_that_ran_it() -> None:
    named: list[object] = []

    def host(method: str, args: Any) -> object:
        if method == "cells.prepare":
            return {"id": "copy", "source": "await end_turn()"}
        if method == "cells.end_turn":
            named.append(args)
        return None

    with contextlib.closing(Kernel(host=host)) as kernel:
        # An older daemon sends no turn, and refuses arguments it does not know.
        assert kernel.execute("await end_turn()")["status"] == "ok"
        assert named == [{}]
        named.clear()
        nested = kernel.execute("await cells.run('saved')", turn="t1")
        assert nested["status"] == "ok", nested
        assert named == [{"turn": "t1"}]
        named.clear()

        assert kernel.execute(NAMES_ITS_TURN, turn="t1")["status"] == "ok"
        # Its own timer is already set, so this restores later cells' threshold.
        late = "kernel.BACKGROUND_SECONDS = 60\nawait go.wait()\nawait end_turn()"
        assert kernel.execute(late, turn="t1")["status"] == "backgrounded"
        done = kernel.execute("go.set()\nawait asyncio.sleep(0.2)", turn="t2")
        assert done["status"] == "ok", done
        assert named == [{"turn": "t1"}]


def test_end_turn_outside_a_cell_never_reaches_the_daemon() -> None:
    methods: list[str] = []

    def host(method: str, args: Any) -> object:  # the host's shape
        methods.append(method)

    # A task in an empty context stands for plugin code that no cell runs.
    code = """
import contextvars
task = asyncio.get_running_loop().create_task(
    end_turn(), context=contextvars.Context()
)
await task
"""
    with contextlib.closing(Kernel(host=host)) as kernel:
        done = kernel.execute(code, turn="t1")
    assert done["status"] == "error", done
    assert "end_turn works only from a cell" in done["output"]
    assert "cells.end_turn" not in methods
