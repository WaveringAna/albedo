"""Catch unsafe output and comparison-boundary bugs that end-to-end timings cannot
force."""

import base64
import gzip
import io
import json
import sys
import tempfile
from compression import zstd
from contextlib import redirect_stdout
from pathlib import Path
from typing import Any

# The perf modules import each other as top-level modules, as perf/run.py
# does when it runs as a script.
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import pytest

from compare import compare, load_budgets, print_summary
from measurement import exited_kernels
from run import step_slope
from safety import SecretScanner
from transport import decode_request_body
from workloads import (
    NAMES,
    KernelReleased,
    ReleaseLog,
    await_pool,
    pool_cohort_ready,
    require_cohort,
    retained_kernel_pid,
)


def test_required_budgets_name_live_scenarios_and_metrics() -> None:
    budgets = load_budgets()
    assert set(budgets["required"]) <= set(NAMES)
    for scenario, metrics in budgets["required"].items():
        assert metrics, scenario
        assert set(metrics) <= set(budgets["metrics"]), scenario


def test_pool_memory_requires_both_held_kernels_and_the_sharing_cohort() -> None:
    processes = [
        {"pid": 1, "kind": "zygote"},
        {"pid": 2, "kind": "forked"},
        {"pid": 3, "kind": "forked"},
        {"pid": 4, "kind": "forked"},
        {"pid": 5, "kind": "forked"},
    ]
    held = {"first": 2, "second": 3}
    assert pool_cohort_ready(held, processes, ("first", "second"))
    # A released first kernel leaves the spare count unchanged but changes PSS
    # sharing.
    assert not pool_cohort_ready(
        {"second": 3}, processes[0:1] + processes[2:], ("first", "second")
    )
    assert not pool_cohort_ready(held, processes[1:], ("first", "second"))
    assert not pool_cohort_ready(held, processes[:-1], ("first", "second"))


def test_measurement_changes_reset_only_the_baseline_not_the_ceiling() -> None:
    budgets = {"metrics": {"cost": {"ceiling": 200, "floor": 10, "kind": "disk"}}}
    candidate = candidate_result(150)
    candidate["gated"]["cost"]["measurement"] = "rested-v2"
    compare(candidate, candidate_result(100), budgets)
    assert candidate["verdict"] == "pass"
    assert candidate["gated"]["cost"]["baseline"] is None
    assert "baseline_skipped" in candidate["gated"]["cost"]

    # The first passing measurement is a usable baseline for its contract.
    changed = candidate_result(161, 999)
    changed["gated"]["cost"]["measurement"] = "rested-v2"
    compare(changed, candidate, budgets)
    assert changed["gated"]["cost"]["verdict"] == "regressed"
    assert "baseline_skipped" not in changed["gated"]["cost"]

    candidate["gated"]["cost"]["value"] = 201
    compare(candidate, candidate_result(100), budgets)
    assert candidate["gated"]["cost"]["verdict"] == "over_budget"


def test_one_allocation_step_is_not_growth_per_cell() -> None:
    counts = range(6, 37, 5)
    ceiling = load_budgets()["metrics"]["kernel_cell_slope"]["ceiling"]
    steady = [(count, 6_500 * count) for count in counts]
    assert step_slope(steady) == 6_500
    # The 540 KB step can fall between any two checkpoints.
    for before in counts[:-1]:
        stepped = [(x, y + (552_960 if x > before else 0)) for x, y in steady]
        assert step_slope(stepped) == 6_500
    # A leak in every cell is still over the ceiling.
    assert step_slope([(x, y + 8_192 * x) for x, y in steady]) > ceiling


def test_a_replaced_kernel_cannot_be_measured_as_retained_cell_growth() -> None:
    class Log:
        def __init__(self, released: set[int]) -> None:
            self.pids = released

        def released(self, session: str, pid: int) -> bool:
            return session == "session" and pid in self.pids

        def tail(self) -> str:
            return "kernel 100 traceback"

    def gone(_pid: int) -> bool:
        return True

    logged, silent = Log({100}), Log(set())
    original = retained_kernel_pid({"session": 100}, "session", None, silent)
    assert (
        retained_kernel_pid({"session": 100}, "session", original, silent, gone) == 100
    )
    # The daemon logged releasing the measured kernel: void, so rerun.
    with pytest.raises(KernelReleased, match="pid 100 to 101"):
        retained_kernel_pid({"session": 101}, "session", original, logged, gone)
    with pytest.raises(KernelReleased, match="released its kernel"):
        retained_kernel_pid({}, "session", original, logged, gone)
    # Gone without a logged release: a crash, reported with the log.
    for held, now in (({"session": 101}, "101"), ({}, "None")):
        with pytest.raises(AssertionError) as caught:
            retained_kernel_pid(held, "session", original, silent, gone)
        assert not isinstance(caught.value, KernelReleased)
        for detail in (
            "kernel 100 exited without a logged release",
            now,
            "traceback",
        ):
            assert detail in str(caught.value)
    # Still running: the daemon lost it, logged release or not.
    for held in ({"session": 101}, {}):
        with pytest.raises(AssertionError) as caught:
            retained_kernel_pid(held, "session", original, logged, lambda pid: False)
        assert not isinstance(caught.value, KernelReleased)
        assert "still runs, untracked" in str(caught.value)


