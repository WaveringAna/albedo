"""A real kernel process with no daemon: the kernel tier between unit and e2e.

`OwnerChannel` starts `python/albedo_kernel.py` over stdio and speaks the
owner's control frames to it, as the daemon's driver does over its port. A
kernel is ready in well under a second, so a test that only needs a cell to
run in a real kernel (memory caps, spills, jobs, the cell API, frames the
daemon cannot be made to send) starts one here instead of a daemon, a fake
provider and a model turn. Use `e2e/` only for what crosses the daemon.
"""

import json
import os
import select
import struct
import subprocess
import sys
import tempfile
from collections.abc import Callable, Mapping, Sequence
from pathlib import Path
from typing import Any

import scratch
import subproc
from wait import Deadline

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / "python" / "albedo_kernel.py"


# Temporary workspaces and homes go under this run's scratch directory, which
# is removed at exit.
scratch.claim("harness")
FRAME_TIMEOUT = 30.0
MAX_FRAME = 8 * 1024 * 1024

Frame = dict[str, Any]
Host = Callable[[str, object], object]


def _kernel_stack(pid: int) -> str:
    try:
        import _remote_debugging as debug

        stacks = debug.RemoteUnwinder(pid, all_threads=True).get_stack_trace()
        main = next(
            thread
            for interpreter in stacks
            for thread in interpreter.threads
            if thread.status & debug.THREAD_STATUS_MAIN_THREAD
        )
        return "kernel main thread: " + " <- ".join(
            f"{name} ({Path(path).name}:{location[0] if location else '?'})"
            for path, location, name, _ in main.frame_info[:16]
        )
    except Exception as error:  # noqa: BLE001 -- sampling must not hide the timeout
        return f"kernel stack unavailable: {error!r}"


class OwnerChannel:
    """A minimal owner: speak the kernel's control frames over stdio.

    Frames the owner is not looking for stay buffered, so looking for one kind
    never discards another (mirrors and job events interleave with replies).
    `env` adds to the test process's environment, such as
    ``ALBEDO_KERNEL_MEMORY_BYTES``.
    """

    def __init__(
        self, modules: Sequence[str], env: Mapping[str, str] | None = None
    ) -> None:
        self.workspace = tempfile.mkdtemp(prefix="albedo-owner-")
        self.process = subproc.popen(
            [sys.executable, "-u", str(KERNEL), json.dumps(modules)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
            cwd=self.workspace,
            env={**os.environ, **(env or {})},
        )
        self.buffered: list[Frame] = []

    def close(self) -> None:
        if self.process.poll() is None:
            self.send({"type": "shutdown"})
        self.process.wait(timeout=10)
        assert self.process.stdin is not None
        assert self.process.stdout is not None
        assert self.process.stderr is not None
        self.process.stdin.close()
        self.process.stdout.close()
        self.process.stderr.close()
        self.buffered.clear()

    def send(self, message: Frame) -> None:
        data = json.dumps(message).encode()
        assert self.process.stdin is not None
        self.process.stdin.write(struct.pack(">I", len(data)) + data)
        self.process.stdin.flush()

    def _timeout(self, reason: str, timeout: float) -> AssertionError:
        return AssertionError(
            f"{reason} within {timeout} s; "
            f"buffered: {[f.get('type') for f in self.buffered]}; "
            f"{_kernel_stack(self.process.pid)}"
        )

    def recv(self, timeout: float = FRAME_TIMEOUT) -> Frame:
        frame = self._receive(timeout)
        if frame is None:
            raise self._timeout("kernel did not send a frame", timeout)
        return frame

    def _receive(self, timeout: float) -> Frame | None:
        assert self.process.stdout is not None
        if not select.select([self.process.stdout], [], [], timeout)[0]:
            return None
        header = self.read_exact(4)
        size = struct.unpack(">I", header)[0]
        assert size <= MAX_FRAME, "control frame exceeds the ceiling"
        return json.loads(self.read_exact(size))

    def read_exact(self, size: int) -> bytes:
        assert self.process.stdout is not None
        data = bytearray()
        while len(data) < size:
            chunk = self.process.stdout.read(size - len(data))
            if not chunk:
                raise AssertionError("kernel closed the channel during a frame")
            data.extend(chunk)
        return bytes(data)

    def _wait_for_until(
        self, predicate: Callable[[Frame], Any], deadline: Deadline
    ) -> Frame | None:
        for index, frame in enumerate(self.buffered):
            if predicate(frame):
                return self.buffered.pop(index)
        while remaining := deadline.remaining():
            frame = self._receive(remaining)
            if frame is None or predicate(frame):
                return frame
            self.buffered.append(frame)
        return None

    def wait_for(
        self, predicate: Callable[[Frame], Any], timeout: float = FRAME_TIMEOUT
    ) -> Frame:
        frame = self._wait_for_until(predicate, Deadline(timeout))
        if frame is not None:
            return frame
        raise self._timeout("no matching frame", timeout)

    def recv_reply(self, call_id: str) -> Frame:
        return self.wait_for(
            lambda f: (
                f.get("id") == call_id and f["type"] in ("invoked", "introspected")
            )
        )

    def invoke(self, call_id: str, **frame: Any) -> Frame:
        self.send({"type": "invoke", "id": call_id, **frame})
        return self.recv_reply(call_id)


class Kernel(OwnerChannel):
    """A ready kernel that runs cells and answers their host calls.

    `host(method, args)` answers each host call a cell makes, and the ones a
    plugin makes as it boots; it returns the reply's value, or raises
    `HostError` for a failure reply. The default answers every call with None,
    as a daemon with nothing to add does.
    """

    def __init__(
        self,
        modules: Sequence[str] = ("run", "files"),
        env: Mapping[str, str] | None = None,
        host: Host | None = None,
    ) -> None:
        super().__init__(list(modules), env)
        self.host = host or (lambda method, args: None)
        self.cells = 0
        while True:
            ready = self.recv()
            if ready["type"] == "ready":
                break
            # A plugin asks the host as it boots, before the kernel can run a
            # cell: the mcp binding reads the catalogue there.
            assert ready["type"] == "call", ready
            self.answer(ready)
        self.pid = ready["pid"]

    def execute(
        self, code: str, timeout: float = FRAME_TIMEOUT, **fields: Any
    ) -> Frame:
        """Run `code` as one cell and return its done frame."""
        self.cells += 1
        cell = f"s/c{self.cells}"
        self.send({"type": "execute", "id": cell, "code": code, **fields})
        deadline = Deadline(timeout)
        while True:
            frame = self._wait_for_until(
                lambda f: (
                    f["type"] == "call" or (f["type"] == "done" and f["id"] == cell)
                ),
                deadline,
            )
            if frame is None:
                break
            if frame["type"] == "done":
                return frame
            self.answer(frame)
        raise self._timeout(f"cell {cell} did not finish", timeout)

    def answer(self, call: Frame) -> None:
        try:
            value = {"ok": True, "value": self.host(str(call["method"]), call["args"])}
        except HostError as error:
            value = {"ok": False, "code": error.code, "message": str(error)}
        self.send({"type": "reply", "id": call["id"], "value": value})

    def observed(self, kind: str) -> list[Frame]:
        """The buffered frames of `kind`, removed from the buffer."""
        kept, taken = [], []
        for frame in self.buffered:
            (taken if frame.get("type") == kind else kept).append(frame)
        self.buffered = kept
        return taken


class HostError(Exception):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
