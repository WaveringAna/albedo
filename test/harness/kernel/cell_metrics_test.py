"""Catch metrics leaking between cells or misclassifying failures.

Only the running kernel combines execute options, compilation, task contexts
and binding validation into the terminal frame. No daemon is needed.
"""

import json
from contextlib import closing
from typing import override

from albedo_cell_metrics import Observation
from albedo_trace import Trace
from kernel_owner_support import Frame, Kernel


def test_only_an_overflowing_selection_saturates_its_counter() -> None:
    observation = Observation()
    for _ in range(65535):
        observation.selection("spawn", "missing")
    assert observation.snapshot("ok", "")["saturated"] is False
    observation.selection("spawn", "missing")
    observation.selection("start", "ok")
    metrics = observation.snapshot("ok", "")
    assert metrics["spawn_missing"] == 65535
    assert metrics["start_ok"] == 1
    assert metrics["saturated"] is True


def test_binding_reasons_and_repeat_count_saturate_independently() -> None:
    observation = Observation()
    for _ in range(65535):
        observation.reject("run_timeout")
    assert observation.snapshot("ok", "")["saturated"] is False
    observation.reject("run_timeout")
    assert observation.binding_errors()["run_timeout"] == 65535
    assert observation.snapshot("ok", "")["saturated"] is True

    # The repeat sum can overflow before any one reason does.
    observation = Observation()
    for _ in range(32768):
        observation.reject("parallel_argument")
        observation.reject("display_content")
    observation.reject("display_content")
    assert observation.snapshot("ok", "")["saturated"] is False
    observation.reject("parallel_argument")
    assert observation.binding_errors()["repeated"] == 65535
    assert observation.snapshot("ok", "")["saturated"] is True


def test_only_binding_rejections_count_even_when_caught() -> None:
    with closing(Kernel(["run"])) as kernel:
        calls = """
from contextlib import suppress
with suppress(TypeError):
    display(None)
for invalid in (1, [1]):
    with suppress(TypeError):
        await parallel(invalid)
for limit in (65537, 100000, 10**7):
    with suppress(ValueError):
        output.read('native', limit=limit)
for timeout in (0, -1.0, 86401, float('nan')):
    with suppress(ValueError):
        run('true', timeout=timeout)
"""
        disabled = kernel.execute(calls)
        assert disabled["status"] == "ok", disabled
        assert "binding_errors_v1" not in disabled
        done = kernel.execute(calls, cell_metrics_v1=True)
        assert done["status"] == "ok", done
        assert done["binding_errors_v1"] == {
            "parallel_argument": 2,
            "display_content": 1,
            "output_limit": 3,
            "run_timeout": 4,
            "repeated": 6,
        }

        unrelated = kernel.execute(
            """
class BadTimeout:
    def __gt__(self, value):
        raise ValueError('timeout is in seconds')
async def fail():
    raise TypeError('parallel takes awaitables')
with suppress(TypeError):
    await parallel(fail())
with suppress(TypeError):
    display('ok', title=None)
with suppress(ValueError):
    run('true', timeout=BadTimeout())
job = await run('true', timeout=86400)
with suppress(ValueError):
    await job.wait_for('never', timeout=0)
with suppress(ValueError):
    job.read(limit=65537)
with suppress(ValueError):
    output.read(job.id, limit=-1)
with suppress(ValueError):
    await output.read_shell('shell', limit=65537)
assert output.read(job.id, limit=65536) == ''
raise ValueError('limit is at most 65536 per read')
""",
            cell_metrics_v1=True,
        )
        assert unrelated["status"] == "error", unrelated
        assert "ValueError: limit is at most 65536" in unrelated["output"], unrelated
        assert unrelated["binding_errors_v1"] == dict.fromkeys(
            done["binding_errors_v1"], 0
        )


def test_stage_requires_per_execute_opt_in_and_tracks_where_syntax_failed() -> None:
    with closing(Kernel([])) as kernel:
        assert "cell_metrics_v1" not in kernel.execute("pass")
        for code, stage in (
            ("return 1", "compile_error"),
            ("raise SyntaxError('from user code')", "runtime_error"),
        ):
            done = kernel.execute(code, cell_metrics_v1=True)
            assert done["status"] == "error", done
            assert done["cell_metrics_v1"]["stage"] == stage

        # A truthy integer is not an opt-in and must not reject the execute.
        ignored = kernel.execute("42", cell_metrics_v1=1)
        assert ignored["value"] == "42", ignored
        assert "cell_metrics_v1" not in ignored
        assert "binding_errors_v1" not in ignored