def test_a_pool_wait_is_void_once_a_held_session_logs_a_release() -> None:
    class Meter:
        def kernels(self) -> tuple[dict[str, int], list[dict[str, Any]]]:
            return {}, [{"pid": 1, "kind": "daemon"}]

    with tempfile.TemporaryDirectory() as directory:
        log = ReleaseLog(Path(directory) / "daemon.log")
        log.path.write_text("kernel released: session first pid 10 (automatic)\n")
        with pytest.raises(KernelReleased, match="session first released"):
            await_pool(Meter(), lambda held, _: False, "cohort", log, ("first",))
        # A release of a session the state does not need is no excuse.
        log.path.write_text("kernel released: session other pid 11 (automatic)\n")
        assert log.released("other")
        assert not log.released("first")


def test_a_checkpoint_without_the_cohort_is_void_only_after_a_logged_release() -> None:
    point = {"kernels": {}, "processes": [{"pid": 1, "kind": "zygote"}]}
    with tempfile.TemporaryDirectory() as directory:
        log = ReleaseLog(Path(directory) / "daemon.log")
        with pytest.raises(AssertionError, match="changed at warm checkpoint") as lost:
            require_cohort(point, ("first",), log, "warm")
        assert not isinstance(lost.value, KernelReleased)
        log.path.write_text("kernel released: session first pid 10 (automatic)\n")
        with pytest.raises(KernelReleased, match="before the warm checkpoint"):
            require_cohort(point, ("first",), log, "warm")


def test_the_release_log_matches_the_daemons_line_after_its_mark() -> None:
    with tempfile.TemporaryDirectory() as directory:
        log = ReleaseLog(Path(directory) / "daemon.log")
        assert not log.released("s", 10)
        log.path.write_text(
            "kernel released: session s pid 10 (automatic)\n"
            "kernel released: session t pid 20 (requested)\n"
        )
        assert log.released("s", 10)
        assert not log.released("s", 1)
        assert not log.released("t", 10)
        log.start = log.size()
        assert not log.released("s", 10)


def test_only_a_kernel_that_exited_mid_release_may_be_missing_from_the_tree() -> None:
    held = {"measured": 100, "released": 101}
    gone = {101}.__contains__
    # The daemon still holds a kernel its release is stopping: retake.
    assert exited_kernels(held, {100}, gone) == [101]
    # A zombie the tree listed has no memory left to measure either.
    assert exited_kernels(held, {100, 101}, gone) == [101]
    assert exited_kernels(held, {100, 101}, lambda pid: False) == []
    with pytest.raises(RuntimeError, match="live kernel 101 missing"):
        exited_kernels(held, {100}, lambda pid: False)


def candidate_result(value: float, noise: float = 0) -> dict[str, Any]:
    return {
        "commit": "candidate",
        "mode": "replay",
        "gated": {"cost": {"value": value, "noise": noise}},
    }


def test_baseline_noise_floor_and_absolute_budget_all_apply() -> None:
    budgets = {"metrics": {"cost": {"ceiling": 200, "floor": 10, "kind": "memory"}}}
    baseline = candidate_result(100, 5)
    baseline["commit"] = "baseline"
    assert compare(candidate_result(115), baseline, budgets)["verdict"] == "pass"
    assert (
        compare(candidate_result(116), baseline, budgets)["gated"]["cost"]["verdict"]
        == "regressed"
    )
    assert (
        compare(candidate_result(201, 100), baseline, budgets)["gated"]["cost"][
            "verdict"
        ]
        == "over_budget"
    )


