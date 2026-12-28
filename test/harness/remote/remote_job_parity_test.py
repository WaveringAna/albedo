"""A job reads the same wherever it ran: here, on a remote kernel, or over a
connection that fell back to running each command over ssh."""

import asyncio
import contextlib
import hashlib
import inspect
import os
import sys
import tempfile
from collections.abc import Callable
from pathlib import Path
from types import SimpleNamespace
from typing import Any, Self
from unittest.mock import patch
from urllib.request import build_opener

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

import albedo_capture
import albedo_cells
import hypothesis_profiles
import scratch
import subproc
from albedo_capture import Capture
from albedo_plugins import remote
from albedo_plugins import run as local_run
from fixtures.python_api import plugin_api
from fixtures.remote_host.remote_host_support import (
    FAKE_SSH,
    FakeHostError,
    command_gate,
    daemon_host,
)
from fixtures.uv_release.uv_release_support import UvRelease

# Temporary workspaces and homes go under this run's scratch directory, which
# is removed at exit.
scratch.claim("harness")


async def outcome(
    call: Callable[..., Any], *args: Any, **kwargs: Any
) -> tuple[str, object]:
    """What a job read gave: its value, or the kind of error it refused with."""
    try:
        value = call(*args, **kwargs)
        if inspect.isawaitable(value):
            value = await value
    except Exception as error:  # noqa: BLE001
        # A remote refusal arrives as RemoteExecutionError naming the
        # remote one.
        return ("refused", getattr(error, "ename", type(error).__name__))
    return ("value", str(value))


def captured(job: local_run.Job) -> Capture:
    """A local job's capture, with the spill state the kernel's capture keeps."""
    assert isinstance(job.capture, Capture)
    return job.capture


def end_processes(argv: list[bytes]) -> None:
    """Kill this user's processes whose command line is exactly `argv`."""
    if Path("/proc").is_dir():
        for entry in Path("/proc").iterdir():
            try:
                if (entry / "cmdline").read_bytes().split(b"\0")[:-1] == argv:
                    os.kill(int(entry.name), 9)
            except OSError, ValueError:
                pass
        return
    # Darwin has no /proc; ps prints the command line space-joined.
    want = b" ".join(argv)
    listing = subproc.run(
        ["ps", "-axww", "-o", "pid=", "-o", "command="],
        capture_output=True,
        check=False,
    )
    for line in listing.stdout.splitlines():
        pid, _, cmd = line.strip().partition(b" ")
        if cmd == want:
            with contextlib.suppress(OSError, ValueError):
                os.kill(int(pid), 9)


