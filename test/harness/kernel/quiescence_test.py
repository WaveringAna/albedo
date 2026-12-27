"""Whether a kernel at rest holds something a release would lose.

The daemon releases an idle kernel (saving its namespace and ending the
process) only when it reports itself quiescent. A resource the check misses
is silently lost at a turn's end: a user thread, a listening server, a timer,
an asyncio task, a changed environment, or a process a plugin owns. A
resource it never stops counting pins a kernel for good. Each case used to be
an e2e scenario around a real turn end; the rule is a multiset of open
resources, checked here by replaying generated open and close histories
against `albedo_quiescence.Quiescence` on a real event loop, and each plugin's
`owns` callback in a real kernel.
"""

import asyncio
import contextlib
import os
import shlex
import socket
import tempfile
import threading
from collections.abc import Callable
from functools import partial
from pathlib import Path
from types import SimpleNamespace
from typing import cast

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

import albedo_cells
import albedo_quiescence
import hypothesis_profiles
from kernel_owner_support import Kernel
from wait import wait_until

KINDS = ("thread", "socket", "timer", "task", "environment", "owned")
SLOTS = 2


class Resources:
    """Opens and closes real resources of each kind in numbered slots."""

    def __init__(self, loop: asyncio.AbstractEventLoop) -> None:
        self.loop = loop
        self.open: dict[tuple[str, int], object] = {}
        self.owned = [False] * SLOTS

    def toggle(self, kind: str, slot: int) -> None:
        key = (kind, slot)
        if key in self.open:
            self.close(kind, slot, self.open.pop(key))
        else:
            self.open[key] = self.start(kind, slot)

    def start(self, kind: str, slot: int) -> object:
        if kind == "thread":
            gate = threading.Event()
            worker = threading.Thread(target=gate.wait, daemon=True)
            worker.start()
            return gate, worker
        if kind == "socket":
            server = socket.socket()
            server.bind(("127.0.0.1", 0))
            server.listen()
            return server
        if kind == "timer":
            return self.loop.call_later(300, lambda: None)
        if kind == "task":
            return self.loop.create_task(asyncio.Event().wait())
        if kind == "environment":
            os.environ[f"ALBEDO_QUIESCENCE_TEST_{slot}"] = "set"
            return None
        self.owned[slot] = True
        return None

    def close(self, kind: str, slot: int, resource: object) -> None:
        if isinstance(resource, tuple):
            gate, worker = cast("tuple[threading.Event, threading.Thread]", resource)
            gate.set()
            worker.join()
        elif isinstance(resource, socket.socket):
            resource.close()
        elif isinstance(resource, asyncio.TimerHandle):
            resource.cancel()
        elif isinstance(resource, asyncio.Task):
            resource.cancel()
            self.loop.run_until_complete(
                asyncio.gather(resource, return_exceptions=True)
            )
        elif kind == "environment":
            del os.environ[f"ALBEDO_QUIESCENCE_TEST_{slot}"]
        else:
            self.owned[slot] = False

    def close_all(self) -> None:
        for (kind, slot), resource in list(self.open.items()):
            self.close(kind, slot, resource)
        self.open.clear()


operations = st.lists(
    st.tuples(st.sampled_from(KINDS), st.integers(0, SLOTS - 1), st.booleans()),
    max_size=24,
)


@settings(max_examples=hypothesis_profiles.cases(150))
@given(operations)
def test_a_kernel_is_quiescent_exactly_when_nothing_it_opened_is_open(
    history: list[tuple[str, int, bool]],
) -> None:
    loop = asyncio.new_event_loop()
    resources = Resources(loop)
    try:
        quiescence = albedo_quiescence.Quiescence(
            loop,
            [lambda slot=slot: resources.owned[slot] for slot in range(SLOTS)],
            lambda: (set(), set()),
        )
        assert quiescence.ready()
        for kind, slot, read in history:
            resources.toggle(kind, slot)
            # Vary when it is read: a read must not cache the answer.
            if read:
                assert quiescence.ready() == (not resources.open), (
                    history,
                    sorted(resources.open),
                )
        assert quiescence.ready() == (not resources.open)
        resources.close_all()
        assert quiescence.ready(), history
    finally:
        resources.close_all()
        loop.close()


def test_internal_threads_and_descriptors_never_pin_a_kernel() -> None:
    # The kernel's own link (a socket session and its thread) comes and
    # goes with the daemon's connection.
    with contextlib.ExitStack() as stack:
        loop = asyncio.new_event_loop()
        stack.callback(loop.close)
        internal: tuple[set[threading.Thread], set[int]] = (set(), set())
        quiescence = albedo_quiescence.Quiescence(loop, [], lambda: internal)
        gate = threading.Event()
        worker = threading.Thread(target=gate.wait, daemon=True)
        worker.start()
        link = stack.enter_context(socket.socket())
        stack.callback(worker.join)
        stack.callback(gate.set)
        assert not quiescence.ready()
        internal = ({worker}, {link.fileno()})
        assert quiescence.ready()


def test_work_in_the_to_thread_pool_keeps_a_kernel_until_it_is_done() -> None:
    with contextlib.closing(asyncio.new_event_loop()) as loop:
        quiescence = albedo_quiescence.Quiescence(
            loop, [], lambda: (albedo_quiescence.idle_pool_threads(loop), set())
        )
        started, finish, finished = (threading.Event() for _ in range(3))

        def work() -> None:
            started.set()
            finish.wait(30)
            finished.set()

        result = loop.run_in_executor(None, work)
        started.wait()
        assert not quiescence.ready()
        finish.set()
        wait_until(quiescence.ready, 10, interval=0)
        assert finished.is_set()
        loop.run_until_complete(asyncio.sleep(0))
        assert result.done()