def test_interruption_stage_preserves_the_reason_without_changing_status() -> None:
    with closing(Kernel([])) as kernel:
        for reason, stage in (
            ("cancelled", "interrupted"),
            ("deadline", "deadline"),
            ("memory", "memory"),
        ):
            # Interrupt at the durable start barrier, without a timer or allocation.
            kernel.send(
                {
                    "type": "execute",
                    "id": reason,
                    "code": "pass",
                    "durable": True,
                    "cell_metrics_v1": True,
                }
            )
            kernel.wait_for(lambda f: f.get("method") == "cells.started")
            kernel.send({"type": "interrupt", "id": reason, "reason": reason})
            done = kernel.wait_for(lambda f: f["type"] == "done")
            assert done["status"] == "interrupted", done
            assert done["cell_metrics_v1"]["stage"] == stage


def test_failed_metrics_snapshot_cannot_replace_the_result() -> None:
    with closing(Kernel([])) as kernel:
        done = kernel.execute(
            """
import albedo_cell_metrics

def broken_snapshot(*args):
    raise MemoryError('optional report failed')

albedo_cell_metrics.Observation.snapshot = broken_snapshot
42
""",
            cell_metrics_v1=True,
        )
        assert done["status"] == "ok", done
        assert done["value"] == "42"
        assert "cell_metrics_v1" not in done
        assert "binding_errors_v1" not in done


def test_parallel_selection_counts_include_caught_errors_but_not_stale_tasks() -> None:
    def host(method: str, _args: object) -> object:
        assert method == "agents.self"
        return {"id": "me", "name": "owner", "depth": 0}

    with closing(Kernel(["agents"], host=host)) as kernel:
        done = kernel.execute(
            """
spawn, start = agents.self.spawn, agents.start
# Empty tasks fail after selection succeeds, before any host call.
errors = await parallel(
    spawn('a', name='child'),
    spawn('b', name='child'),
    spawn('c', name='child', model=' '),
    spawn('', name='child', model='p/m'),
    start('d', 'peer'),
    start('e', 'peer', prompts=42),
    start('f', 'peer', model='p/m', assistant_name='x' * 129),
    start('', 'peer', prompts='instructions'),
    return_exceptions=True,
)
assert all(isinstance(exc, (TypeError, ValueError)) for exc in errors)

gate = asyncio.Event()
async def late():
    await gate.wait()
    try:
        display(123)
    except TypeError:
        pass
    try:
        await start('late', 'peer')
    except TypeError:
        return 'caught'
late_task = asyncio.create_task(late())
""",
            cell_metrics_v1=True,
        )
        assert done["status"] == "ok", done
        assert done["cell_metrics_v1"] == {
            "stage": "ok",
            "spawn_ok": 1,
            "spawn_missing": 2,
            "spawn_invalid": 1,
            "start_ok": 1,
            "start_missing": 1,
            "start_invalid": 2,
            "saturated": False,
        }
        following = kernel.execute("gate.set()\nawait late_task", cell_metrics_v1=True)
        assert following["value"] == "'caught'", following
        assert following["cell_metrics_v1"] == {
            "stage": "ok",
            "spawn_ok": 0,
            "spawn_missing": 0,
            "spawn_invalid": 0,
            "start_ok": 0,
            "start_missing": 0,
            "start_invalid": 0,
            "saturated": False,
        }
        kernel.send({"type": "cell_claim", "id": "replay", "cell": done["id"]})
        replay = kernel.wait_for(lambda f: f["type"] == "cell_claim")
        assert replay["done"]["cell_metrics_v1"] == done["cell_metrics_v1"]
        assert replay["done"]["binding_errors_v1"] == done["binding_errors_v1"]
        assert following["binding_errors_v1"]["display_content"] == 0


