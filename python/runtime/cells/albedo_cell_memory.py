"""Kernel memory-cap guard, runaway thread stopping, and pre-restart snapshot."""

import asyncio
import contextlib
import time
from collections.abc import Awaitable, Callable, Collection, Mapping

import albedo_memory
from albedo_capture import Capture

RESTARTING = (
    "so the kernel is restarting: albedo ends it and its jobs, and the next cell"
    " starts a fresh kernel that restores {kept}; check side effects before"
    " rerunning anything."
)
# How long the owner may take to say where the session keeps its namespace.
STATE_PATH_WAIT = 5.0
# A backgrounded cell's result reaches no caller the owner could hold it for.
STAYING = (
    "and nothing can replace the kernel from a backgrounded cell: /kernel restart,"
    " which the user runs, replaces it now, and a session recycles a kernel past"
    " its cap when it rests."
)


def fault_description(error: BaseException) -> str:
    try:
        return repr(error)
    except BaseException:  # noqa: BLE001 -- user exception __repr__ may fail during finalization
        return "unprintable finalization error"


def _over_cap() -> bool:
    return (albedo_memory.footprint() or 0) > albedo_memory.LIMIT


def _held_note(outcome: str) -> str:
    return (
        f"\n[threads this cell started still ran {albedo_memory.RESTART_AFTER:g} s"
        " after the cap interrupted it (blocked in a C call other than a socket read,"
        f" or catching BaseException) and keep the kernel past its cap, {outcome}]\n"
    )