# Sizes on each side of the preview window, the whole-read and pipe replay
# limit, and the in-memory retention, then small ones.
EDGES = [0, 1, 65535, 65536, 65537, 1048575, 1048576, 1048577, 2097152 + 10]
outputs = st.builds(
    lambda chunk, size: (chunk * (size // len(chunk) + 1))[:size],
    st.binary(min_size=1, max_size=40)
    | st.sampled_from([b"x", b"\x00", b"line \xce\xb1\n"]),
    st.sampled_from(EDGES) | st.integers(0, 3000),
)
reads = st.lists(
    st.tuples(st.integers(-1, 2097162), st.sampled_from([0, 1, 9, 65536, 65537])),
    max_size=3,
)
previews = st.lists(
    st.tuples(
        st.sampled_from(["head", "tail"]),
        st.integers(0, 70000),
        st.none() | st.integers(0, 3),
    ),
    max_size=3,
)


class Hosts:
    """A job run on a remote host, or by a connection that fell back to
    running each command over ssh, reads exactly like the same job run here:
    the same bytes saved, pages, previews and refusals, exit code, and stage
    outcomes. The host is this machine through a loopback ssh."""

    def __enter__(self) -> Self:
        self.stack = contextlib.ExitStack()
        try:
            self.home = tempfile.mkdtemp(prefix="albedo-remote-home-")
            self.workspace = Path(tempfile.mkdtemp(prefix="albedo-remote-ws-"))
            environment = patch.dict(
                os.environ,
                {
                    "HOME": self.home,
                    "PATH": str(Path(FAKE_SSH).parent)
                    + os.pathsep
                    + os.environ["PATH"],
                    "ALBEDO_HOME": str(Path(self.home) / ".albedo"),
                    "ALBEDO_SSH": "loopback",
                    "SHELL": "/bin/sh",
                },
            )
            environment.start()
            self.stack.callback(environment.stop)
            opener = patch("urllib.request._opener", build_opener(UvRelease()))
            opener.start()
            self.stack.callback(opener.stop)
            self.loop = asyncio.new_event_loop()
            self.stack.callback(self.loop.close)
            # Jobs capture as the kernel's do, spilling past 1 MiB to a directory
            # the kernel names at boot.
            previous = albedo_capture.STATE.spill_dir
            albedo_capture.prune_spills(tempfile.mkdtemp(prefix="albedo-spills-"))
            self.stack.callback(setattr, albedo_capture.STATE, "spill_dir", previous)
            api = plugin_api(
                self.loop,
                daemon_host,
                FakeHostError,
                albedo_cells.background_capture,
                64 * 1024,
                lambda _event: None,
                lambda close: None,
                lambda cls: None,
                2,
                ["run", "files", "work", "skills", "remote"],
            )
            remote.configured.clear()
            remote.connections.clear()
            remote.setup(api)
            local_run.setup(api)
            connect = remote.Remote().connect
            self.rem = self.run_async(connect(python=sys.executable))
            self.fallback = self.run_async(
                connect(python=sys.executable, modules=["definitely-not-a-module"])
            )
            assert "degraded" in repr(self.fallback), repr(self.fallback)
            self.stack.callback(lambda: self.run_async(self.fallback.close()))
            self.stack.callback(lambda: self.run_async(self.rem.close()))
            self.starts = {
                "local": local_run.run,
                "remote": self.rem.run,
                "fallback": self.fallback.run,
            }
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stack.close()

    def run_async(self, coroutine: Any) -> Any:
        return self.loop.run_until_complete(coroutine)

    def written(self, data: bytes) -> str:
        path = self.workspace / f"data-{hashlib.sha256(data).hexdigest()}"
        path.write_bytes(data)
        return str(path)

    async def observe(
        self,
        job: Any,
        data: bytes,
        reads: list[tuple[int, int]],
        previews: list[tuple[str, int, int | None]],
        label: str,
    ) -> dict[str, Any]:
        await job
        saved = Path(await job.save(str(self.workspace / f"saved-{label}")))
        observed: dict[str, Any] = {
            "exit": (job.exit_code, job.timed_out),
            "saved": (await asyncio.to_thread(saved.read_bytes)) == data,
            "whole": await outcome(job.read),
        }
        for offset, limit in reads:
            observed[f"read {offset} {limit}"] = await outcome(
                job.read, offset=offset, limit=limit
            )
        for kind, n, lines in previews:
            observed[f"{kind} {n} {lines}"] = await outcome(
                getattr(job, kind), n, lines=lines
            )
        return observed


def test_a_job_reads_the_same_wherever_it_ran() -> None:
    with Hosts() as hosts:

        @settings(max_examples=hypothesis_profiles.cases(15))
        @given(outputs, st.integers(0, 255), reads, previews)
        def check(
            data: bytes,
            code: int,
            reads: list[tuple[int, int]],
            previews: list[tuple[str, int, int | None]],
        ) -> None:
            program = (
                "import sys; sys.stdout.buffer.write(open(sys.argv[1], 'rb').read());"
                " sys.stdout.flush(); sys.exit(int(sys.argv[2]))"
            )
            path = hosts.written(data)

            async def case() -> dict[str, dict[str, Any]]:
                seen: dict[str, dict[str, Any]] = {}
                for label, start in hosts.starts.items():
                    job = start(sys.executable, "-c", program, path, str(code))
                    seen[label] = await hosts.observe(job, data, reads, previews, label)
                return seen

            seen = hosts.run_async(case())
            assert seen["local"]["saved"]
            assert seen["local"]["exit"] == (code, False)
            assert seen["remote"] == seen["local"]
            assert seen["fallback"] == seen["local"]

        check()


def test_a_pipeline_ends_the_same_wherever_it_ran() -> None:
    with Hosts() as hosts:

        @settings(max_examples=hypothesis_profiles.cases(10))
        @given(
            outputs.filter(lambda data: len(data) <= 1048576),
            st.integers(0, 3),
            st.integers(0, 3),
            st.binary(max_size=200),
        )
        def check(data: bytes, upstream: int, downstream: int, stdin: bytes) -> None:
            producer = (
                "import sys; sys.stdin.buffer.read();"
                " sys.stdout.buffer.write(open(sys.argv[1], 'rb').read());"
                " sys.exit(int(sys.argv[2]))"
            )
            copy = (
                "import sys; sys.stdout.buffer.write(sys.stdin.buffer.read());"
                " sys.exit(int(sys.argv[1]))"
            )
            path = hosts.written(data)

            async def case() -> dict[str, dict[str, Any]]:
                seen: dict[str, dict[str, Any]] = {}
                for label in ("local", "remote"):
                    start = hosts.starts[label]
                    job = start(
                        sys.executable, "-c", producer, path, str(upstream), stdin=stdin
                    ).pipe(sys.executable, "-c", copy, str(downstream))
                    observed = await hosts.observe(job, data, [], [], label)
                    stages = await job.stage_outcomes()
                    observed["stages"] = [
                        (stage["exit_code"], stage["timed_out"]) for stage in stages
                    ]
                    seen[label] = observed
                return seen

            seen = hosts.run_async(case())
            assert seen["local"]["stages"] == [(upstream, False), (downstream, False)]
            assert seen["local"]["saved"]
            assert seen["remote"] == seen["local"]

        check()


def test_a_late_pipe_refuses_past_the_replay_limit_wherever_it_ran() -> None:
    with Hosts() as hosts:
        program = (
            'import sys; sys.stdout.buffer.write(b"x" * (int(sys.argv[1]) - 1)'
            ' + b"\\xff")'
        )
        count = "import sys; print(len(sys.stdin.buffer.read()))"

        async def case(start: Callable[..., Any]) -> tuple[str, str]:
            exact = start(sys.executable, "-c", program, "1048576")
            await exact
            piped = await exact.pipe(sys.executable, "-c", count).text()
            over = start(sys.executable, "-c", program, "1048577")
            await over
            try:
                await over.pipe(sys.executable, "-c", count)
            except (ValueError, remote.RemoteExecutionError) as error:
                return piped.strip(), str(error)
            raise AssertionError("a late pipe past the replay limit was accepted")

        for label in ("local", "remote"):
            piped, refusal = hosts.run_async(case(hosts.starts[label]))
            assert piped == "1048576"
            assert "pipe replay limit" in refusal
            assert "job.save(path)" in refusal


def test_output_past_the_disk_cap_refuses_the_same_wherever_it_ran() -> None:
    with Hosts() as hosts:
        # 16 MiB are kept on disk; past that, reads and saves refuse instead
        # of returning a prefix, and a save leaves its destination alone.
        program = "import sys; sys.stdout.buffer.write(b'c' * (16777216 + 1))"
        cap = 16777216

        async def case(label: str) -> dict[str, tuple[str, object]]:
            destination = hosts.workspace / f"kept-{label}"
            destination.write_bytes(b"keep me")
            job = hosts.starts[label](sys.executable, "-c", program)
            await job
            seen = {
                "end": await outcome(job.read, offset=cap + 1, limit=0),
                "whole": await outcome(job.read),
                "save": await outcome(job.save, str(destination)),
                "kept": await outcome(job.read, offset=cap - 10, limit=10),
                "lost": await outcome(job.read, offset=cap, limit=1),
            }
            assert destination.read_bytes() == b"keep me", label
            return seen

        spills = Path(hosts.home, ".albedo-remote", "output")
        earlier = set(spills.iterdir()) if spills.is_dir() else set()
        local = hosts.run_async(case("local"))
        assert local["kept"] == ("value", "c" * 10)
        assert local["whole"] == ("refused", "ValueError")
        assert local["save"] == ("refused", "ValueError")
        assert local["lost"] == ("refused", "ValueError")
        for label in ("remote", "fallback"):
            assert hosts.run_async(case(label)) == local
        # The remote kernel spills in its user's home: a shared /tmp directory
        # another user owns would refuse every spill.
        assert spills.is_dir() and set(spills.iterdir()) - earlier, spills


def test_a_pipe_attached_at_once_streams_past_retention() -> None:
    with Hosts() as hosts:
        # Remotely the pipes ride in the run call's frame and are attached
        # before the job's output is read, however the frames cross the
        # channel; a pipe sent on its own could arrive after 1 MiB was read.
        program = "print('s' * 2000000, end='')"
        for label in ("local", "remote"):
            whole = hosts.workspace / f"whole-{label}.txt"
            job = (
                hosts.starts[label](sys.executable, "-c", program)
                .pipe("tee", str(whole))
                .pipe("wc", "-c")
            )
            assert hosts.run_async(job.text()).strip() == "2000000"
            assert whole.read_bytes() == b"s" * 2000000


def test_a_call_chained_on_a_failed_call_fails_with_it() -> None:
    with Hosts() as hosts:
        # run() without a program refuses at once; the pipe that rode in its
        # frame must be answered with a failure, not left waiting an hour.
        job = hosts.rem.run().pipe("cat")
        with pytest.raises(remote.RemoteError):
            hosts.run_async(asyncio.wait_for(job, 10))


def test_a_running_job_and_a_failed_rename_leave_the_destination() -> None:
    with Hosts() as hosts:

        async def case(label: str) -> tuple[tuple[str, object], tuple[str, object]]:
            start = hosts.starts[label]
            kept = hosts.workspace / f"protected-{label}"
            kept.write_bytes(b"keep me")
            running = start(sys.executable, "-c", "import time; time.sleep(0.5)")
            early = await outcome(running.save, str(kept))
            await running
            directory = hosts.workspace / f"not-a-file-{label}"
            directory.mkdir()
            (directory / "keep").write_bytes(b"preserved")
            before = set(hosts.workspace.iterdir())
            into_directory = await outcome(running.save, str(directory))
            assert set(hosts.workspace.iterdir()) == before, label
            assert (directory / "keep").read_bytes() == b"preserved", label
            assert kept.read_bytes() == b"keep me", label
            return early, into_directory

        local = hosts.run_async(case("local"))
        assert local[0][0] == "refused"
        assert local[1][0] == "refused"
        assert hosts.run_async(case("remote")) == local


def test_a_fallback_job_keeps_stdin_stderr_and_exit_status() -> None:
    with Hosts() as hosts:
        program = (
            "import hashlib, sys;"
            " print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest());"
            " print('stderr preserved', file=sys.stderr); sys.exit(7)"
        )
        for data in ("héllo\n" * 10000, b"binary\x00\xff" * 20000):
            job = hosts.fallback.run(sys.executable, "-c", program, stdin=data)
            hosts.run_async(asyncio.wait_for(job, 5))
            expected = data.encode() if isinstance(data, str) else data
            text = job.read()
            assert hashlib.sha256(expected).hexdigest() in text
            assert "stderr preserved" in text
            assert (job.exit_code, job.timed_out) == (7, False)


def test_a_fallback_deadline_ends_while_a_descendant_holds_output() -> None:
    with Hosts() as hosts:
        # The loopback ssh's shell leaves its sleep holding stdout after the
        # client is killed: the deadline reports the client's exit instead of
        # waiting for an end of output that never comes.
        job = hosts.fallback.run("sleep", "8894", timeout=0.2)
        hosts.stack.callback(end_processes, [b"sleep", b"8894"])
        hosts.run_async(asyncio.wait_for(job, 5))
        assert job.timed_out
        assert job.exit_code is not None
        assert "the remote command may still be running" in job.tail()


def test_a_spill_reads_live_and_a_damaged_one_refuses() -> None:
    with Hosts() as hosts:
        # Past 1 MiB a job's output goes to a spill file: pages read it while
        # the job runs, and a spill that failed, shrank or vanished refuses a
        # page or a save rather than answer short.
        async def refuses(
            call: Callable[..., Any], *args: Any, message: str, **kwargs: Any
        ) -> None:
            try:
                value = call(*args, **kwargs)
                if inspect.isawaitable(value):
                    await value
            except (OSError, ValueError, RuntimeError) as error:
                assert message in str(error)
            else:
                pytest.fail("accepted incomplete output")

        protected = hosts.workspace / "protected-spill.bin"
        protected.write_bytes(b"keep me")

        async def live_spill() -> None:
            written = asyncio.Event()
            original_write = Capture.write_bytes

            def write(capture: Capture, data: bytes | bytearray | memoryview) -> None:
                original_write(capture, data)
                if capture is live.capture and capture.seen >= 2097152:
                    written.set()

            async with command_gate() as (gate, connected), asyncio.timeout(5):
                program = (
                    "import sys;"
                    " sys.stdout.buffer.write(b'x' * 2097152); sys.stdout.flush();"
                    + gate
                    + "sys.stdout.buffer.write(b'end'); sys.stdout.flush()"
                )
                with patch.object(Capture, "write_bytes", write):
                    live = local_run.run(sys.executable, "-c", program)
                    await written.wait()
                child = await asyncio.shield(connected)
                assert live.duration is None
                assert live.read(offset=1048576 - 2, limit=10) == "x" * 10
                await refuses(live.save, protected, message="await job")
                spill = captured(live).spill
                assert spill is not None
                assert (await asyncio.to_thread(Path(spill).stat)).st_mode & 0o077 == 0
                # The disk fails after a whole prefix reached the spill.
                with patch.object(
                    captured(live)._spill_file,
                    "write",
                    side_effect=OSError("disk full"),
                ):
                    child.close()
                    await live
            assert captured(live)._spill_file is None
            assert live.tail(3) == "end"
            await refuses(
                live.read, offset=1048576, limit=1, message="refusing incomplete output"
            )
            await refuses(live.save, protected, message="refusing incomplete output")

        async def unopened_spill() -> None:
            blocked = hosts.workspace / "not-a-spill-directory"
            blocked.write_text("blocked")
            with patch.object(albedo_capture.STATE, "spill_dir", str(blocked)):
                failed = local_run.run(
                    sys.executable, "-c", "print('f' * 2097152, end='')"
                )
                await failed
            assert failed.tail(10) == "f" * 10
            assert captured(failed).spill is None
            await refuses(
                failed.read,
                offset=1048576,
                limit=1,
                message="refusing incomplete output",
            )
            await refuses(failed.save, protected, message="refusing incomplete output")

        async def damaged_spill(damage: str) -> None:
            job = local_run.run(sys.executable, "-c", "print('s' * 2097152, end='')")
            await job
            path = captured(job).spill
            assert path is not None
            spill = Path(path)
            if damage == "shorten":
                await asyncio.to_thread(spill.write_bytes, b"short")
            else:
                await asyncio.to_thread(spill.unlink)
            message = "incomplete" if damage == "shorten" else "No such file"
            before = set(hosts.workspace.iterdir())
            await refuses(job.read, offset=1048576, limit=10, message=message)
            await refuses(job.save, protected, message=message)
            assert set(hosts.workspace.iterdir()) == before

        hosts.run_async(live_spill())
        hosts.run_async(unopened_spill())
        for damage in ("shorten", "remove"):
            hosts.run_async(damaged_spill(damage))
        assert protected.read_bytes() == b"keep me"


def test_pruning_scans_at_most_once_a_day(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(
        albedo_capture.STATE, "spill_dir", albedo_capture.STATE.spill_dir
    )
    clock = [1_700_000_000.0]
    monkeypatch.setattr(albedo_capture, "time", SimpleNamespace(time=lambda: clock[0]))
    directory = Path(tempfile.mkdtemp(prefix="albedo-prune-"))
    stamp = directory / ".pruned"

    def prunes() -> bool:
        old = directory / "old.txt"
        old.write_text("old")
        os.utime(old, (1, 1))
        albedo_capture.prune_spills(str(directory))
        assert albedo_capture.STATE.spill_dir == str(directory)
        return not old.exists()

    fresh, nested = directory / "fresh.txt", directory / "nested"
    fresh.write_text("fresh")
    os.utime(fresh, (clock[0], clock[0]))
    nested.mkdir()
    os.utime(nested, (1, 1))
    (directory / "loop").symlink_to("loop")
    assert prunes()
    assert fresh.exists()
    assert nested.exists()
    clock[0] += 24 * 3600 - 1
    assert not prunes()
    clock[0] += 1
    assert prunes()
    os.utime(stamp, (clock[0] + 60, clock[0] + 60))
    assert prunes()

    os.utime(fresh, (clock[0] - 60, clock[0] - 60))
    stamp.unlink()
    stamp.symlink_to(fresh)
    assert prunes()
    assert fresh.stat().st_mtime == clock[0] - 60
    stamp.unlink()
    os.mkfifo(stamp)
    assert prunes()
