"""Catch premature trace release and observation after nested execution.

The daemon cannot refuse trace writes or gate cells.finish acknowledgements,
so these checks drive the real kernel through its owner channel.
"""

import contextlib
from typing import Any, Self, override

from kernel_owner_support import OwnerChannel

INSPECT = """
import albedo_cells as kernel
import asyncio, sys

def trace_state(id):
    trace = kernel.ARCHIVES[id].trace
    return {'sealed': trace.sealed, 'before': len(trace.before),
            'activities': len(trace.activities), 'truncated': trace.truncated}

async def release_late():
    late_gate.set()
    await late_task
    return trace_state('child')
"""
EDIT = "open('note.txt', 'w').write('edited\\n')\nopen('note.txt').read()\n"


class Owner(contextlib.ExitStack):
    @override
    def __enter__(self) -> Self:
        super().__enter__()
        try:
            self.channel = OwnerChannel([])
            self.callback(self.channel.close)
            assert self.channel.recv()["type"] == "ready"
            self.execute("setup", INSPECT)
        except BaseException:
            self.close()
            raise
        return self

    def execute(self, id: str, code: str) -> tuple[dict[str, Any], dict[str, Any]]:
        self.channel.send({"type": "execute", "id": id, "code": code})
        trace = self.channel.wait_for(
            lambda frame: frame["type"] == "trace" and frame["id"] == id
        )
        assert not any(
            frame["type"] == "done" and frame["id"] == id
            for frame in self.channel.buffered
        )
        done = self.channel.wait_for(
            lambda frame: frame["type"] == "done" and frame["id"] == id
        )
        return trace["trace"], done

    def state(self, id: str) -> dict[str, Any]:
        reply = self.channel.invoke("inspect-" + id, name="trace_state", args=[id])
        assert reply["ok"], reply
        return reply["value"]

    def acknowledge(self, call: dict[str, Any], value: Any = None) -> None:
        self.channel.send(
            {"type": "reply", "id": call["id"], "value": {"ok": True, "value": value}}
        )


def test_bookkeeping_is_not_an_edit() -> None:
    with Owner() as owner:
        trace, done = owner.execute(
            "spill",
            """
import albedo_capture
from pathlib import Path
albedo_capture.STATE.spill_dir = str(Path.cwd())
print("x" * 45_000)
assert Path(kernel.CELL.get().spill).stat().st_size >= 45_000
kernel.snapshot(str(Path("checkpoint").absolute()))
assert Path("checkpoint").exists()
with kernel.albedo_trace.undiffed():
    for i in range(20):
        Path(f"internal-{i}").write_text("internal")
    Path("internal-0").read_text()
Path("built.bin").write_bytes(bytes(2))
Path("built.bin").read_bytes()
Path("edit.txt").write_text("real edit")
""",
        )
        assert done["status"] == "ok", str(done)[-500:]
        assert not trace["truncated"]
        reads = {a["target"] for a in trace["activities"] if a["kind"] == "read"}
        for name in ("internal-0", "built.bin"):
            assert f"{owner.channel.workspace}/{name}" in reads
        assert [change["path"] for change in trace["changes"]] == [
            f"{owner.channel.workspace}/edit.txt"
        ]


def test_checkpoint_records_user_serialization_side_effect() -> None:
    with Owner() as owner:
        trace, done = owner.execute(
            "hook",
            """
from pathlib import Path

class Helper:
    def __getstate__(self):
        Path("hooked.txt").write_text("from hook")
        return {}

helper = Helper()
kernel.snapshot(str(Path("checkpoint").absolute()))
assert Path("checkpoint").exists()
""",
        )
        assert done["status"] == "ok", str(done)[-500:]
        assert [change["path"] for change in trace["changes"]] == [
            f"{owner.channel.workspace}/hooked.txt"
        ]