class MemoryGuard:
    """Monitors kernel footprint, interrupts runaway cells, stops their threads,
    and snapshots namespace state before a memory-cap restart."""

    def __init__(
        self,
        *,
        get_loop: Callable[[], asyncio.AbstractEventLoop],
        cell_starts: Mapping[str, tuple[int, float]],
        cell_captures: Mapping[str, Capture],
        cell_interruptions: Mapping[str, str],
        interrupt_cell: Callable[[str], None],
        link_descriptors: Callable[[], Collection[int]],
        host: Callable[[str, dict[str, object]], Awaitable[object]],
        snapshot: Callable[[str], dict[str, object]],
    ) -> None:
        self._get_loop = get_loop
        self._cell_starts = cell_starts
        self._cell_captures = cell_captures
        self._cell_interruptions = cell_interruptions
        self._interrupt_cell = interrupt_cell
        self._link_descriptors = link_descriptors
        self._host = host
        self._snapshot = snapshot
        # Cells whose threads kept the kernel past its memory cap: a waiting
        # caller's result asks the owner to replace the kernel.
        self._held_past_cap: set[str] = set()
        # Sockets shut down and pool tasks cancelled to stop an interrupted
        # cell's threads, until that cell's output says so.
        self._ended_waits = [0, 0]
        # The sampler's round of stopping an interrupted cell's threads: whether
        # one is on, when its interrupt was sent, and the threads unblocked.
        self._stopping = False
        self._told = 0.0
        self._unblocked: set[int] = set()

    def _stop_cell_threads(self) -> int:
        """albedo_memory.stop_cell_threads, sparing the queue of asyncio.to_thread's
        pool, where the kernel's own calls wait. Returns how many threads were hit."""
        hit, cancelled = albedo_memory.stop_cell_threads(
            getattr(self._get_loop(), "_default_executor", None)
        )
        self._ended_waits[1] += cancelled
        return hit

    async def _stop_threads(self) -> bool:
        """Stops the threads still running cell code before a cell the memory cap
        interrupted reports, so the next cell does not start while they grow.
        With the kernel back under its cap, one still running past STOP_WAIT is
        left to the guard. True when some still run RESTART_AFTER on with the
        kernel past its cap: neither the stop nor the guard's unblocking reaches
        them (blocked in a C call other than a socket read, or catching
        BaseException), so the kernel must restart."""
        loop = asyncio.get_running_loop()
        began = loop.time()
        while self._stop_cell_threads():
            waited = loop.time() - began
            if waited >= albedo_memory.STOP_WAIT and not _over_cap():
                return False
            if waited >= albedo_memory.RESTART_AFTER:
                return True
            # The interrupt's queued cancellation lands here when its SIGINT
            # already ended a synchronous cell: the wait goes on.
            with contextlib.suppress(asyncio.CancelledError):
                await asyncio.sleep(albedo_memory.INTERVAL / 5)
        return False

    def _unblocked_note(self) -> str:
        """What stopping the interrupted cell's threads ended since the last
        note; "" when that was nothing."""
        shut, cancelled = self._ended_waits
        self._ended_waits[:] = 0, 0
        ended = [
            f"cancelled {cancelled} task(s) queued in its thread pools"
            if cancelled
            else "",
            f"shut down {shut} socket(s) its threads were still blocked on"
            f" {albedo_memory.STOP_WAIT:g} s later"
            if shut
            else "",
        ]
        if not any(ended):
            return ""
        stopped = " and ".join(filter(None, ended))
        return (
            f"\n[to stop this cell's threads the kernel {stopped}."
            " Submit again or reconnect for what is still needed.]\n"
        )

    async def _snapshot_for_restart(self) -> dict[str, object]:
        path = await asyncio.wait_for(self._host("session.state", {}), STATE_PATH_WAIT)
        if not isinstance(path, str):
            raise LookupError("the session has no state file")  # noqa: TRY004
        # Past the cap already: the save needs room to serialise.
        with albedo_memory.headroom():
            state = self._snapshot(path)
        if "error" in state:
            raise RuntimeError(str(state["error"]))
        return state

    async def _save_for_restart(self) -> str:
        """Saves the namespace where the session keeps it, before the owner
        replaces a kernel held past its cap, so the fresh kernel restores what this
        one holds. Returns what the fresh kernel restores, for RESTARTING."""
        try:
            state = await self._snapshot_for_restart()
        except Exception as error:  # noqa: BLE001 -- report snapshot failure in restart notice instead of aborting
            return (
                "the variables last saved to disk (saving them now failed:"
                f" {fault_description(error)})"
            )
        raw_skipped = state.get("skipped")
        skipped = [
            name
            for entry in (raw_skipped if isinstance(raw_skipped, list) else ())
            if isinstance(entry, dict) and isinstance(name := entry.get("name"), str)
        ]
        return "the variables this one holds, saved just now" + (
            f" (not saved: {', '.join(skipped[:10])})" if skipped else ""
        )

    async def on_memory_interrupt(self, capture: Capture) -> bool:
        stuck = await self._stop_threads()
        used = albedo_memory.footprint() or 0
        capture.write(
            "\n[kernel memory passed its cap: "
            f"{albedo_memory.mebibytes(used)} held, "
            f"cap {albedo_memory.mebibytes(albedo_memory.LIMIT)}; "
            "execution interrupted. The namespace is kept: "
            "del large variables, gc.collect(), or work in smaller pieces.]\n"
        )
        capture.write(self._unblocked_note())
        return stuck

    def record_stuck(self, cell_id: str, *, stuck: bool) -> None:
        if stuck and _over_cap() and self._stop_cell_threads():
            self._held_past_cap.add(cell_id)

    def note_background_held(self, cell_id: str, capture: Capture) -> bool:
        if cell_id not in self._held_past_cap:
            return False
        self._held_past_cap.discard(cell_id)
        capture.write(_held_note(STAYING))
        return True

    async def prepare_restart(self, capture: Capture) -> bool:
        if capture.id not in self._held_past_cap:
            return False
        self._held_past_cap.discard(capture.id)
        # The owner ends this kernel before the caller hears the result.
        kept = await self._save_for_restart()
        capture.write(_held_note(RESTARTING.format(kept=kept)))
        return True

    def _interrupt_over_threshold_cells(self, used: int, now: float) -> None:
        for cell_id, (start, began) in list(self._cell_starts.items()):
            if now - began < albedo_memory.INTERVAL:
                continue
            capture = self._cell_captures.get(cell_id)
            if capture is None or self._cell_interruptions.get(cell_id) == "memory":
                continue  # already told; it is unwinding
            if used > albedo_memory.threshold(start):
                if not self._stopping:
                    self._told = now
                    self._unblocked.clear()
                    self._ended_waits[:] = 0, 0
                self._stopping = True
                self._interrupt_cell(cell_id)

    def _check_memory_sample(self) -> bool:
        """Takes one sample; False when nothing can tell the footprint."""
        used = albedo_memory.footprint()
        if used is None:
            return False
        now = time.monotonic()
        self._interrupt_over_threshold_cells(used, now)
        if self._stopping:
            over = used > albedo_memory.LIMIT
            self._stopping = over and self._stop_cell_threads() > 0
        if self._stopping and now - self._told >= albedo_memory.STOP_WAIT:
            self._ended_waits[0] += albedo_memory.unblock_cell_threads(
                self._unblocked, self._link_descriptors()
            )
        return True

    def run(self) -> None:
        """Interrupts every running cell once the kernel's footprint passes its
        threshold (albedo_memory), so a runaway cell ends instead of the kernel.
        A thread, like the deadline timer: a synchronous cell holds the loop.

        Cancelling a cell does not stop the threads it started, so each sample
        past the cap also stops every thread still running cell code, until none
        is left or the kernel is back under its cap.

        The stop reaches a thread only between bytecodes. One still there
        STOP_WAIT after the interrupt is blocked, so from then on the guard also
        shuts down the sockets such threads wait on. It does that here because
        the interrupted cell's own thread may be waiting for them, as
        `with ThreadPoolExecutor()` does on its way out."""
        while True:
            time.sleep(albedo_memory.INTERVAL)
            if not self._cell_starts and not self._stopping:
                continue
            stopping, told = self._stopping, self._told
            try:
                if not self._check_memory_sample():
                    return
            except Exception:  # noqa: BLE001 -- retry sampling if memory probe fails under pressure
                # An allocation failed at the limit: sample again.
                self._stopping, self._told = stopping, told
