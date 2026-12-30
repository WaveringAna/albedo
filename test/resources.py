"""Resource discovery for the test gate and standalone suite runners."""

import math
import os
import re
import subprocess
import sys
from pathlib import Path

import subproc

MIB = 1024 * 1024
# What each E2E lane (two Python scenarios, each with its own daemon, and one Go
# scenario) adds to the gate's peak memory. Measured at 31aed0fa with
# `./test.sh --full` under CI's plan (12 CPUs, scratch in /dev/shm), each suite
# in its own cgroup, sampling memory.current (robot-docs/testing.md). The gate
# peaked at 1865, 2177, and 2869 MiB with 1, 2, and 3 lanes, about 500 MiB a
# lane. The rest of that peak is the unit suites and the E2E suites' own daemons
# and builds, which the other half of the budget and the reserved quarter
# cover. CI's runner has about 3.1 GiB available, so it gets 2 lanes.
E2E_LANE_MEMORY = 512 * MIB
# Python harness workers peak near 390 MiB RSS in CI (observed OOM kills at
# 393-397 MiB anon-rss with 12-13 workers on 3.1 GiB runners). Budgeting 128 MiB
# per worker keeps CI at 3 workers, well below the OOM ceiling while still
# finishing minutes ahead of the gleam and packages suites.
HARNESS_WORKER_MEMORY = 128 * MIB


def cpu_count(*, include_quota: bool = True) -> int:
    """Return CPUs available to this process, including a Linux quota."""
    cpus = os.cpu_count() or 1
    if hasattr(os, "sched_getaffinity"):
        cpus = min(cpus, len(os.sched_getaffinity(0)))
    for directory in cgroups() if include_quota else []:
        try:
            quota, period = (directory / "cpu.max").read_text(encoding="utf-8").split()
            if quota != "max":
                cpus = min(cpus, max(1, (int(quota) + int(period) - 1) // int(period)))
        except OSError, ValueError:
            pass
    return max(1, cpus)


def cgroups() -> list[Path]:
    """Return the Linux v2 cgroup and its ancestors."""
    root = Path("/sys/fs/cgroup")
    try:
        entry = next(
            line[3:]
            for line in Path("/proc/self/cgroup")
            .read_text(encoding="utf-8")
            .splitlines()
            if line.startswith("0::")
        )
    except OSError, StopIteration:
        return []
    # A cgroup namespace may expose a path outside its mounted root.
    directory = root / entry.lstrip("/")
    if ".." in directory.parts or not directory.exists():
        directory = root
    return [
        directory,
        *[p for p in directory.parents if p == root or root in p.parents],
    ]


def _reclaimable_file_cache(cgroup: Path) -> int:
    """Return file pages a cgroup drops under pressure, or zero when unknown."""
    try:
        text = (cgroup / "memory.stat").read_text(encoding="utf-8")
        fields = dict(line.split() for line in text.splitlines())
        return max(
            0,
            int(fields["inactive_file"])
            - int(fields["file_dirty"])
            - int(fields["file_writeback"]),
        )
    except KeyError, OSError, ValueError:
        return 0


def available_memory() -> int:
    """Return reclaimable host memory limited by cgroup headroom."""
    available = None
    try:
        for line in Path("/proc/meminfo").read_text(encoding="utf-8").splitlines():
            if line.startswith("MemAvailable:"):
                available = int(line.split()[1]) * 1024
                break
    except OSError:
        pass
    if available is None and sys.platform == "darwin":
        try:
            stats = subproc.check_output(["vm_stat"], text=True)
            page_size = int(re.search(r"page size of (\d+) bytes", stats)[1])
            pages = sum(
                int(match[1])
                for match in re.finditer(
                    r"Pages (?:free|inactive|speculative):\s+(\d+)", stats
                )
            )
            available = pages * page_size
        except OSError, subprocess.CalledProcessError, TypeError, ValueError:
            pass
    # Unknown hosts use a conservative budget, not total physical memory.
    available = 2048 * MIB if available is None else available
    for directory in cgroups():
        try:
            limit = (directory / "memory.max").read_text(encoding="utf-8").strip()
            if limit != "max":
                used = int((directory / "memory.current").read_text(encoding="utf-8"))
                spare = _reclaimable_file_cache(directory)
                available = min(available, max(0, int(limit) - used + spare))
        except OSError, ValueError:
            pass
    return available


FIELDS = ("e2e", "go", "gleam", "harness", "build")
ENVIRONMENT = (
    "ALBEDO_TEST_E2E_JOBS",
    "ALBEDO_TEST_GO_JOBS",
    "ALBEDO_TEST_GLEAM_JOBS",
    "ALBEDO_TEST_HARNESS_JOBS",
    "ALBEDO_TEST_BUILD_JOBS",
)


def plan(cpus: int, memory: int, quota_cpus: int) -> dict[str, int]:
    """Return lane limits, leaving a quarter of available memory unused.

    `cpus` counts the host's processors and `quota_cpus` the ones this cgroup
    may run on at once. E2E lanes mostly wait on daemons, so they follow the
    host. Gleam modules and builds compute, and many Gleam tests wait a fixed
    time for an event, so they follow the quota: a runner limited to 4 CPUs
    that ran 80 modules at once missed those waits.
    """
    budget = memory * 3 // 4
    # Half is for both E2E lanes; the rest is shared by unit suites and builds.
    e2e_budget = budget // 2
    if e2e_budget < E2E_LANE_MEMORY:
        # One lane fills half of three quarters of this much.
        needed = math.ceil(E2E_LANE_MEMORY * 8 / 3 / MIB)
        raise ValueError(f"test gate needs at least {needed} MiB of available memory")
    unit_budget = (budget - e2e_budget) // 3
    lanes = max(1, min(4, cpus // 4, e2e_budget // E2E_LANE_MEMORY))
    return {
        "e2e": 2 * lanes,
        "go": lanes,
        "gleam": max(1, min(128, quota_cpus * 4, unit_budget // (4 * MIB))),
        "harness": max(1, min(16, cpus, unit_budget // HARNESS_WORKER_MEMORY)),
        "build": max(1, min(8, quota_cpus, unit_budget // (128 * MIB))),
    }


def limits() -> dict[str, int]:
    frozen = {f: os.environ.get(n) for f, n in zip(FIELDS, ENVIRONMENT, strict=True)}
    if all(frozen.values()):
        return {f: max(1, int(v)) for f, v in frozen.items() if v}
    # Scenarios wait on I/O; the quota limits what computes (see plan).
    values = plan(cpu_count(include_quota=False), available_memory(), cpu_count())
    for field, name in zip(FIELDS, ENVIRONMENT, strict=True):
        if name in os.environ:
            values[field] = max(1, int(os.environ[name]))
    return values


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser()
    parser.add_argument("--get", choices=FIELDS)
    args = parser.parse_args()
    values = limits()
    print(values[args.get] if args.get else " ".join(str(values[f]) for f in FIELDS))
