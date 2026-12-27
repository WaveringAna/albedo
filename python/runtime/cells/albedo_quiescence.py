"""Conservative release eligibility; unknown process resources keep the kernel."""

import asyncio
import hashlib
import os
import threading
from collections.abc import Callable
from operator import attrgetter
from pathlib import Path

POOL_STATE = attrgetter("_work_queue", "_idle_semaphore._value", "_threads")


def environment_hash() -> bytes:
    digest = hashlib.sha256()
    for key, value in sorted(os.environ.items()):
        digest.update(os.fsencode(key))
        digest.update(b"\0")
        digest.update(os.fsencode(value))
        digest.update(b"\0")
    return digest.digest()


_Descriptor = tuple[int, int, int, int]  # fd, device, inode, mode


def descriptors() -> set[_Descriptor] | None:
    for directory in ("/proc/self/fd", "/dev/fd"):
        try:
            names = [entry.name for entry in Path(directory).iterdir()]
        except OSError:
            continue
        result = set()
        for name in names:
            if not name.isdecimal():
                continue
            fd = int(name)
            try:
                stat = os.fstat(fd)
            except OSError:
                continue  # listdir's own descriptor already closed
            result.add((fd, stat.st_dev, stat.st_ino, stat.st_mode))
        return result
    return None


def _external_descriptors(
    current: set[_Descriptor] | None, internal_fds: set[int]
) -> set[_Descriptor] | None:
    if current is None:
        return None
    return {entry for entry in current if entry[0] not in internal_fds}


def idle_pool_threads(loop: asyncio.AbstractEventLoop) -> set[threading.Thread]:
    """The threads `asyncio.to_thread` left behind, unless one has work."""
    pool = getattr(loop, "_default_executor", None)
    if pool is None:
        return set()
    queue, waiting, threads = POOL_STATE(pool)
    return set(threads) if queue.empty() and waiting == len(threads) else set()


class Quiescence:
    def __init__(
        self,
        loop: asyncio.AbstractEventLoop,
        owns: list[Callable[[], bool]],
        internal: Callable[[], tuple[set[threading.Thread], set[int]]],
    ) -> None:
        self.loop = loop
        self.owns = owns
        self.internal = internal
        self.environment = environment_hash()
        self.threads = set(threading.enumerate())
        initial = descriptors()
        _, internal_fds = internal()
        self.descriptors = _external_descriptors(initial, internal_fds)
        self.tasks = asyncio.all_tasks(loop)
        self.timers = set(getattr(loop, "_scheduled", ()))

    def _has_extra_timers(self) -> bool:
        timers = getattr(self.loop, "_scheduled", None)
        if timers is None:
            return True
        return any(
            timer not in self.timers
            and not timer.cancelled()
            and getattr(getattr(timer, "_callback", None), "__name__", "")
            != "refresh_work"
            for timer in timers
        )

    def _is_quiescent(self) -> bool:
        if environment_hash() != self.environment:
            return False
        # on both sides of `internal`: one may hand the pool work and end, or work
        # in the pool may start one and end
        running = set(threading.enumerate())
        internal_threads, internal_fds = self.internal()
        running.update(threading.enumerate())
        if (
            running - self.threads - internal_threads
            or asyncio.all_tasks(self.loop) - self.tasks
            or self._has_extra_timers()
        ):
            return False
        current = _external_descriptors(descriptors(), internal_fds)
        if current is None or self.descriptors is None or current - self.descriptors:
            return False
        return not any(check() for check in self.owns)

    def ready(self) -> bool:
        try:
            return self._is_quiescent()
        except Exception:  # noqa: BLE001 -- treat any probe error as not quiescent
            return False
