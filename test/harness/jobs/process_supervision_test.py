"""OS process-group identity and shutdown races need controlled child processes
rather than flaky daemon timing."""

import asyncio
import os
import select
import signal
import subprocess
import sys
from collections.abc import Awaitable, Callable, Sequence
from pathlib import Path
from typing import Any, cast
from unittest import mock

import pytest

import albedo_cells
import albedo_proc
import subproc
from albedo_api import HostError
from albedo_plugins import run as plugin
from fixtures.python_api import plugin_api
from wait import wait_until

ROOT = Path(__file__).resolve().parents[3]

LOOP = asyncio.new_event_loop()
asyncio.set_event_loop(LOOP)
albedo_proc.reap_stopped_safely(LOOP)
EVENTS: list[dict[str, object]] = []


StopJob = Callable[[str], Awaitable[dict[str, object] | None]]


def install(on_stop_job: Callable[[StopJob], None] | None = None) -> None:
    plugin.setup(
        plugin_api(
            version=1,
            loop=LOOP,
            host=lambda method, args: (_ for _ in ()).throw(
                RuntimeError("no host in tests")
            ),
            error_type=HostError,
            capture=albedo_cells.background_capture,
            preview=albedo_cells.PREVIEW,
            send=EVENTS.append,
            on_shutdown=lambda close: None,
            background_handle=lambda _: None,
            on_stop_job=on_stop_job or (lambda _: None),
        )
    )


def run(coro: Any) -> Any:
    return LOOP.run_until_complete(coro)


def start(command: str, timeout: float = 300) -> plugin.Job:
    """Start a shell line as a job without waiting for it; supervision is the
    same for any program, and a shell makes descendants easy to arrange."""
    return plugin.start(["/bin/sh", "-c", command], timeout)


def wait(job: plugin.Job) -> Any:
    return run(job)