def test_byte_increase_is_not_hidden_by_memory_noise() -> None:
    budgets = {"metrics": {"cost": {"ceiling": 2000, "floor": 1000, "kind": "bytes"}}}
    assert (
        compare(candidate_result(1011, 999), candidate_result(1000, 999), budgets)[
            "verdict"
        ]
        == "fail"
    )


def test_advisory_drift_keeps_the_absolute_budget_blocking() -> None:
    budgets = {
        "metrics": {"cost": {"ceiling": 200, "kind": "bytes"}},
        "advisory_drift": True,
    }
    baseline = candidate_result(100)
    result = compare(candidate_result(150), baseline, budgets)
    assert result["gated"]["cost"]["verdict"] == "regressed"
    assert result["verdict"] == "pass"
    assert compare(candidate_result(201), baseline, budgets)["verdict"] == "fail"


def test_disk_regression_ignores_the_percentage_share() -> None:
    budgets = {
        "metrics": {"cost": {"ceiling": 600_000, "floor": 6_000, "kind": "disk"}}
    }
    baseline = candidate_result(446_000, 1_000)
    assert compare(candidate_result(451_000), baseline, budgets)["verdict"] == "pass"
    assert compare(candidate_result(457_000), baseline, budgets)["verdict"] == "fail"


def test_absolute_process_cost_and_retained_growth_have_distinct_limits() -> None:
    budgets = {
        "metrics": {
            "cost": {
                "ceiling": 200,
                "floor": 10,
                "kind": "memory",
                "comparison": "absolute",
            }
        }
    }
    baseline = candidate_result(100)
    result = compare(candidate_result(199), baseline, budgets)
    assert result["verdict"] == "pass"
    assert "regression_limit" not in result["gated"]["cost"]
    assert compare(candidate_result(201), baseline, budgets)["verdict"] == "fail"

    # Retained BEAM gates still catch growth even if the candidate is noisy.
    budgets["metrics"]["cost"]["comparison"] = "regression"
    result = compare(candidate_result(116, 100), baseline, budgets)
    assert result["gated"]["cost"]["verdict"] == "regressed"
    assert result["gated"]["cost"]["regression_limit"] == 110
    with pytest.raises(ValueError):
        budgets["metrics"]["cost"]["comparison"] = "typo"
        compare(candidate_result(199), baseline, budgets)


def test_summary_explains_failures_and_recomparison_discards_stale_acceptance() -> None:
    budgets = {"metrics": {"cost": {"ceiling": 200, "floor": 10, "kind": "disk"}}}
    result = compare(candidate_result(150), candidate_result(100), budgets)
    output = io.StringIO()
    with redirect_stdout(output):
        print_summary(result)
    assert "performance verdict: fail" in output.getvalue()
    assert "regression limit 110.0" in output.getvalue()
    assert "perf/accepted.toml" in output.getvalue()

    result["gated"]["cost"]["value"] = 201
    compare(result, budgets=budgets)
    assert "accept" not in result["gated"]["cost"]
    assert "regression_limit" not in result["gated"]["cost"]
    output = io.StringIO()
    with redirect_stdout(output):
        print_summary(result)
    assert "perf/budgets.toml" in output.getvalue()
    assert "perf/accepted.toml" not in output.getvalue()


def test_rejects_credentials_split_across_sse_deltas_without_replacing_output() -> None:
    secret = "private-value-for-this-test"
    scanner = SecretScanner(extra=[secret])
    chunks = [secret[:11], secret[11:]]
    body = "".join(
        "data: " + json.dumps({"choices": [{"delta": {"content": chunk}}]}) + "\n\n"
        for chunk in chunks
    )
    recording = {"status": 200, "body": base64.b64encode(body.encode()).decode()}
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / "output.json"
        path.write_text("previous output")
        with pytest.raises(ValueError, match="credential value"):
            scanner.write_json(path, recording)
        assert path.read_text() == "previous output"


def test_rejects_encoded_credentials_and_key_shapes() -> None:
    scanner = SecretScanner(extra=["test-secret-value"])
    for content in ("test%2Dsecret%2Dvalue", "sk-" + "x" * 32):
        with pytest.raises(ValueError):
            scanner.check(content)


def test_decode_request_body_handles_plain_gzip_and_zstd() -> None:
    payload = b'{"model":"test","messages":[{"role":"user","content":"hi"}]}'
    assert decode_request_body(payload, None) == payload
    assert decode_request_body(gzip.compress(payload), "gzip") == payload
    assert decode_request_body(zstd.compress(payload), "zstd") == payload
    assert decode_request_body(zstd.compress(payload), " ZSTD ") == payload
