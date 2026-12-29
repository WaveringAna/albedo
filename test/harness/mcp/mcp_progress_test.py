"""The `mcp.call` binding's side of MCP progress: where the daemon's
`mcp_progress` frames go, and what a cancelled call asks of the daemon.

A defect prints server progress into a quick call's output, prints a line for
every update of a long call, lets an unlabelled or multi-line server message
into the cell, hands a progress function nothing or the wrong call's updates,
or leaves a cancelled cell's call running on the server because the daemon was
never asked to cancel it. A stub host reaches the binding's logic, and a real
kernel over stdio the frames it trades with the daemon; the daemon's
forwarding, rate limit, and cancellation of the request belong to
apps/albedo/test/albedo/assembly/composition/mcp/mcp_call_test.gleam,
mcp_conformance_test
and extensions/mcp/test.
"""

import asyncio
import contextlib
import io
import itertools
import threading
from collections.abc import Callable
from dataclasses import dataclass, field
from types import TracebackType
from typing import Self, cast, override
from unittest import mock

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

import hypothesis_profiles
from albedo_api import HostError, Record
from albedo_plugins import mcp as binding
from albedo_protocol import Event
from kernel_owner_support import Frame, Kernel

PREFIX = "[mcp progress reported by the server] docs/build "


@dataclass
class Host:
    """The daemon's routes: `mcp.call` waits until `release` is set, after
    the test has sent the call's progress; every call is kept."""

    release: asyncio.Event = field(default_factory=asyncio.Event)
    called: asyncio.Event = field(default_factory=asyncio.Event)
    calls: list[tuple[str, dict[str, object]]] = field(default_factory=list)

    async def __call__(self, route: str, args: dict[str, object]) -> object:
        self.calls.append((route, args))
        if route == "mcp.call":
            self.called.set()
            await self.release.wait()
            return {"result": {"content": [], "isError": False}}
        return True

    def key(self) -> str:
        calls = (args for route, args in self.calls if route == "mcp.call")
        return cast("str", next(calls)["progress"])


def update(key: str, progress: float, message: str | None = None) -> Event:
    payload = {"key": key, "progress": progress, "total": 3.0, "message": message}
    return {"type": "event", "id": key, "name": "mcp_progress", "payload": payload}


async def call_with(
    host: Host,
    updates: list[tuple[float, str | None]],
    progress: Callable[[Record], object] | bool | None = None,
) -> str:
    """What one call printed while the daemon sent `updates` for it, and for
    another call."""
    mcp = binding.Mcp(host, HostError)
    printed = io.StringIO()
    with contextlib.redirect_stdout(printed):
        call = asyncio.create_task(mcp.call("docs/build", {}, on_progress=progress))
        await host.called.wait()
        for amount, message in updates:
            await binding._handle_progress(update(host.key(), amount, message))
            await binding._handle_progress(update("another call", amount))
        host.release.set()
        await call
        settle()
    return printed.getvalue()


def settle() -> None:
    """Waits for the threads that give a progress function its updates."""
    for thread in threading.enumerate():
        if thread.name.startswith("mcp progress "):
            thread.join(10)


def test_a_quick_call_prints_nothing_of_its_progress() -> None:
    printed = asyncio.run(call_with(Host(), [(1, "one"), (2, "two")]))
    assert printed == ""


def test_a_long_call_prints_a_labelled_line_with_the_message_quoted() -> None:
    with mock.patch.object(binding, "QUIET_S", 0.0):
        printed = asyncio.run(call_with(Host(), [(1, 'say "hi"'), (2, "two")]))
    # Updates a moment apart: only the first is printed.
    assert printed == PREFIX + '1/3 at 0s: "say \\"hi\\""\n'


def test_progress_false_prints_nothing() -> None:
    with mock.patch.object(binding, "QUIET_S", 0.0):
        printed = asyncio.run(call_with(Host(), [(1, "one")], progress=False))
    assert printed == ""


def test_a_progress_function_gets_its_own_calls_updates_newest_last() -> None:
    given: list[Record] = []
    updates: list[tuple[float, str | None]] = [(1, "one"), (2, None), (2.5, None)]
    printed = asyncio.run(call_with(Host(), updates, progress=given.append))
    assert printed == ""
    # Updates that arrive while the function runs replace each other, so it
    # sees some of them, in order, always the newest.
    seen = [(r.progress, r.total, r.message) for r in given]
    assert seen[-1] == (2.5, 3.0, None)
    assert seen == sorted(seen, key=lambda r: r[0])
    assert set(seen) <= {(1, 3.0, "one"), (2, 3.0, None), (2.5, 3.0, None)}