def present(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    else:
        return True


def pid_present(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    else:
        return True


def ready(job: plugin.Job, marker: str = "ready") -> None:
    """Wait for the job to print `marker`. A shell that has not yet run its
    first line cannot be said to refuse a signal or to have started a child, and
    how soon it runs one depends on the machine's load, not on the code."""
    if marker in job.tail():
        return
    seen = asyncio.Event()

    class Watcher:
        broken = False

        def write(self, _data: bytes) -> None:
            if marker in job.tail():
                seen.set()

        def end(self) -> None:
            seen.set()

    watcher = cast("plugin.Feed", Watcher())
    job.outlet.feeds.append(watcher)
    try:
        if marker not in job.tail() and not job.outlet.closed:
            run(asyncio.wait_for(seen.wait(), 30))
    except TimeoutError:
        raise AssertionError(f"job never printed {marker!r}") from None
    finally:
        if watcher in job.outlet.feeds:
            job.outlet.feeds.remove(watcher)
    assert marker in job.tail(), f"job exited before printing {marker!r}"


def pid_from(output: str) -> int:
    return int(output.strip().splitlines()[0])


def fresh() -> None:
    """A plugin with no jobs, recording the events it reports."""
    EVENTS.clear()
    install()


def test_deadline_ends_the_whole_group() -> None:
    fresh()
    # The deadline must outlast the shell's first lines on a loaded machine,
    # so wait for the child's pid before relying on the deadline to end it.
    job = start("sleep 30 & echo $!; wait", timeout=2)
    ready(job, "\n")
    wait(job)
    assert job.timed_out
    assert job.termination is not None and job.group is not None
    assert job.termination.gone
    assert not present(job.group.pgid)
    assert not pid_present(pid_from(job.tail()))
    assert "deadline exceeded after 2s" in job.tail()
    assert "terminated" in job.tail()


def test_command_exit_ends_descendants_that_hold_no_output() -> None:
    fresh()
    job = start("sleep 30 >/dev/null 2>&1 & echo $!; exit 0", timeout=30)
    run(asyncio.wait_for(job, 10))  # no wait for the deadline
    grandchild = pid_from(job.tail())
    assert not job.timed_out
    assert job.termination is not None
    assert job.termination.gone
    assert not pid_present(grandchild)


def test_command_exit_leaves_what_a_process_that_left_the_group_parents() -> None:
    fresh()
    # Like ssh with ControlPersist: a master forks its proxy, daemonizes out
    # of the job (setsid), and outlives it; the proxy stays in the group.
    # A plain background child is an orphan once the command ends.
    script = (
        "import os, sys, time\n"
        "if os.fork() == 0:\n"
        "    proxy = os.fork()\n"
        "    if proxy == 0:\n"
        "        os.execvp('sleep', ['sleep', '31'])\n"
        "    os.setsid()\n"
        "    print('proxy', proxy, 'master', os.getpid(), flush=True)\n"
        "    os.execvp('sleep', ['sleep', '32'])\n"
        "orphan = os.fork()\n"
        "if orphan == 0:\n"
        "    os.execvp('sleep', ['sleep', '33'])\n"
        "print('orphan', orphan, flush=True)\n"
        "time.sleep(0.5)\n"
    )
    job = plugin.start([sys.executable, "-c", script], 30)
    wait(job)
    pids = dict(zip(*[iter(job.tail().split())] * 2, strict=True))
    proxy, master, orphan = (int(pids[name]) for name in ("proxy", "master", "orphan"))
    try:
        ending, group = job.termination, job.group
        assert ending is not None and group is not None
        assert ending.gone, ending
        assert "kept 1 that a process which left the group" in ending.note
        assert pid_present(proxy)
        assert pid_present(master)
        assert not pid_present(orphan)
        # A stop or a deadline still ends everything in the group.
        assert run(albedo_proc.end(group)).gone
        assert albedo_proc.live_members(group.pgid) == []
    finally:
        os.kill(proxy, 9)
        os.kill(master, 9)


def test_stop_escalates_and_is_retryable() -> None:
    fresh()
    job = start("trap '' TERM; echo ready; while :; do sleep 0.2; done", timeout=30)
    try:
        ready(job)  # the trap is installed before the first signal is sent
        assert job.poll() is None  # still running
        ending = run(job.stop())
        assert ending.gone
        assert ending.signals == ("SIGTERM", "SIGKILL")
        assert run(job.stop()) is ending  # a reached verdict is not re-run
        run(job)
        assert job.id in plugin.retained
    finally:
        run(job.stop())


def test_surviving_group_stays_owned_and_is_surfaced() -> None:
    """A group that outlives KILL stays owned and is reported, not forgotten."""
    fresh()
    terminate = albedo_proc.terminate

    async def quick_terminate(
        groups: Sequence[albedo_proc.Group], *args: float, **kwargs: float
    ) -> list[albedo_proc.Termination]:
        return await terminate(groups, term=0.01, kill=0.02)

    with (
        mock.patch.object(albedo_proc, "terminate", quick_terminate),
        mock.patch.object(albedo_proc, "alive", return_value=True),
        mock.patch.object(albedo_proc, "current", return_value=True),
        mock.patch.object(plugin, "SHUTDOWN_TERM", 0.01),
        mock.patch.object(plugin, "SHUTDOWN_KILL", 0.02),
    ):
        job = start("true")
        wait(job)
        assert job.termination is not None
        assert not job.termination.gone
        assert job.id in plugin.active  # surviving work stays owned
        assert job.id not in plugin.retained
        assert "cleanup failed" in job.tail()
        run(plugin.close())
    cleanup = [event for event in EVENTS if event.get("type") == "cleanup"]
    assert len(cleanup) == 1
    assert any(
        "SURVIVED" in failure for failure in cast("list[str]", cleanup[0]["failures"])
    )


def test_ladder_reports_gone_and_refuses_reuse() -> None:
    fresh()
    # A group this test made and reaped, not a guessed number: a guessed
    # pgid can belong to a live process on a host with a large pid range,
    # and terminate would signal it.
    ended = run(asyncio.create_subprocess_exec("true", start_new_session=True))
    run(ended.wait())
    gone = albedo_proc.Group(ended.pid)
    assert not albedo_proc.alive(gone)
    ending = run(albedo_proc.terminate([gone]))
    assert ending[0].signals == ()
    assert ending[0].gone
    leader = run(asyncio.create_subprocess_shell("sleep 30", start_new_session=True))
    try:
        # Linux and Darwin both give a process an identity beyond its pid.
        assert albedo_proc.leader_token(leader.pid) is not None
        group = albedo_proc.Group(leader.pid, "not-the-leader-we-created")
        assert not albedo_proc.alive(group)
        assert present(leader.pid)  # and it was left alone
    finally:
        run(albedo_proc.terminate([albedo_proc.Group(leader.pid)]))
        run(leader.wait())


def test_stop_before_spawn_and_immediate_cancellation_keep_ownership() -> None:
    fresh()

    async def check() -> None:
        job = start("sleep 30")
        ending = await job.stop()
        await job
        assert ending.gone
        if job.group is not None:
            assert not present(job.group.pgid)
        assert job.id not in plugin.active
        cancelled = start("sleep 30")
        cancelled.task.cancel()
        await asyncio.sleep(0)
        await cancelled.stop()
        if cancelled.group is not None:
            assert not present(cancelled.group.pgid)
        assert cancelled.id not in plugin.active

    run(check())


def test_retrying_failed_cleanup_releases_quota() -> None:
    fresh()
    from unittest.mock import patch

    async def refused(
        groups: Sequence[albedo_proc.Group], *args: Any, **kwargs: Any
    ) -> list[albedo_proc.Termination]:
        return [
            albedo_proc.Termination(group.pgid, (), False, ("fixture refusal",))
            for group in groups
        ]

    job = start("true")
    with patch.object(albedo_proc, "terminate", side_effect=refused):
        wait(job)
    assert job.id in plugin.active
    assert run(job.stop()).gone
    assert job.id not in plugin.active
    assert cast("dict[str, object]", EVENTS[-1]["cleanup"])["gone"]


def test_a_stop_request_reports_a_group_that_survived() -> None:
    """The daemon asks a kernel to stop a job it cannot reach itself, such as
    one on a remote kernel; a surviving group must not answer as stopped."""
    fresh()
    from unittest.mock import patch

    async def refused(
        groups: Sequence[albedo_proc.Group], *args: Any, **kwargs: Any
    ) -> list[albedo_proc.Termination]:
        return [
            albedo_proc.Termination(group.pgid, (), False, ("fixture refusal",))
            for group in groups
        ]

    handlers: list[StopJob] = []
    install(on_stop_job=handlers.append)
    [stop] = handlers
    job = start("echo ready; sleep 30", timeout=30)
    try:
        ready(job)
        with patch.object(albedo_proc, "terminate", side_effect=refused):
            answer = run(stop(job.id))
        assert not answer["ok"], answer
        assert "SURVIVED" in answer["error"]
        assert "fixture refusal" in answer["error"]
        assert run(stop(job.id)) == {"ok": True}
        assert job.group is not None
        assert not present(job.group.pgid)
    finally:
        run(job.stop())


def test_helper_watchdog_terminates_native_code_even_if_alarm_was_ignored() -> None:
    fresh()
    helper = ROOT / "python" / "albedo_signal.py"
    code = (
        f"import sys; sys.path.insert(0, {str(helper.parent)!r})\n"
        "import ctypes, runpy, signal, albedo_layout, albedo_proc\n"
        "signal.signal(signal.SIGALRM, signal.SIG_IGN)\n"
        # Scale the helper's timer and start it at the native hold so
        # interpreter startup cannot consume the alarm before the stall.
        "alarm_seconds = 0\n"
        "def arm(seconds):\n"
        "    global alarm_seconds\n"
        "    alarm_seconds = seconds\n"
        "signal.alarm = arm\n"
        "pause = ctypes.PyDLL(None).pause\n"
        "async def stuck(*args, **kwargs):\n"
        "    print('ready', flush=True)\n"
        "    signal.setitimer(signal.ITIMER_REAL, alarm_seconds / 15)\n"
        "    pause()\n"
        "albedo_proc.terminate = stuck\n"
        "sys.argv = ['helper', '{\"targets\": []}']\n"
        f"runpy.run_path({str(helper)!r}, run_name='__main__')\n"
    )
    with subproc.popen(
        [sys.executable, "-c", code],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    ) as process:
        assert process.stdout is not None
        try:
            readable, _, _ = select.select([process.stdout], [], [], 10)
            assert readable, "helper never reached the native stall"
            stdout, stderr = process.communicate(timeout=10)
            assert stdout == b"ready\n", stderr
            assert process.returncode == (-signal.SIGALRM), stderr
        finally:
            process.kill()


def test_start_token_reads_a_kernel_stat_line() -> None:
    fresh()
    line = (
        b"1234 (some cmd) S 1 1234 1234 0 -1 4194560 "
        b"1 0 0 0 5 3 0 0 20 0 3 0 987654 1 2"
    )
    assert albedo_proc.start_token(line) == "987654"
    assert albedo_proc.start_token(b"nonsense") is None


# macOS answers EPERM to a signal for a group that holds only zombies.
def test_eperm_with_no_live_member_is_a_gone_group() -> None:
    group = albedo_proc.Group(1)
    for members, expected in (([], False), ([7], True), (None, True)):
        with (
            mock.patch.object(albedo_proc.sys, "platform", "darwin"),
            mock.patch.object(os, "killpg", side_effect=PermissionError),
            mock.patch.object(albedo_proc, "live_members", return_value=members),
        ):
            assert albedo_proc.alive(group) == expected, members


@pytest.mark.skipif(sys.platform != "darwin", reason="reads Darwin's process list")
def test_a_zombie_only_group_ends_without_the_process_table() -> None:
    script = (
        "import os, time\n"
        "pid = os.fork()\n"
        "if pid == 0:\n"
        "    os.setpgid(0, 0)\n"
        "    os._exit(0)\n"
        "print(pid, flush=True)\n"
        "time.sleep(60)\n"
    )
    parent = subproc.popen(
        [sys.executable, "-c", script], stdout=subprocess.PIPE, text=True
    )
    assert parent.stdout is not None
    try:
        pgid = int(parent.stdout.readline())
        group = albedo_proc.Group(pgid)
        wait_until(
            lambda: albedo_proc.darwin_group(pgid) == [(pgid, True)],
            10,
            "the child never became a zombie",
            interval=0.01,
        )
        with mock.patch.object(
            subprocess, "run", side_effect=subprocess.TimeoutExpired("ps", 0.5)
        ):
            assert albedo_proc.live_members(pgid) == []
            assert not albedo_proc.alive(group)
            ending = run(asyncio.wait_for(albedo_proc.terminate([group]), 1))[0]
        assert ending.gone, ending
        assert ending.signals == ()
        assert ending.note == ""
    finally:
        parent.stdout.close()
        parent.kill()
        parent.wait()
