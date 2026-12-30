"""Exercise owner frames the daemon cannot generate, including malformed messages.

The real kernel must clean up children on invalid input while preserving pending
call races, live references and typed values without an SSH server.
"""

import contextlib
import json
import re
import socket
import struct
import sys
from pathlib import Path
from typing import Self

import wait
from kernel_owner_support import MAX_FRAME, ROOT, OwnerChannel

sys.path.insert(0, str(ROOT / "python"))
import albedo_cell_invoke
import albedo_proc
from albedo_plugins.remote import _encode_arg


def python(source: str) -> list[str]:
    """run() arguments for a few steps of Python in a child interpreter."""
    return [sys.executable, "-c", source]


class Channel:
    """An owner channel to a kernel with the run and files plugins, ready."""

    def __enter__(self) -> Self:
        self.stack = contextlib.ExitStack()
        try:
            self.channel = OwnerChannel(["run", "files"])
            self.stack.callback(self.channel.close)
            ready = self.channel.recv()
            assert ready["type"] == "ready"
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stack.close()


def test_malformed_frames_shutdown_and_clean_up_a_child() -> None:
    with Channel():
        frames = [
            [],
            None,
            {},
            {"type": "unknown"},
            {"type": "execute", "id": "x"},
            {"type": "execute", "id": "x", "code": 7},
            {"type": "execute", "id": "x", "code": "", "durable": 1},
            {"type": "execute", "id": "x", "code": "", "max_edge": True},
            {"type": "invoke", "id": []},
            {"type": "invoke", "id": "x", "args": {}},
            {"type": "invoke", "id": "x", "kwargs": []},
            {"type": "invoke", "id": "x", "await": 1},
            {"type": "invoke", "id": "x", "target": {"handle": "a", "pending": "b"}},
            {"type": "invoke", "id": "x", "target": {"handle": 1}},
            {"type": "reply", "id": "x", "value": []},
            {"type": "reply", "id": "x", "value": {"ok": 1, "value": None}},
            {"type": "reply", "id": "x", "value": {"ok": True}},
            {"type": "reply", "id": "x", "value": {"ok": False, "code": "bad"}},
            {"type": "interrupt", "id": "x", "reason": "other"},
            {"type": "restore", "id": "x", "path": None},
            {"type": "release", "handle": []},
            {"type": "job_stop", "id": []},
        ]
        payloads = [json.dumps(frame).encode() for frame in frames] + [b"{bad json"]
        wire_frames = [struct.pack(">I", len(data)) + data for data in payloads]
        wire_frames.append(struct.pack(">I", MAX_FRAME + 1))
        for wire in wire_frames:
            channel = OwnerChannel(["run"])
            try:
                assert channel.recv()["type"] == "ready"
                channel.invoke(
                    "child", name="run", args=python("import time; time.sleep(60)")
                )
                started = channel.wait_for(lambda frame: frame["type"] == "job_start")
                assert channel.process.stdin is not None
                channel.process.stdin.write(wire)
                channel.process.stdin.flush()
                status = channel.process.wait(timeout=5)
                # Cleanup reaps the child before the kernel kills its own group.
                with contextlib.suppress(FileNotFoundError, ProcessLookupError):
                    stat = Path(f"/proc/{started['pgid']}/stat").read_bytes()
                    assert channel.process.stdout is not None
                    raise AssertionError(
                        f"Kernel exited {status} on {wire!r}. "
                        f"Job {started['pgid']} started at {started['leader']}, "
                        f"observed start {albedo_proc.start_token(stat)}. "
                        f"Stat {stat!r}. Output {channel.process.stdout.read()!r}"
                    )
            finally:
                channel.close()


def test_extra_fields_and_missing_methods_keep_the_channel_open() -> None:
    with Channel() as case:
        reply = case.channel.invoke(
            "extra", name="files.read", args=["missing"], extra=True
        )
        assert not reply["ok"]
        assert not case.channel.invoke("missing")["ok"]
        case.channel.send({"type": "introspect", "id": "still-open", "extra": []})
        assert "run" in case.channel.recv_reply("still-open")["names"]


def test_a_dict_argument_arrives_as_the_dict_it_was() -> None:
    with Channel() as case:
        # Keys came back as strings, and a dict shaped like a reference, a
        # pending call or bytes was read as one.
        case.channel.send(
            {
                "type": "execute",
                "id": "echo",
                "code": "def echo(x):\n    return repr(x)",
            }
        )
        case.channel.wait_for(lambda f: f["type"] == "done" and f["id"] == "echo")
        for n, value in enumerate(
            (
                {1: "a", None: "b", 2.5: "c", b"k": "d"},
                {"__bytes__": "aGk="},
                {"__ref__": "h1"},
                {"pending": "p1"},
                {"__dict__": []},
            )
        ):
            wire = json.loads(json.dumps(_encode_arg(value)))
            reply = case.channel.invoke(f"echo{n}", name="echo", args=[wire])
            assert reply["ok"], reply
            assert reply["value"] == repr(value)