def test_a_blocking_progress_function_holds_up_neither_result_nor_cancel() -> None:
    stuck = threading.Event()

    def callback(started: threading.Event) -> Callable[[Record], None]:
        def blocking(_: Record) -> None:
            started.set()
            stuck.wait(30)

        return blocking

    async def answered() -> None:
        host = Host()
        mcp = binding.Mcp(host, HostError)
        entered = threading.Event()
        call = asyncio.create_task(
            mcp.call("docs/build", {}, on_progress=callback(entered))
        )
        await host.called.wait()
        await binding._handle_progress(update(host.key(), 1))
        assert await asyncio.to_thread(entered.wait, 5)
        host.release.set()
        await asyncio.wait_for(call, timeout=5)

    async def cancelled() -> Host:
        host = Host()
        mcp = binding.Mcp(host, HostError)
        entered = threading.Event()
        call = asyncio.create_task(
            mcp.call("docs/build", {}, on_progress=callback(entered))
        )
        await host.called.wait()
        await binding._handle_progress(update(host.key(), 1))
        assert await asyncio.to_thread(entered.wait, 5)
        call.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await asyncio.wait_for(call, timeout=5)
        return host

    try:
        asyncio.run(answered())
        host = asyncio.run(cancelled())
        assert host.calls[-1][0] == "mcp.cancel"
    finally:
        stuck.set()
        settle()


def test_call_waits_for_a_progress_callback_that_is_about_to_finish() -> None:
    entered = threading.Event()
    finished = threading.Event()
    release = threading.Event()

    def callback(_: Record) -> None:
        entered.set()
        release.wait(5)
        finished.set()

    async def run_call() -> None:
        host = Host()
        call = asyncio.create_task(
            binding.Mcp(host, HostError).call("docs/build", on_progress=callback)
        )
        await host.called.wait()
        await binding._handle_progress(update(host.key(), 1))
        assert await asyncio.to_thread(entered.wait, 5)
        timer = threading.Timer(0.2, release.set)
        timer.start()
        host.release.set()
        await call

    asyncio.run(run_call())
    assert finished.is_set()


def test_progress_number_rejects_bool() -> None:
    with pytest.raises(TypeError):
        binding._number(True)


def test_a_progress_function_that_raises_is_dropped_with_a_note() -> None:
    def broken(_: Record) -> None:
        raise ValueError("nope")

    updates: list[tuple[float, str | None]] = [(1, None), (2, None)]
    printed = asyncio.run(call_with(Host(), updates, progress=broken))
    assert printed.count("raised ValueError") == 1


def test_a_tool_argument_named_progress_stays_a_tool_argument() -> None:
    async def called() -> Host:
        host = Host()
        host.release.set()
        await binding.Mcp(host, HostError).call("docs/build", progress=3)
        return host

    route, args = asyncio.run(called()).calls[0]
    assert (route, args["arguments"]) == ("mcp.call", {"progress": 3})


def test_an_async_progress_function_is_refused() -> None:
    async def later(_: Record) -> None:
        return None

    mcp = binding.Mcp(Host(), HostError)
    with pytest.raises(TypeError):
        asyncio.run(mcp.call("docs/build", {}, on_progress=later))


def test_a_cancelled_call_asks_the_daemon_to_cancel_it() -> None:
    async def cancelled() -> Host:
        host = Host()
        mcp = binding.Mcp(host, HostError)
        call = asyncio.create_task(mcp.call("docs/build", {}))
        await host.called.wait()
        call.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await call
        return host

    host = asyncio.run(cancelled())
    key = host.key()
    assert host.calls[-1] == ("mcp.cancel", {"name": "docs/build", "progress": key})
    assert key not in binding._PROGRESS


class SigintHost(Host):
    """A daemon whose `mcp.call` meets the kernel's interrupt as SIGINT: the
    call is sent, then KeyboardInterrupt is raised before it awaits."""

    @override
    async def __call__(self, route: str, args: dict[str, object]) -> object:
        if route != "mcp.call":
            return await super().__call__(route, args)
        self.calls.append((route, args))
        raise KeyboardInterrupt


def test_an_interrupt_raised_before_the_call_awaits_still_cancels_it() -> None:
    host = SigintHost()
    with pytest.raises(KeyboardInterrupt):
        asyncio.run(binding.Mcp(host, HostError).call("docs/build", {}))
    assert host.calls[-1] == (
        "mcp.cancel",
        {"name": "docs/build", "progress": host.key()},
    )