def test_only_nested_finish_echoes_boolean_source_failure_hints() -> None:
    prepared: dict[str, object] = {}
    calls: list[str] = []
    finish: dict[str, object] = {}

    def host(method: str, args: object) -> object:
        calls.append(method)
        if method == "cells.prepare":
            return prepared
        if method == "cells.finish":
            assert isinstance(args, dict)
            finish.update(args)
        return None

    with closing(Kernel([], host=host)) as kernel:
        for index, (hint, expected) in enumerate(
            (
                ({"source_failed_v1": True}, True),
                ({"source_failed_v1": False}, False),
                ({}, None),
                ({"source_failed_v1": 1}, None),
                ({"source_failed_v1": "false"}, None),
            )
        ):
            for source, status in (
                ("{'answer': 42}", "ok"),
                ("raise ValueError(7)", "error"),
            ):
                calls.clear()
                finish.clear()
                prepared = {"id": f"copy-{index}-{status}", "source": source, **hint}
                done = kernel.execute(
                    """
try:
    result = await cells.run('saved')
except ValueError as error:
    result = error.args
result
"""
                )
                assert calls == ["cells.prepare", "cells.started", "cells.finish"]
                assert set(finish) == {"id", "outcome"}
                outcome = finish["outcome"]
                assert isinstance(outcome, dict)
                assert outcome["status"] == status
                assert done["status"] == "ok", done
                assert done["value"] == (source if status == "ok" else "(7,)")
                if expected is None:
                    assert "source_failed_v1" not in outcome
                else:
                    assert outcome["source_failed_v1"] is expected
                assert "source_failed_v1" not in repr(done)


class DeliveryKernel(Kernel):
    """Answer only the scripted host calls, with metadata outside their values."""

    replies: list[tuple[str, Frame]]

    @override
    def answer(self, call: Frame) -> None:
        method, reply = self.replies.pop(0)
        assert call["method"] == method
        self.send({"type": "reply", "id": call["id"], "value": reply})


def test_delivery_trace_keeps_timeout_and_check_distinct_without_leaking() -> None:
    timeout = {
        "serial": 10,
        "host_us": 900,
        "phase": "timeout",
        "before_us": 3,
        "wait_us": 890,
    }
    check = {
        "serial": 11,
        "previous_serial": 10,
        "host_us": 400,
        "phase": "answered",
        "before_us": 4,
        "wait_us": 370,
        "work": {"elapsed_us": 330, "requests": 2, "rate_limits": 1, "backoff_us": 70},
    }
    agent = {"serial": 12, "host_us": 200, "phase": "no_helper"}
    with closing(DeliveryKernel(["discord"])) as kernel:
        for mode in ("disabled", "enabled", "broken", "oversized"):
            kernel.replies = [
                (
                    "discord.send",
                    {
                        "ok": False,
                        "code": "timeout",
                        "message": "private error",
                        "delivery_v1": timeout,
                    },
                ),
                (
                    "discord.history",
                    {
                        "ok": True,
                        "value": [{"content": "private text"}],
                        "delivery_v1": check,
                    },
                ),
                ("agents.get", {"ok": True, "value": 42, "delivery_v1": agent}),
                ("agents.get", {"ok": True, "value": 43}),
                (
                    "agents.get",
                    {"ok": True, "value": 44, "delivery_v1": "private malformed hint"},
                ),
                ("private.method", {"ok": True, "value": 45, "delivery_v1": agent}),
            ]
            done = kernel.execute(
                f"""
import albedo_cells as runtime, itertools
runtime.monotonic_ns = itertools.count(0, 1234567).__next__
if {mode == "oversized"}:
    runtime.DELIVERY_BYTES = 1
if {mode == "broken"}:
    def broken_capture(*args, **kwargs):
        raise MemoryError("capture failed")
    runtime.CELL.get().trace.delivered = broken_capture
try:
    await discord.send('private channel', 'private text')
except DiscordError as exc:
    assert (exc.code, str(exc)) == ('timeout', 'private error')
else:
    raise AssertionError('missing failure')
assert await discord.history('private channel') == [dict(content='private text')]
for expected in [42, 43, 44]:
    assert await runtime.host('agents.get', dict(to='private session')) == expected
await runtime.host('private.method', dict())
""",
                cell_metrics_v1=mode != "disabled",
            )
            assert done["status"] == "ok" and done["value"] == "45", done
            assert not kernel.replies and "delivery" not in repr(done)
            (frame,) = kernel.observed("trace")
            trace = frame["trace"]
            # A pre-metrics daemon stores and exposes this field verbatim.
            assert set(trace) == {"activities", "changes", "truncated", "calls"}
            assert trace["calls"] == ["discord.history", "discord.send"]
            assert "private" not in repr(frame)
            if mode != "enabled":
                assert "delivery_json_v1" not in frame
                continue
            assert json.loads(frame["delivery_json_v1"]) == {
                "delivery": [
                    {
                        **timeout,
                        "method": "discord.send",
                        "kernel_us": 1234,
                        "ok": False,
                    },
                    {
                        **check,
                        "method": "discord.history",
                        "kernel_us": 1234,
                        "ok": True,
                    },
                    {**agent, "method": "agents.get", "kernel_us": 1234, "ok": True},
                ]
            }