def test_pending_targets_resolve_calls_raced_ahead_of_their_reply() -> None:
    with Channel() as case:
        case.channel.send(
            {
                "type": "invoke",
                "id": "r1",
                "name": "run",
                "args": python("print('raced')"),
            }
        )
        # Send the method before reading the run reply. The child may already
        # have printed by the second frame, so ask for its complete output.
        raced = case.channel.invoke("r2", target={"pending": "r1"}, name="text")
        assert raced["ok"]
        assert raced["value"] == "raced\n"
        reply = case.channel.recv_reply("r1")
        assert reply["ok"]
        done = case.channel.invoke(
            "r3", target={"handle": reply["handle"]}, **{"await": True}
        )
        assert done["ok"]
        assert done["state"]["tail"] == raced["value"]


def test_interrupt_cancels_an_await_without_losing_the_reference() -> None:
    with Channel() as case:
        reply = case.channel.invoke(
            "job",
            name="run",
            args=python("import time; time.sleep(1); print('finished')"),
        )
        handle = reply["handle"]
        case.channel.send(
            {
                "type": "invoke",
                "id": "wait",
                "target": {"handle": handle},
                "await": True,
            }
        )
        # A mirror arrives after the await task has had a loop turn to start.
        case.channel.wait_for(lambda frame: frame["type"] == "mirror")
        case.channel.send({"type": "interrupt", "id": "wait"})
        cancelled = case.channel.recv_reply("wait")
        assert not cancelled["ok"]
        assert cancelled["cancelled"]
        finished = case.channel.invoke(
            "finish", target={"handle": handle}, **{"await": True}
        )
        assert finished["ok"]
        assert finished["state"]["tail"] == "finished\n"


def test_delayed_sigint_preserves_an_interrupted_job_await_note() -> None:
    with Channel() as case:
        # A signal delayed until the deadline's cancellation reaches a job
        # await must not replace that cancellation. The owner sends the
        # deadline after job_start, when the cell is in that await; a short
        # timeout_ms could fire while traced run() had not made the job yet.
        code = (
            "import signal\n"
            "def delayed_signal(frame, event, arg):\n"
            "    if (frame.f_code.co_name == '_wait' and event == 'exception'\n"
            "            and arg[0] is asyncio.CancelledError):\n"
            "        sys.settrace(None)\n"
            "        print('delayed signal')\n"
            "        signal.raise_signal(signal.SIGINT)\n"
            "    return delayed_signal\n"
            "sys.settrace(delayed_signal)\n"
            "await run(sys.executable, '-c', 'import time; time.sleep(10)')\n"
        )
        case.channel.send({"type": "execute", "id": "delayed-signal", "code": code})
        case.channel.wait_for(lambda frame: frame["type"] == "job_start")
        case.channel.send(
            {"type": "interrupt", "id": "delayed-signal", "reason": "deadline"}
        )
        result = case.channel.wait_for(lambda frame: frame["type"] == "done")
        assert result["status"] == "interrupted", result
        assert "delayed signal" in result["output"]
        assert "cell deadline exceeded" in result["output"]
        assert re.search(r"job [0-9a-f]+ is still running", result["output"])
        assert re.search(r"jobs\['[0-9a-f]+'\]", result["output"])


def test_a_deadline_landing_in_a_job_step_leaves_the_job_running() -> None:
    with Channel() as case:
        # The deadline's SIGINT runs in whatever task holds the main thread. A
        # job's own step there (claiming its group, slowed here as by a loaded
        # machine) must not take the interrupt meant for the cell.
        code = (
            "import albedo_proc, signal, time\n"
            "from pathlib import Path\n"
            "runtime = signal.getsignal(signal.SIGINT).__globals__\n"
            "token, steps = albedo_proc.leader_token, []\n"
            "def slow_token(pid):\n"
            "    if not steps:\n"
            "        try:\n"
            "            Path('job-step-ready').touch()\n"
            "            while runtime['STATE'].interrupt_capture is None:\n"
            "                time.sleep(0.01)\n"
            "        except KeyboardInterrupt:\n"
            "            steps.append('interrupted')\n"
            "            raise\n"
            "        steps.append(runtime['STATE'].interrupt_capture is not None)\n"
            "    return token(pid)\n"
            "albedo_proc.leader_token = slow_token\n"
            "job = run(sys.executable, '-c', 'import time; time.sleep(10)')\n"
            "await job\n"
        )
        case.channel.send({"type": "execute", "id": "slow-step", "code": code})
        marker = Path(case.channel.workspace, "job-step-ready")
        wait.wait_until(marker.exists, 10, "job never reached its step", interval=0.01)
        case.channel.send(
            {"type": "interrupt", "id": "slow-step", "reason": "deadline"}
        )
        result = case.channel.wait_for(lambda frame: frame["type"] == "done")
        case.channel.send(
            {
                "type": "execute",
                "id": "job-state",
                "code": "albedo_proc.leader_token = token\n(steps, job.ending)",
            }
        )
        state = case.channel.wait_for(lambda frame: frame["type"] == "done")
        assert result["status"] == "interrupted", result
        # True: the deadline arrived during the step, and the step finished.
        assert state["value"] == "([True], None)", state
        assert re.search(r"job [0-9a-f]+ is still running", result["output"]), result