class Cell:
    """The binding in a real kernel, with no daemon: one cell whose
    `mcp.call` the test answers itself."""

    def __init__(self) -> None:
        def host(method: str, _: object) -> object:
            listing = method in ("mcp.list", "editor_mcp.list")
            return {"operations": [], "next": None} if listing else None

        self.kernel = Kernel(["run", "mcp"], host=host)

    def __enter__(self) -> Self:
        return self

    def __exit__(
        self,
        _type: type[BaseException] | None,
        _error: BaseException | None,
        _traceback: TracebackType | None,
    ) -> None:
        self.kernel.close()

    def started(self, code: str) -> Frame:
        """Runs `code` as the cell and returns its `mcp.call` frame, unanswered."""
        self.kernel.send({"type": "execute", "id": "s/c1", "code": code})
        return self.kernel.wait_for(
            lambda f: f["type"] == "call" and f["method"] == "mcp.call", timeout=15
        )

    def done(self) -> Frame:
        return self.kernel.wait_for(
            lambda f: f["type"] == "done" and f["id"] == "s/c1", timeout=15
        )


def test_a_progress_frame_reaches_the_running_calls_cell() -> None:
    with Cell() as cell:
        call = cell.started(
            "import sys\n"
            "sys.modules['albedo_plugins.mcp'].QUIET_S = 0\n"
            "await mcp.call('docs/build')\n"
            "print('done')"
        )
        key = cast("dict[str, object]", call["args"])["progress"]
        payload = {"key": key, "progress": 2, "total": 3, "message": "halfway"}
        cell.kernel.send(
            {
                "type": "event",
                "id": "frame-1",
                "name": "mcp_progress",
                "payload": payload,
            }
        )
        result = {"result": {"content": [], "isError": False}}
        cell.kernel.send(
            {"type": "reply", "id": call["id"], "value": {"ok": True, "value": result}}
        )
        done = cell.done()
        assert done["status"] == "ok", done
        assert done["output"] == PREFIX + '2/3 at 0s: "halfway"\ndone\n'


def test_an_interrupted_cells_call_asks_the_daemon_to_cancel_it() -> None:
    with Cell() as cell:
        call = cell.started("await mcp.call('docs/build')")
        key = cast("dict[str, object]", call["args"])["progress"]
        cell.kernel.send({"type": "interrupt", "id": "s/c1", "reason": "cancelled"})
        cancel = cell.kernel.wait_for(
            lambda f: f["type"] == "call" and f["method"] == "mcp.cancel", timeout=15
        )
        assert cancel["args"] == {"name": "docs/build", "progress": key}
        cell.kernel.answer(cancel)
        assert cell.done()["status"] != "ok"


@settings(max_examples=hypothesis_profiles.cases(100))
@given(st.lists(st.floats(0, 10, allow_nan=False), min_size=1, max_size=4000))
def test_an_hour_of_updates_prints_tens_of_spaced_lines(gaps: list[float]) -> None:
    # Updates come a few seconds apart or less, for up to an hour.
    ages = [age for age in itertools.accumulate(gaps) if age <= 3600]
    clock = [0.0]
    with mock.patch.object(binding.time, "monotonic", lambda: clock[0]):
        progress = binding._Progress("docs/build", target=None)
        printed: list[float] = []
        with contextlib.redirect_stdout(io.StringIO()):
            for age in ages:
                clock[0] = age
                before = progress.printed
                progress.report({"progress": age, "total": None, "message": None})
                if progress.printed != before:
                    printed.append(age)
    assert all(age >= binding.QUIET_S for age in printed)
    for earlier, later in zip(printed, printed[1:], strict=False):
        assert later - earlier >= min(
            max(later / 5, binding.MIN_GAP_S), binding.MAX_GAP_S
        )
    assert len(printed) <= 80


def test_updates_every_tenth_of_a_second_for_an_hour_print_under_eighty_lines() -> None:
    clock = [0.0]
    with mock.patch.object(binding.time, "monotonic", lambda: clock[0]):
        progress = binding._Progress("docs/build", target=None)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            for tick in range(36_000):
                clock[0] = tick / 10
                progress.report({"progress": tick, "total": None, "message": None})
    assert 20 < len(out.getvalue().splitlines()) <= 80


def test_search_score_rejects_bool() -> None:
    assert binding._score({"score": True}) == 0