def test_delivery_ignores_invalid_records_and_seals_with_the_trace() -> None:
    trace = Trace()
    hint = {
        "serial": 1,
        "phase": "answered",
        "host_us": (1 << 53) - 1,
        "before_us": 0,
        "wait_us": 20,
    }
    for invalid in (
        {"serial": True},
        {"serial": 0},
        {"previous_serial": 1 << 63},
        {"phase": "private"},
        {"host_us": 1 << 53},
        {"wait_us": -1},
        {"channel": "private"},
        {"work": {}},
        {
            "work": {
                "elapsed_us": 0,
                "requests": 1,
                "backoff_us": 0,
                "rate_limits": False,
            }
        },
    ):
        trace.delivered("discord.dm", 200, {**hint, **invalid}, ok=True)
    trace.delivered(
        "discord.dm",
        200,
        {"serial": 1, "phase": "timeout", "host_us": 3, "wait_us": 1},
        ok=False,
    )
    assert "delivery" not in trace.finish()
    assert not trace.delivery_report()
    trace.release()
    trace.delivered("discord.dm", 200, hint, ok=True)
    assert trace.delivery == []


def test_delivery_overflow_is_private_and_does_not_truncate_public_trace() -> None:
    hint = {"phase": "answered", "host_us": (1 << 53) - 1}
    with closing(DeliveryKernel([])) as kernel:
        for n in (16, 17):
            kernel.replies = [
                (
                    "agents.children",
                    {"ok": True, "value": [], "delivery_v1": {**hint, "serial": i}},
                )
                for i in range(1, n + 1)
            ]
            done = kernel.execute(
                f"""
import albedo_cells as runtime, itertools
runtime.monotonic_ns = itertools.count(0, 200000).__next__
for i in range({n}):
    await runtime.host('agents.children', {{}})
""",
                cell_metrics_v1=True,
            )
            assert done["status"] == "ok", done
            (frame,) = kernel.observed("trace")
            assert "delivery" not in repr(frame["trace"])
            assert frame["trace"]["truncated"] is False
            wire = frame["delivery_json_v1"]
            assert len(wire.encode()) <= 8192
            payload = json.loads(wire)
            assert ("delivery_truncated" in payload) == (n > 16)
            if n > 16:
                assert payload["delivery_truncated"] is True
            assert payload["delivery"] == [
                {
                    **hint,
                    "serial": i,
                    "method": "agents.children",
                    "kernel_us": 200,
                    "ok": True,
                }
                for i in range(1, 17)
            ]


def test_cancelled_host_call_does_not_report_a_late_reply() -> None:
    with closing(DeliveryKernel([])) as kernel:
        kernel.send(
            {
                "type": "execute",
                "id": "cancel",
                "code": """
from albedo_cells import host
await host('agents.get', {})
await host('agents.get', {})
""",
                "cell_metrics_v1": True,
            }
        )
        kernel.replies = [
            (
                "agents.get",
                {
                    "ok": True,
                    "value": 42,
                    "delivery_v1": {"serial": i, "host_us": 1, "phase": "no_helper"},
                },
            )
            for i in (1, 2)
        ]
        kernel.answer(kernel.wait_for(lambda f: f.get("method") == "agents.get"))
        call = kernel.wait_for(lambda f: f.get("method") == "agents.get")
        kernel.send({"type": "interrupt", "id": "cancel", "reason": "cancelled"})
        done = kernel.wait_for(lambda f: f["type"] == "done")
        assert done["status"] == "interrupted", done
        kernel.answer(call)
        assert kernel.execute("42", cell_metrics_v1=True)["value"] == "42"
        cancelled, following = kernel.observed("trace")
        payload = json.loads(cancelled["delivery_json_v1"])
        assert [row["serial"] for row in payload["delivery"]] == [1]
        assert "delivery" not in repr((cancelled["trace"], following))