def test_a_thread_left_by_work_that_ends_during_the_check_keeps_a_kernel() -> None:
    with contextlib.closing(asyncio.new_event_loop()) as loop:
        leave, end = threading.Event(), threading.Event()

        def internal() -> tuple[set[threading.Thread], set[int]]:
            leave.set()
            idle = partial(albedo_quiescence.idle_pool_threads, loop)
            return wait_until(idle, 10, interval=0), set()

        quiescence = albedo_quiescence.Quiescence(loop, [], lambda: (set(), set()))
        quiescence.internal = internal
        left = threading.Thread(target=end.wait, args=(30,))
        work = loop.run_in_executor(None, lambda: (leave.wait(30), left.start()))
        assert not quiescence.ready()
        end.set()
        left.join()
        loop.run_until_complete(work)
        assert quiescence.ready()


def test_a_kernel_that_is_not_quiet_waits_for_the_next_refresh(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    timers: list[Callable[[], None]] = []
    loop = SimpleNamespace(call_later=lambda _delay, ask: timers.append(ask))
    monkeypatch.setattr(albedo_cells, "LOOP", loop)
    monkeypatch.setattr(albedo_cells, "send", lambda _frame: None)
    albedo_cells.refresh_work()
    assert timers == [albedo_cells.refresh_work]


# A cua-driver that answers MCP over stdio and runs until its stdin closes.
FAKE_CUA_DRIVER = """#!/usr/bin/env python3
import json, sys
for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    result = {"content": [{"type": "text", "text": "ok"}], "isError": False,
              "structuredContent": {"ok": True}}
    if request.get("method") == "initialize":
        result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}},
                  "serverInfo": {"name": "cua-driver", "version": "0.35.2"}}
    elif request.get("method") == "tools/list":
        result = {"tools": []}
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}),
          flush=True)
"""

# An ssh to `oldhost`, an unsupported platform with an old Python, so
# remote.connect degrades to command mode: a connection that holds no
# process or descriptor of its own, only the plugin's record of it.
FAKE_SSH = """#!/bin/sh
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
shift
exec env -i HOME="{home}" PATH="{old}:$PATH" SHELL="{old}/loginsh" /bin/sh -c "$*"
"""

OWNED = (
    "import albedo_cells\nprint(any(owns() for owns in albedo_cells.RESOURCE_OWNERS))"
)


# Each plugin that keeps a process or connection says so while it does.
def owned(kernel: Kernel) -> bool:
    done = kernel.execute(OWNED)
    assert done["status"] == "ok", done
    return str(done["output"]).strip() == "True"


def run_ok(kernel: Kernel, code: str) -> None:
    done = kernel.execute(code, timeout=60)
    assert done["status"] == "ok", done


def test_an_open_cua_driver_is_owned_until_closed() -> None:
    with contextlib.closing(Kernel(["cua"], host=lambda method, args: {})) as kernel:
        driver = Path(kernel.workspace) / "fake-cua-driver"
        driver.write_text(FAKE_CUA_DRIVER)
        driver.chmod(0o755)
        assert not owned(kernel)
        run_ok(
            kernel,
            f"cua.configure(executable={str(driver)!r}, socket='/tmp/fake-cua.sock')\n"
            "await cua.health()",
        )
        assert owned(kernel)
        run_ok(kernel, "await cua.close()")
        assert not owned(kernel)


def test_an_open_browser_is_owned_until_closed() -> None:
    with contextlib.closing(Kernel(["browser"])) as kernel:
        assert not owned(kernel)
        run_ok(kernel, "_browser = await browser.spawn()")
        assert owned(kernel)
        run_ok(kernel, "await _browser.close()")
        assert not owned(kernel)


def test_an_open_remote_connection_is_owned_until_closed() -> None:
    root = Path(tempfile.mkdtemp(prefix="fake-host-"))
    bin_, old, home = (root / name for name in ("ssh bin", "old", "home"))
    for directory in (bin_, old, home):
        directory.mkdir()
    (bin_ / "ssh").write_text(
        FAKE_SSH.format(home=shlex.quote(str(home)), old=shlex.quote(str(old)))
    )
    (old / "python3").write_text("#!/bin/sh\necho 3.9\n")
    (old / "uname").write_text(
        '#!/bin/sh\n[ "$1" = -m ] && echo unsupported || echo Linux\n'
    )
    # A login shell that sources no profile, which could reset PATH.
    (old / "loginsh").write_text(
        '#!/bin/sh\n[ "$1" = -l ] && shift\nexec /bin/sh "$@"\n'
    )
    for script in (bin_ / "ssh", old / "python3", old / "uname", old / "loginsh"):
        script.chmod(0o755)
    with contextlib.closing(
        Kernel(
            ["remote"],
            env={"PATH": f"{bin_}{os.pathsep}{os.environ['PATH']}"},
            host=lambda method, args: {},
        )
    ) as kernel:
        assert not owned(kernel)
        run_ok(
            kernel, "_rem = await remote.connect('oldhost')\nassert _rem._stdin is None"
        )
        assert owned(kernel)
        run_ok(kernel, "await _rem.close()")
        assert not owned(kernel)