def test_importing_a_module_is_not_reading_its_files() -> None:
    # Python opens a module's source, bytecode and directory itself; listed as
    # the cell's reads, one import buries what the cell did and can use up the
    # trace's entries. Files the cell reaches through a loader are still its own.
    with Owner() as owner:
        _, done = owner.execute(
            "package",
            """
from pathlib import Path
package = Path("fresh_package")
package.mkdir()
(package / "__init__.py").write_text("from . import part")
(package / "part.py").write_text("VALUE = 7")
(package / "data.txt").write_text("data")
sys.path.insert(0, str(Path.cwd()))
sys.dont_write_bytecode = False
""",
        )
        assert done["status"] == "ok", str(done)[-500:]
        trace, done = owner.execute(
            "import",
            """
import fresh_package
assert fresh_package.part.VALUE == 7
assert Path(fresh_package.part.__spec__.cached).is_file()
Path(package, "part.py").read_text()
""",
        )
        assert done["status"] == "ok", str(done)[-500:]
        assert not trace["truncated"]
        assert trace["changes"] == []
        assert [
            (a["kind"], a["target"].rsplit("/", 1)[-1]) for a in trace["activities"]
        ] == [("read", "part.py")]

        trace, done = owner.execute(
            "loader",
            """
import pkgutil
assert pkgutil.get_data("fresh_package", "data.txt") == b"data"
fresh_package.__loader__.set_data(str(package / "data.txt"), b"changed")
""",
        )
        assert done["status"] == "ok", str(done)[-500:]
        assert ("read", "data.txt") in [
            (a["kind"], a["target"].rsplit("/", 1)[-1]) for a in trace["activities"]
        ]
        assert [change["path"].rsplit("/", 1)[-1] for change in trace["changes"]] == [
            "data.txt"
        ]


def test_nested_seals_before_ack_and_late_task_cannot_refill() -> None:
    with Owner() as owner:
        owner.channel.send(
            {"type": "execute", "id": "parent", "code": "await cells.run('saved')"}
        )
        prepare = owner.channel.wait_for(
            lambda frame: frame.get("method") == "cells.prepare"
        )
        owner.acknowledge(
            prepare,
            {
                "id": "child",
                "source": EDIT
                + """
late_gate = asyncio.Event()
async def late_edit():
    await late_gate.wait()
    open('note.txt', 'w').write('late\\n')
    sys.audit('open')
    kernel.albedo_trace.note('read', 'late')
late_task = asyncio.create_task(late_edit())
""",
            },
        )
        started = owner.channel.wait_for(
            lambda frame: frame.get("method") == "cells.started"
        )
        owner.acknowledge(started)
        frame = owner.channel.wait_for(
            lambda frame: frame["type"] == "trace" and frame["id"] == "child"
        )
        assert not any(
            frame.get("method") == "cells.finish" for frame in owner.channel.buffered
        )
        finish = owner.channel.wait_for(
            lambda frame: frame.get("method") == "cells.finish"
        )
        expected = {"sealed": True, "before": 0, "activities": 0, "truncated": False}
        assert owner.state("child") == expected
        reply = owner.channel.invoke("late", name="release_late")
        assert reply["ok"], reply
        assert reply["value"] == expected
        assert "+edited" in frame["trace"]["changes"][0]["diff"]
        owner.acknowledge(finish)
        owner.channel.wait_for(
            lambda frame: frame["type"] == "done" and frame["id"] == "parent"
        )
        assert owner.state("child") == expected


def test_delivery_failure_keeps_sealed_buffers_and_propagates() -> None:
    with Owner() as owner:
        _, done = owner.execute(
            "failures",
            """
def fail_delivery(finalization=False):
    capture = kernel.Capture('undelivered')
    capture.trace.writing('missing.txt')
    capture.trace.activity('read', 'missing.txt')
    original_send = kernel.send
    original_snapshot = kernel.albedo_trace.snapshot
    def fail(*args):
        raise OSError('forced failure')
    try:
        if finalization:
            kernel.albedo_trace.snapshot = fail
        else:
            kernel.send = fail
        try:
            kernel.deliver_trace(capture)
        except OSError:
            pass
        else:
            raise AssertionError('failure did not propagate')
    finally:
        kernel.send = original_send
        kernel.albedo_trace.snapshot = original_snapshot
    trace = capture.trace
    assert trace.sealed and trace.before and trace.activities
    trace.writing('late.txt')
    trace.activity('read', 'late.txt')
    trace.renamed('missing.txt', 'late.txt')
    assert len(trace.before) == len(trace.activities) == 1
    try:
        trace.finish()
    except RuntimeError:
        pass
    else:
        raise AssertionError('finish allowed twice')
fail_delivery()
fail_delivery(True)
""",
        )
        assert done["status"] == "ok", done


def test_payload_is_detached_and_release_is_idempotent() -> None:
    with Owner() as owner:
        _, done = owner.execute(
            "detached",
            """
trace = kernel.albedo_trace.Trace()
try:
    trace.release()
except RuntimeError:
    pass
else:
    raise AssertionError('released an observing trace')
trace.truncated = True
trace.activity('read', 'original')
trace.writing('missing.txt')
payload = trace.finish()
trace.activities[('read', 'original')]['target'] = 'mutated'
trace.release()
trace.release()
assert payload['activities'] == [{'kind': 'read', 'target': 'original'}]
assert not trace.before and not trace.activities
assert payload['truncated'] and trace.truncated
""",
        )
        assert done["status"] == "ok", done
