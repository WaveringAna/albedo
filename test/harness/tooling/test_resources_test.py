"""Host resource policy must honor cgroup ancestors and not scale with huge CPU counts.

Daemon E2E cannot change its host's memory or cgroup layout to cover these rules.
"""

import os
import sys
import tempfile
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from hypothesis import given
from hypothesis import strategies as st

import hypothesis_profiles
import resources

_ = hypothesis_profiles.PROFILE  # loads the gate profile

MIB = resources.MIB
# Below this much available memory one E2E lane does not fit its budget.
FLOOR = resources.E2E_LANE_MEMORY * 8 // 3


def plan_or_none(cpus: int, memory: int, quota: int) -> dict[str, int] | None:
    try:
        return resources.plan(cpus, memory, quota)
    except ValueError as error:
        assert "available memory" in str(error)
        return None


# Hosts from one CPU to far past the caps, memory around the floor and up to
# 128 GiB, and a quota that may be anything up to the host's processors.
hosts = st.integers(1, 512).flatmap(
    lambda cpus: st.tuples(
        st.just(cpus),
        st.one_of(
            st.integers(0, 4096), st.integers(4096, 131072), st.just(FLOOR // MIB)
        ).map(lambda mib: mib * MIB),
        st.integers(1, cpus),
    )
)


@given(hosts, st.integers(0, 131072).map(lambda mib: mib * MIB))
def test_lanes_follow_memory_and_cpus_and_fit_the_budget(
    host: tuple[int, int, int], more: int
) -> None:
    cpus, memory, quota = host
    workers = plan_or_none(cpus, memory, quota)
    # Too little memory for one E2E lane is refused, never a zero plan.
    assert (workers is None) == (memory * 3 // 4 // 2 < resources.E2E_LANE_MEMORY)
    if workers is None:
        return
    lanes = workers["go"]
    assert 1 <= lanes <= 4
    assert lanes <= max(1, cpus // 4)
    assert workers["e2e"] == 2 * lanes
    for field in resources.FIELDS:
        assert workers[field] >= 1
    # Computing lanes follow the quota; waiting E2E lanes follow the host.
    assert workers["gleam"] <= 4 * quota
    assert workers["build"] <= quota
    host_wide = resources.plan(cpus, memory, cpus)
    for field in ("e2e", "go", "harness"):
        assert workers[field] == host_wide[field]
    # Every reservation together fits three quarters of the memory.
    reserved = (
        lanes * resources.E2E_LANE_MEMORY
        + workers["gleam"] * 4 * MIB
        + workers["harness"] * resources.HARNESS_WORKER_MEMORY
        + workers["build"] * 128 * MIB
    )
    assert reserved <= memory * 3 // 4
    # More memory never takes a lane away.
    richer = resources.plan(cpus, memory + more, quota)
    for field in resources.FIELDS:
        assert richer[field] >= workers[field]


def test_a_frozen_plan_is_not_rediscovered() -> None:
    frozen = dict.fromkeys(resources.ENVIRONMENT, "1")
    with (
        mock.patch.dict(os.environ, frozen),
        mock.patch.object(resources, "available_memory", return_value=0),
    ):
        assert set(resources.limits().values()) == {1}


def test_cgroup_headroom_includes_parent_usage() -> None:
    with tempfile.TemporaryDirectory() as root:
        parent = Path(root)
        child = parent / "child"
        child.mkdir()
        (parent / "memory.max").write_text(str(1000 * resources.MIB))
        (parent / "memory.current").write_text(str(900 * resources.MIB))
        (child / "memory.max").write_text("max")
        stat = parent / "memory.stat"
        with mock.patch.object(resources, "cgroups", return_value=[child, parent]):
            assert resources.available_memory() == 100 * resources.MIB
            for fields, credit in (
                ({"inactive_file": 50, "file_dirty": 0, "file_writeback": 0}, 50),
                ({"inactive_file": 80, "file_dirty": 30, "file_writeback": 10}, 40),
                ({"inactive_file": 80, "file_dirty": 50, "file_writeback": 40}, 0),
                ({"inactive_file": 80, "file_dirty": 30}, 0),
            ):
                stat.write_text("".join(f"{k} {v * MIB}\n" for k, v in fields.items()))
                assert resources.available_memory() == (100 + credit) * MIB
            stat.write_text("inactive_file many\n")
            assert resources.available_memory() == 100 * MIB
            stat.unlink()
            (child / "memory.max").write_text(str(2000 * MIB))
            (child / "memory.current").write_text(str(1950 * MIB))
            (child / "memory.stat").write_text(
                f"inactive_file {500 * MIB}\nfile_dirty 0\nfile_writeback 0\n"
            )
            assert resources.available_memory() == 100 * MIB


def test_cpu_quota_limits_builds_but_not_waiting_scenarios() -> None:
    with tempfile.TemporaryDirectory() as root:
        directory = Path(root)
        (directory / "cpu.max").write_text("150000 100000")
        with (
            mock.patch.object(resources, "cgroups", return_value=[directory]),
            mock.patch.object(os, "cpu_count", return_value=24),
            mock.patch.object(
                os, "sched_getaffinity", return_value=set(range(24)), create=True
            ),
        ):
            assert resources.cpu_count() == 2
            assert resources.cpu_count(include_quota=False) == 24
