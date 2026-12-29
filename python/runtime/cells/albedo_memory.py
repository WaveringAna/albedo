"""The kernel's memory cap: a sampled memory footprint and an allocation limit.

A cell that pushes the process past the cap is interrupted within an
interval. One allocation can still jump past a sample, so the kernel also
sets a soft address-space limit above the cap (`enforce`): an allocation past
it raises MemoryError inside the cell. It is a guard against a runaway cell
taking the namespace down, not a sandbox.
"""

import builtins
import contextlib
import ctypes
import io
import os
import queue
import resource
import socket
import struct
import subprocess
import sys
import threading
from collections.abc import Callable, Collection, Generator, Iterator
from dataclasses import dataclass
from pathlib import Path
from types import FrameType, TracebackType
from typing import IO, Protocol
lazy import concurrent.futures.thread as pools

from albedo_shell import CELL_PREFIX

LIMIT = int(os.environ.get("ALBEDO_KERNEL_MEMORY_BYTES", str(256 * 1024 * 1024)))
INTERVAL = 0.1  # seconds between samples while a cell runs
# A cell that starts with the kernel already past the cap (a large variable
# left behind) may still grow this much, so `del big` and gc.collect() run.
SLACK = 8 * 1024 * 1024
# A cell that ends with the kernel holding this much is told it is near the cap.
WARN = LIMIT * 4 // 5
PAGE = os.sysconf("SC_PAGE_SIZE") if hasattr(os, "sysconf") else 4096
# What the soft limit allows above the cap. Linux counts private writable
# mappings only (thread stacks included); Darwin counts the whole address
# space, file mappings too, and its allocator keeps freed regions mapped, so
# it gets room for those and the limit is a fuse, not a soft cap.
MARGIN = LIMIT // 2 if sys.platform == "linux" else LIMIT * 2
# Extra room while a cell that hit the limit is reported.
HEADROOM = 64 * 1024 * 1024
# How long a cell the cap interrupted waits for the threads it started to stop.
STOP_WAIT = 1.0
# How long after the cap interrupted a cell its threads may still run with the
# kernel past its cap before the kernel restarts instead.
RESTART_AFTER = 5.0
# How many of a blocked thread's innermost frames are searched for the socket
# it waits on: ssl's read holds it as `self`, SocketIO.readinto as
# `self._sock`, create_connection as `sock`.
SOCKET_FRAMES = 3
# The most a read of a large file may take in one call.
READ_CHUNK = max(1024 * 1024, LIMIT // 8)


def footprint() -> int | None:
    """Sampled memory in bytes. Linux counts resident anonymous and shared
    memory plus private anonymous swap, excluding swapped shared memory and
    resident regular-file mappings. Without split counters, use statm's RSS.
    Darwin uses its physical footprint. None where nothing can tell.
    """
    try:
        with Path("/proc/self/status").open("rb") as status:
            held = status_held(status.read())
        if held is not None:
            return held
    except OSError:
        pass
    try:
        with Path("/proc/self/statm").open("rb") as statm:
            return int(statm.read().split()[1]) * PAGE
    except OSError, IndexError, ValueError:
        return darwin_footprint(os.getpid()) if sys.platform == "darwin" else None


def status_held(status: bytes) -> int | None:
    """RssAnon + RssShmem + VmSwap from /proc/<pid>/status text, in bytes;
    None when any of them is missing or unreadable."""
    fields = dict(line.split(b":", 1) for line in status.splitlines() if b":" in line)
    try:
        return sum(
            int(fields[name].split()[0]) * 1024
            for name in (b"RssAnon", b"RssShmem", b"VmSwap")
        )
    except IndexError, KeyError, ValueError:
        return None


def darwin_footprint(pid: int) -> int | None:
    """ri_phys_footprint of a Darwin process's rusage_info_v0 (libproc's
    proc_pid_rusage), the 10th field after the 16-byte uuid."""
    try:
        libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
    except OSError:
        return None
    buffer = ctypes.create_string_buffer(96)
    if libproc.proc_pid_rusage(pid, 0, buffer) != 0:
        return None
    return struct.unpack_from("=Q", buffer.raw, 72)[0]


def bloated() -> bool:
    """Whether the kernel holds more than its cap right now."""
    used = footprint()
    return used is not None and used > LIMIT


def threshold(start: int) -> int:
    """The footprint past which a cell that started at `start` is interrupted."""
    return max(LIMIT, start + SLACK)


def warning(start: int) -> int:
    """The footprint from which a cell that started at `start` is told the
    kernel is near its cap. A kernel already there is told again only once it
    has grown by SLACK, so the note is not repeated on every cell."""
    return WARN if start < WARN else start + SLACK


def mebibytes(size: int) -> str:
    return f"{size / (1024 * 1024):.0f} MiB"


def address_space() -> int | None:
    """The size the soft limit measures: Linux's VmData (private writable
    mappings), Darwin's virtual size. None where neither can tell."""
    if sys.platform == "linux":
        try:
            with Path("/proc/self/status").open("rb") as status:
                for line in status:
                    if line.startswith(b"VmData:"):
                        return int(line.split()[1]) * 1024
        except OSError, IndexError, ValueError:
            return None
    if sys.platform == "darwin":
        try:
            libc = ctypes.CDLL(None)
            libc.mach_task_self.restype = ctypes.c_uint32
            info = (ctypes.c_uint32 * 256)()
            count = ctypes.c_uint32(256)
            # TASK_VM_INFO: virtual_size is its first field.
            if libc.task_info(libc.mach_task_self(), 22, info, ctypes.byref(count)):
                return None
            return ctypes.cast(info, ctypes.POINTER(ctypes.c_uint64))[0]
        except OSError, AttributeError:
            return None
    return None


def limit_resource() -> int | None:
    if sys.platform == "linux":
        return resource.RLIMIT_DATA
    if sys.platform == "darwin":
        return resource.RLIMIT_AS
    return None


@dataclass
class _State:
    installed: int | None = None  # the soft limit enforce() set
    lifts: int = 0


_STATE = _State()
_lock = threading.RLock()


def _set_soft(soft: int) -> None:
    res = limit_resource()
    if res is None:
        return
    # Darwin refuses a soft RLIMIT_AS below the address space in use; the
    # limit stays higher until a later call can lower it.
    with contextlib.suppress(ValueError):
        resource.setrlimit(res, (soft, resource.getrlimit(res)[1]))


class CellMemoryCap(BaseException):
    """Raised into a cell's threads when the memory cap interrupts the cell.
    Not KeyboardInterrupt: that means a person pressed Ctrl-C, and the
    handlers libraries and cells keep for it must not take this for one. A
    BaseException passes the `except Exception` retry loops use."""


def quiet_thread_hook(
    hook: Callable[[threading.ExceptHookArgs], object],
) -> Callable[[threading.ExceptHookArgs], None]:
    """A thread the cap stopped ends without a traceback in whichever cell
    holds the output next; any other uncaught thread exception reports."""

    def quiet(args: threading.ExceptHookArgs) -> None:
        if args.exc_type is not CellMemoryCap:
            hook(args)

    return quiet


def runs_cell_code(frame: FrameType | None) -> bool:
    while frame is not None:
        if frame.f_code.co_filename.startswith(CELL_PREFIX):
            return True
        frame = frame.f_back
    return False


def cell_threads() -> dict[int, FrameType]:
    """The innermost frame of every thread but the main one that is running
    cell code (a worker a cell started, a pool it fans out over), by ident."""
    main = threading.main_thread().ident
    return {
        ident: frame
        for ident, frame in sys._current_frames().items()  # noqa: SLF001 -- CPython frame inspection
        if ident != main and runs_cell_code(frame)
    }


def pool_queue(
    frame: FrameType | None, spare: object
) -> queue.SimpleQueue[object] | None:
    """The task queue of the ThreadPoolExecutor worker whose stack `frame` is
    on; None for a thread that is no such worker, or whose executor is `spare`."""
    worker = getattr(pools, "_worker", None)
    worker_code = getattr(worker, "__code__", None)
    if worker_code is None:
        return None
    while frame is not None and frame.f_code is not worker_code:
        frame = frame.f_back
    if frame is None:
        return None
    waiting = frame.f_locals.get("work_queue")
    owner = frame.f_locals.get("executor_reference")
    if spare is not None and callable(owner) and owner() is spare:
        return None
    return waiting if isinstance(waiting, queue.SimpleQueue) else None


def cancel_queued(waiting: queue.SimpleQueue[object]) -> int:
    """Cancels every task waiting in a ThreadPoolExecutor's queue, as
    shutdown(cancel_futures=True) does, and leaves the pool open. Returns how
    many."""
    cancelled = wakes = 0
    while True:
        try:
            item = waiting.get_nowait()
        except queue.Empty:
            break
        if item is None:
            wakes += 1  # a worker's signal to look at its executor: put back
            continue
        future = getattr(item, "future", None)
        cancel = getattr(future, "cancel", None)
        if callable(cancel) and cancel():
            cancelled += 1
    for _ in range(wakes):
        waiting.put(None)
    return cancelled


def stop_cell_threads(spare: object) -> tuple[int, int]:
    """Stops every thread running cell code, so an interrupted cell's threads
    stop growing the kernel too: cancels the tasks queued behind each pool
    worker, then raises CellMemoryCap in the threads. Returns how many threads
    were hit and how many tasks cancelled.

    The tasks go first because a worker whose task is stopped takes the next
    one. A thread blocked in a C call gets the exception when the call
    returns. The queue of executor `spare` is left alone."""
    threads = cell_threads()
    cancelled = 0
    for frame in threads.values():
        waiting = pool_queue(frame, spare)
        if waiting is not None:
            cancelled += cancel_queued(waiting)
    hit = sum(
        ctypes.pythonapi.PyThreadState_SetAsyncExc(
            ctypes.c_ulong(ident), ctypes.py_object(CellMemoryCap)
        )
        for ident in threads
    )
    return hit, cancelled


def held_sockets(frame: FrameType | None) -> Iterator[socket.socket]:
    """The sockets a thread's SOCKET_FRAMES innermost frames hold, as a local
    or as a local's `_sock`: a blocked read, write or connect keeps its socket
    there."""
    for _ in range(SOCKET_FRAMES):
        if frame is None:
            return
        for value in list(frame.f_locals.values()):
            candidate = value
            if not isinstance(candidate, socket.socket):
                try:
                    candidate = vars(candidate).get("_sock")
                except Exception:  # noqa: BLE001, S112 -- user frame locals may lack __dict__ or fail vars()
                    continue
            if isinstance(candidate, socket.socket):
                yield candidate
        frame = frame.f_back


def unblock_cell_threads(seen: set[int], own: Collection[int]) -> int:
    """Shuts down the sockets the threads running cell code hold, so a blocked
    read returns and the CellMemoryCap raised into the thread lands. Returns
    how many sockets were shut down.

    Each thread is unblocked once (`seen` holds their idents): one that blocks
    again took new work from a pool `stop_cell_threads` could not empty, and
    ending that would start the work after it. Descriptors in `own` are the
    kernel's and are left alone."""
    waiting: dict[int, socket.socket] = {}
    for ident, frame in cell_threads().items():
        if ident in seen:
            continue
        seen.add(ident)
        waiting.update((id(held), held) for held in held_sockets(frame))
    shut = 0
    for held in waiting.values():
        if held.fileno() in own:
            continue
        try:
            # Not held.shutdown(): ssl's also drops the object its reader uses.
            socket.socket.shutdown(held, socket.SHUT_RDWR)
        except OSError:
            continue  # closed, or never connected
        shut += 1
    return shut


def enforce() -> int | None:
    """Sets the soft limit at the current address space plus the cap and
    MARGIN, so an allocation past it raises MemoryError in the cell. Returns
    the limit, or None where the platform or the environment refuses one."""
    base = address_space()
    if base is None or LIMIT <= 0:
        return None
    res = limit_resource()
    assert res is not None
    _, hard = resource.getrlimit(res)
    target = base + LIMIT + MARGIN
    if hard != resource.RLIM_INFINITY and target > hard:
        return None
    try:
        resource.setrlimit(res, (target, hard))
    except ValueError, OSError:
        return None
    with _lock:
        _STATE.installed = target
    return target


@contextlib.contextmanager
def lifted() -> Generator[None]:
    """The limit off, for a call that starts a process: children inherit
    the soft limit, and a build or a model they run is not the kernel's."""
    res = limit_resource()
    if _STATE.installed is None or res is None:
        yield
        return
    with _lock:
        if _STATE.lifts == 0:
            _set_soft(resource.getrlimit(res)[1])
        _STATE.lifts += 1
    try:
        yield
    finally:
        with _lock:
            _STATE.lifts -= 1
            if _STATE.lifts == 0 and _STATE.installed is not None:
                _set_soft(_STATE.installed)


@contextlib.contextmanager
def headroom() -> Generator[None]:
    """Room above the limit while a cell that hit it is reported, so the
    kernel can still build its reply."""
    if _STATE.installed is None:
        yield
        return
    with _lock:
        previous = _STATE.installed
        _STATE.installed = previous + HEADROOM
        if _STATE.lifts == 0:
            _set_soft(_STATE.installed)
    try:
        yield
    finally:
        with _lock:
            _STATE.installed = previous
            if _STATE.lifts == 0:
                _set_soft(previous)


def refusal(path: object, size: int) -> MemoryError:
    return MemoryError(
        f"{path} is {mebibytes(size)}; reading it whole would pass the kernel's"
        f" {mebibytes(LIMIT)} memory cap. Page it with files.read(path, start_line=,"
        " end_line=), iterate the file line by line, or read(n) in chunks."
    )


class LargeFile:
    """A file past the cap: read() without a size, and readlines(), refuse."""

    def __init__(self, file: IO[str] | IO[bytes], path: object, size: int) -> None:
        self._file, self._path, self._size = file, path, size

    def __getattr__(self, name: str) -> object:
        return getattr(self._file, name)

    def __iter__(self) -> Iterator[object]:
        return iter(self._file)

    def __enter__(self) -> LargeFile:
        _ = self._file.__enter__()
        return self

    def __exit__(
        self,
        kind: type[BaseException] | None,
        error: BaseException | None,
        trace: TracebackType | None,
    ) -> None:
        self._file.__exit__(kind, error, trace)

    def read(self, size: int | None = -1) -> object:
        if size is None or size < 0 or size > READ_CHUNK:
            raise refusal(self._path, self._size)
        return self._file.read(size)

    def readlines(self, hint: int = -1) -> object:
        if hint is None or hint <= 0 or hint > READ_CHUNK:
            raise refusal(self._path, self._size)
        return self._file.readlines(hint)


type _OpenPath = str | bytes | os.PathLike[str] | os.PathLike[bytes] | int


class _OpenFn(Protocol):
    def __call__(  # noqa: PLR0917 -- matches builtins.open signature
        self,
        file: _OpenPath,
        mode: str,
        buffering: int = ...,
        encoding: str | None = ...,
        errors: str | None = ...,
        newline: str | None = ...,
        closefd: bool = ...,  # noqa: FBT001 -- matches builtins.open signature
        opener: Callable[[str, int], int] | None = ...,
    ) -> IO[str] | IO[bytes]: ...


class _GuardedOpen(Protocol):
    def __call__(  # noqa: PLR0917 -- matches builtins.open signature
        self,
        file: _OpenPath,
        mode: str = ...,
        buffering: int = ...,
        encoding: str | None = ...,
        errors: str | None = ...,
        newline: str | None = ...,
        closefd: bool = ...,  # noqa: FBT001 -- matches builtins.open signature
        opener: Callable[[str, int], int] | None = ...,
    ) -> IO[str] | IO[bytes] | LargeFile: ...


def guard_open(real: _OpenFn) -> _GuardedOpen:
    """open() that returns a LargeFile for a file past the cap opened for
    reading; every other file is returned as it is."""

    def guarded(  # noqa: PLR0917 -- matches builtins.open signature
        file: _OpenPath,
        mode: str = "r",
        buffering: int = -1,
        encoding: str | None = None,
        errors: str | None = None,
        newline: str | None = None,
        closefd: bool = True,  # noqa: FBT001, FBT002 -- matches builtins.open signature
        opener: Callable[[str, int], int] | None = None,
    ) -> IO[str] | IO[bytes] | LargeFile:
        opened = real(
            file,
            mode,
            buffering,
            encoding,
            errors,
            newline,
            closefd,
            opener,
        )
        if isinstance(file, int) or "r" not in mode or "+" in mode:
            return opened
        try:
            size = os.fstat(opened.fileno()).st_size
            regular = Path(os.fsdecode(file)).is_file()
        except OSError, TypeError, ValueError:
            return opened
        if regular and size > LIMIT:
            return LargeFile(opened, file, size)
        return opened

    guarded.__name__ = getattr(real, "__name__", "open")
    return guarded


def lift_around[**Parameters, Result](
    real: Callable[Parameters, Result],
) -> Callable[Parameters, Result]:
    def wrapped(*args: Parameters.args, **kwargs: Parameters.kwargs) -> Result:
        with lifted():
            return real(*args, **kwargs)

    wrapped.__name__ = getattr(real, "__name__", "spawn")
    return wrapped


def install() -> int | None:
    """Starts enforcing: the soft limit, and the calls that must not hand it
    to a child or load a file past the cap whole. Returns the limit."""
    limit = enforce()
    if limit is not None:
        execute_child = getattr(subprocess.Popen, "_execute_child")  # noqa: B009
        setattr(  # noqa: B010
            subprocess.Popen, "_execute_child", lift_around(execute_child)
        )
        for name in ("system", "posix_spawn", "posix_spawnp"):
            if hasattr(os, name):
                setattr(os, name, lift_around(getattr(os, name)))
    # LargeFile delegates the open file's interface with bounded reads.
    builtins.open = guard_open(builtins.open)  # ty: ignore[invalid-assignment]
    io.open = builtins.open  # type: ignore[assignment]
    threading.excepthook = quiet_thread_hook(threading.excepthook)
    return limit