def test_interrupt_for_a_queued_cell_lands_when_it_starts() -> None:
    with Channel() as case:
        case.channel.send(
            {"type": "execute", "id": "busy", "code": "import time; time.sleep(0.5)"}
        )
        case.channel.send({"type": "execute", "id": "queued", "code": "ran = True"})
        case.channel.send({"type": "interrupt", "id": "queued", "reason": "deadline"})
        busy = case.channel.wait_for(lambda f: f["type"] == "done")
        assert (busy["id"], busy["status"]) == ("busy", "ok")
        queued = case.channel.wait_for(lambda f: f["type"] == "done")
        assert (queued["id"], queued["status"]) == ("queued", "interrupted")
        assert "deadline exceeded" in queued["output"]
        case.channel.send({"type": "execute", "id": "check", "code": "'ran' in dir()"})
        check = case.channel.wait_for(lambda f: f["type"] == "done")
        assert check["value"] == "False"


def test_a_failing_pending_call_propagates_its_error() -> None:
    with Channel() as case:
        case.channel.send({"type": "invoke", "id": "f1", "name": "nope"})
        failure = case.channel.invoke("f2", target={"pending": "f1"}, name="tail")
        assert not failure["ok"]
        assert failure["error"]["ename"] == "LookupError"


def test_typed_composites_carry_a_reference_and_their_value() -> None:
    with Channel() as case:
        Path(case.channel.workspace, "note.txt").write_text(
            "needle one\nplain\nneedle two\n", encoding="utf-8"
        )
        reply = case.channel.invoke("i1", name="files.find", args=["needle", "."])
        assert reply["ok"]
        assert "handle" in reply
        value = reply["value"]
        assert value["__list__"] == "albedo_file_values.Rows"
        assert value["items"][0]["__class__"] == "albedo_plugins.files.Match"
        assert value["items"][0]["fields"]["line"] == 1
        assert len(value["items"]) == 2


def test_reference_arguments_resolve_back_to_live_objects() -> None:
    with Channel() as case:
        reply = case.channel.invoke("i1", name="run", args=["echo", "ref-roundtrip"])
        handle = reply["handle"]
        bad = case.channel.invoke(
            "i2", name="files.read", args=[{"__ref__": "not-a-handle"}]
        )
        assert not bad["ok"]
        assert bad["error"]["ename"] == "LookupError"
        # A live reference resolves to the object itself; the failure that follows
        # is the call's own, proving the marker never leaked through as a dict.
        answered = case.channel.invoke(
            "i3", name="files.read", args=[{"__ref__": handle}]
        )
        assert not answered["ok"]
        assert answered["error"]["ename"] != "LookupError"


def test_a_running_job_stays_addressable_past_the_reference_limit() -> None:
    with Channel() as case, socket.create_server(("127.0.0.1", 0)) as gate:
        gate.settimeout(15)
        reply = case.channel.invoke(
            "build",
            name="run",
            args=python(
                "import socket; "
                f"socket.create_connection({gate.getsockname()!r}).recv(1); "
                "print('built')"
            ),
        )
        assert reply["ok"], reply
        build = reply["handle"]
        child, _ = gate.accept()
        with child:
            for index in range(albedo_cell_invoke.LIVE_LIMIT):
                assert "handle" in case.channel.invoke(
                    f"jobs-{index}", name="jobs.copy"
                )
        done = case.channel.invoke("done", target={"handle": build}, **{"await": True})
        assert done["ok"], done
        assert done["state"]["exit_code"] == 0
        assert done["state"]["tail"] == "built\n"


def test_release_forgets_the_reference() -> None:
    with Channel() as case:
        reply = case.channel.invoke("i1", name="run", args=["true"])
        handle = reply["handle"]
        case.channel.send({"type": "release", "handle": handle})
        gone = case.channel.invoke("i2", target={"handle": handle}, name="poll")
        assert not gone["ok"]


def test_job_stop_unknown_job_answers_not_found() -> None:
    with Channel() as case:
        case.channel.send({"type": "job_stop", "id": "unknown-job"})
        reply = case.channel.wait_for(lambda f: f["type"] == "job_stop")
        assert reply == {
            "type": "job_stop",
            "id": "unknown-job",
            "ok": False,
            "error": "job not found",
            "code": "not_found",
        }


def test_job_stop_running_job_stops_and_confirms() -> None:
    with Channel() as case:
        case.channel.invoke(
            "child", name="run", args=python("import time; time.sleep(60)")
        )
        started = case.channel.wait_for(lambda f: f["type"] == "job_start")
        job_id = started["id"]
        case.channel.send({"type": "job_stop", "id": job_id})
        reply = case.channel.wait_for(lambda f: f["type"] == "job_stop")
        assert reply == {"type": "job_stop", "id": job_id, "ok": True}
        # The job also announces its exit
        ended = case.channel.wait_for(
            lambda f: f["type"] == "job" and f["id"] == job_id
        )
        assert ended["cleanup"]["gone"]
