"""A kernel's memory cap, spills and paged values, in a real kernel with no daemon.

The cap is the kernel's own: it samples its footprint, interrupts the cell
past the cap, moves large bindings to disk behind handles that page, and sets
an allocation limit that refuses one huge allocation. It tells a cell that
ends near the cap, and ends the socket reads and queued pool tasks that keep
an interrupted cell's threads from stopping. Spills keep a cell's whole output
in a file past the preview. A defect here kills the kernel with
the user's namespace, or leaves it past its cap. None of it involves the
daemon, so each case runs in its own kernel process (well under a second to
start) instead of through a model turn.
"""

import sys
from contextlib import closing
from pathlib import Path
from typing import Any

import pytest

from kernel_owner_support import Kernel

LINES = 3000  # ~200 KiB, past the 64 KiB preview and the ascii shortcut

# Grows by 8 MiB every 50 ms until the cap stops it; the chunks stay in the
# namespace, so the kernel is still past the cap when the next cell starts.
HOG = (
    "import time\n"
    "chunks = []\n"
    "while True:\n"
    "    chunks.append(bytearray(8 * 1024 * 1024))\n"
    "    time.sleep(0.05)\n"
)


CAP = 96 * 1024 * 1024

# A file twice the cap, sparse so it costs nothing, read whole and in chunks.
BIG_READ = f"""
import os, tempfile
path = os.path.join(tempfile.mkdtemp(), "big.log")
with open(path, "wb") as f:
    f.truncate({2 * CAP})
for read in (
    lambda: open(path).read(),
    lambda: open(path, "rb").read(),
    lambda: open(path).readlines(),
):
    try:
        read()
    except MemoryError as error:
        print("refused:", error)
with open(path, "rb") as f:
    print("chunk", len(f.read(1 << 20)))
small = os.path.join(os.path.dirname(path), "small.txt")
with open(small, "w") as f:
    f.write("hello")
print("small", open(small).read())
"""

# A job and a library subprocess a cell starts are not the kernel:
# the limit is not theirs.
CHILDREN = f"""
import pathlib, sys
pathlib.Path("_lib_spawn.py").write_text(
    "import subprocess, sys\\n"
    "def spawn(code):\\n"
    "    args = [sys.executable, '-c', code]\\n"
    "    return subprocess.run(args, capture_output=True, text=True).stdout.strip()\\n"
)
import _lib_spawn
code = (
    "x = bytearray({4 * CAP}); "
    "x[::4096] = bytes(len(x[::4096])); "
    "print('child', len(x))"
)
print(_lib_spawn.spawn(code))
job = await run(sys.executable, "-c", code)
print(job.tail().strip())
"""


# 110 MB of text past the cap in one statement; the kernel moves it to disk.
BIG_TEXT = 'text = "0123456789\\n" * 10_000_000\nprint("built")\n'

PAGE_TEXT = """
import pickle
print("type", type(text).__name__, len(text))
print("read", repr(text.read(0, 11)), repr(text.read(55, 11)))
print("head", repr(text.head(lines=2)))
print("tail", repr(text.tail(lines=1)))
print("iter", repr(next(iter(text))))
try:
    text.load()
except MemoryError as error:
    print("load refused:", "memory cap" in str(error))
again = pickle.loads(pickle.dumps(text))
print("pickled", again.path == text.path, again.read(0, 4))
"""

# A list of lines that grows until the sampled guard stops the cell; the
# partial list is already bound, so it is moved too.
GROW_ROWS = (
    "import time\n"
    "rows = []\n"
    "while True:\n"
    '    rows.extend("row %d" % i for i in range(len(rows), len(rows) + 200_000))\n'
    "    time.sleep(0.05)\n"
)

PAGE_ROWS = """
print("type", type(rows).__name__, len(rows) > 0)
print("head", repr(rows.head(lines=2)))
print("iter", next(iter(rows)), sum(1 for _ in zip(range(5), rows)))
print("load refused:", rows.size > 96 * 1024 * 1024 and "refused" or "small")
"""


# A chain of rows grows until the cap stops the cell and is dropped; the few
# rows `keep` holds pin every allocator arena, so the process stays above the
# cap with nothing left to move to disk.
BLOAT = """
import os
print("pid", os.getpid())
keep = []
chain = None
try:
    for i in range(3_000_000):
        row = "row %d" % i
        chain = (row, chain)
        if i % 500 == 0:
            keep.append(row)
finally:
    chain = None
"""

# A binding whose size probe raises (an h5py dataset after its file closes) beside
# a value past the cap: the text still moves and the kernel lives on.
# Record its pid before allocating, since the guard can interrupt the allocation.
ODD_SIZE = (
    """
import os
print("pid", os.getpid())
class Closed:
    @property
    def nbytes(self):
        raise RuntimeError("dataset closed")
closed = Closed()
"""
    + BIG_TEXT
)

ODD_AFTER = (
    'import os\nprint("pid", os.getpid(), type(closed).__name__, type(text).__name__)'
)


# Eight worker threads grow memory while the cell awaits them, as a cell that
# fans HTTP calls out over a thread pool does, and retry whatever fails, so
# they sit at the allocation limit. Cancelling the cell's await does not stop
# them; they must be stopped too or the kernel starves and is lost. Small
# stacks leave allocation headroom for the heap to cross the sampled cap.
# They grow only once the pool has started all eight: a thread started at the
# allocation limit can die before it reports that it started, and
# Thread.start() then waits for it forever, past any stop.
THREAD_HOG = """
import asyncio, concurrent.futures, threading, time
threading.stack_size(256 * 1024)
held, grown, started, aborted = [], [0], threading.Event(), threading.Event()
def grow(_):
    started.wait()
    if aborted.is_set():
        return
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        try:
            held.append(bytearray(16 * 1024 * 1024))
            held[-1][::4096] = bytes(len(held[-1][::4096]))
            grown[0] += 1
        except Exception:
            pass
        time.sleep(0.01)
def fan_out():
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        try:
            results = pool.map(grow, range(8))  # submits all eight first
        except BaseException:
            aborted.set()
            raise
        finally:
            started.set()
        list(results)
await asyncio.to_thread(fan_out)
"""

# Grows to the cap a MiB at a time, then holds that memory while copying and
# deleting. The kernel baseline takes it above the sampled cap, but bounded
# growth leaves room below the allocation fuse even if sampling is delayed.
# `del` runs Namespace.__delitem__, where CPython can misreport an interrupt
# as a NameError. The slice copy gives the sampler time to signal before del.
DELETE_HOG = """
held = []
copy = bytearray(4 << 20)
source = bytes(4 << 20)
x = 0
while True:
    if len(held) < 96:
        held.append(bytearray(1 << 20))
    for _ in range(20):
        copy[:] = source
        del x
        x = 0
"""

# Leaves the kernel's address space just under its allocation limit, as
# fan-out workers retrying at the limit can, in private mappings it never
# touches, so the sampled footprint stays under the cap. The workers' small
# stack size leaves no cached thread stack to reuse: a thread started now needs
# a new mapping, and it does not fit.
AT_LIMIT = """
import mmap, resource, threading
threading.stack_size(256 * 1024)
soft = resource.getrlimit(resource.RLIMIT_DATA)[0]
assert soft != resource.RLIM_INFINITY, "the kernel set no allocation limit"
def room():
    status = open("/proc/self/status").read().split("VmData:")[1]
    return soft - int(status.split()[0]) * 1024
held = []
for size, leave in ((1 << 20, 1 << 20), (1 << 12, 64 * 1024)):
    while room() - size >= leave:
        held.append(mmap.mmap(-1, size, flags=mmap.MAP_PRIVATE))
print("room", room())
"""

# Eight pool workers block reading an HTTP response a listener never sends,
# with 32 more calls queued behind them, as a fan-out over a slow API sits. The
# stop raised into a blocked worker lands only when its read returns, and the
# cell's own thread waits for the pool on its way out of the `with`. The memory
# is one private mapping touched in a single statement once the workers are
# parked, so the cap is passed all at once and nothing can be stopped halfway;
# `_chunk` is no value the kernel could move to disk. Small stacks, and workers
# started before the mapping, leave room under the allocation limit.
BLOCKED_POOL = f"""
import concurrent.futures, mmap, socket, threading, time, urllib.request
threading.stack_size(256 * 1024)
server = socket.create_server(("127.0.0.1", 0), backlog=64)
url = "http://127.0.0.1:%d/" % server.getsockname()[1]
sent = []
def fetch(_):
    sent.append(1)
    return urllib.request.urlopen(url).read()
pool = concurrent.futures.ThreadPoolExecutor(8)
futures = [pool.submit(fetch, i) for i in range(40)]
while len(sent) < 8:
    time.sleep(0.01)
time.sleep(0.3)
_chunk = mmap.mmap(-1, {CAP}, flags=mmap.MAP_PRIVATE)
_chunk[::4096] = b"\\1" * len(_chunk[::4096])
with pool:
    concurrent.futures.wait(futures)
"""

# The calls that were queued never started, and nothing is left running.
BLOCKED_AFTER = """
import os
print("pid", os.getpid(), kept, "sent", len(sent),
      "cancelled", sum(f.cancelled() for f in futures),
      "running", sum(not f.done() for f in futures))
"""

# Grows to 4 MiB past the mark where a cell is told the kernel is near its cap,
# measured by the kernel itself so the baseline does not matter, and well
# short of the cap. Every page is written so it counts in the footprint.
NEAR_CAP = """
import albedo_memory
big = bytearray(albedo_memory.WARN + (4 << 20) - albedo_memory.footprint())
big[::4096] = bytes(len(big[::4096]))
print("grown")
"""

REMEMBER = 'import os\nkept = "still here"\nprint("pid", os.getpid())'
# The workers are stopped: what they grew no longer changes.
RECALL = """
import os, time
before = grown[0]
time.sleep(0.5)
print("pid", os.getpid(), kept, "stopped" if grown[0] == before else "growing")
"""


def capped_kernel() -> closing[Kernel]:
    return closing(Kernel(env={"ALBEDO_KERNEL_MEMORY_BYTES": str(CAP)}))


def cell(kernel: Kernel, code: str, status: str | None = "ok") -> dict[str, Any]:
    done = kernel.execute(code)
    if status is not None:
        assert done["status"] == status, done
    return done


def pid(kernel: Kernel, code: str, before: str = "") -> tuple[int, str]:
    """The pid a cell printed, and its output; `before` is what an earlier
    cell said, shown when this one printed none."""
    out = cell(kernel, code, None)["output"]
    assert "pid " in out, f"{out}\nbefore it: {before}"
    return int(out.split("pid ", 1)[1].split()[0]), out


def test_output_past_the_preview_is_spilled_whole() -> None:
    with capped_kernel() as kernel:
        result = cell(
            kernel,
            f"for i in range({LINES}):\n"
            "    print(f'line {i:05d} ' + 'x' * 60)\n"
            "print('the last line')",
        )
        assert result["truncated"]
        assert "line 00000" in result["output"]
        assert "the last line" not in result["output"].split("[output was")[0]
        note = result["output"].rsplit("[output was", 1)[1]
        spill = note.split(" in ", 1)[1].split(":")[0]
        with Path(spill).open("rb") as spilled:
            content = spilled.read()
        assert content.startswith(b"line 00000 xxx"), content[:40]
        assert content.endswith(b"the last line\n"), content[-40:]
        assert note.startswith(f" {len(content)} bytes; all of it is in"), note
        read = cell(kernel, f"print(files.read({spill!r}, start_line={LINES - 1}))")
        assert f"line {LINES - 1:05d}" in read["output"]
        assert "the last line" in read["output"]


def test_cell_output_pages_its_spill_past_the_memory_prefix() -> None:
    with capped_kernel() as kernel:
        spilled = cell(kernel, "print('p' * 2097152 + 'A€🙂Z', end='')")
        result = cell(
            kernel,
            f"id = {spilled['id']!r}\n"
            "assert output.read(id, offset=1048576-2, limit=10) == 'p' * 10\n"
            "first = output.read(id, offset=2097152, limit=5)\n"
            "assert first == 'A€' and first.next_offset == 2097156\n"
            "second = output.read(id, offset=first.next_offset, limit=5)\n"
            "assert second == '🙂Z' and second.next_offset == 2097161\n"
            "assert output.read(id, offset=second.next_offset, limit=5) == ''\n"
            "print('cell spill pages verified')",
        )
        assert "cell spill pages verified" in result["output"]


def test_a_cell_past_the_memory_cap_is_interrupted_and_the_namespace_kept() -> None:
    with capped_kernel() as kernel:
        cell(kernel, HOG, "interrupted")
        # Over the cap already, a cell that frees memory still runs.
        freed = cell(kernel, "import gc\ndel chunks\ngc.collect()\nprint('freed')")
        assert freed["output"].strip() == "freed"
        # The memory really went: the next hog is stopped at the cap again.
        cell(kernel, HOG, "interrupted")


def test_a_cell_whose_threads_pass_the_cap_is_interrupted_and_the_namespace_kept() -> (
    None
):
    with capped_kernel() as kernel:
        before, _ = pid(kernel, REMEMBER)
        hog = cell(kernel, THREAD_HOG, "interrupted")
        after, out = pid(kernel, RECALL, hog["output"])
        assert "still here stopped" in out, hog["output"]
        assert before == after, out


def test_threads_blocked_on_sockets_are_unblocked_and_the_kernel_kept() -> None:
    with capped_kernel() as kernel:
        before, _ = pid(kernel, REMEMBER)
        blocked = cell(kernel, BLOCKED_POOL, "interrupted")
        # A restart would lose `kept`; the harness has no daemon to do it.
        assert "restart" not in blocked, blocked["output"]
        after, out = pid(kernel, BLOCKED_AFTER, blocked["output"])
        assert before == after, out
        assert "still here sent 8 cancelled 32 running 0" in out


def test_a_cell_that_ends_near_the_cap_is_told_once() -> None:
    with capped_kernel() as kernel:
        grown = cell(kernel, NEAR_CAP)
        assert "grown" in grown["output"]
        assert "of its 96 MiB cap" in grown["output"]
        assert "Largest values: big (" in grown["output"]
        # Still there, and no larger: the next cell is not told again.
        quiet = cell(
            kernel,
            "a, b = 1, 2\n"
            "_report = cells.usage(limit=1)\n"
            "assert 0 < _report.footprint_bytes < _report.cap_bytes == 96 << 20\n"
            "assert _report.variables == 3 and _report.types == {'int': 2}\n"
            "assert _report.estimated_bytes == sum(map(sys.getsizeof, (big, a, b)))\n"
            "_top, = _report.largest\n"
            "assert _top.name == 'big' and _top.type == 'bytearray'\n"
            "assert _top.estimated_bytes == sys.getsizeof(big)\n" + ALIVE,
        )
        assert quiet["output"].strip() == "alive 1024"


def test_the_warning_cutoff_spares_helpers_and_names_used_since() -> None:
    with capped_kernel() as kernel:
        names = [f"old{i}" for i in range(100)]
        cell(
            kernel,
            ", ".join(names) + " = range(100)\ndef helper(): return old0\n"
            "class Box:\n    def read(self): return old3",
        )
        for _ in range(29):
            cell(kernel, "0")
        note = cell(kernel, NEAR_CAP)["output"]
        assert "100 int" in note and "98 variables last used by cell 1," in note
        assert "cells.discard_unused(through=1, keep=('name', ...))" in note
        cell(kernel, "cells.discard_unused(through=1, keep=('name', ...))", "error")
        cell(kernel, "assert old1 == 1")
        cell(kernel, "_gone = cells.discard_unused(through=1, keep=('old2',))")
        cell(kernel, "assert helper() == 0 and old1 + old2 == Box().read()")
        cell(kernel, "assert set(_gone) == {f'old{i}' for i in range(4, 100)}")


def test_a_dynamic_helper_explains_why_cleanup_stops() -> None:
    with capped_kernel() as kernel:
        cell(kernel, "data = 3\ndef lookup(key): return globals()[key]")
        note = cell(kernel, NEAR_CAP)["output"]
        assert "a helper looks up names dynamically" in note
        refusal = cell(kernel, "cells.discard_unused(through=1)", "error")
        assert "a helper looks up names dynamically" in str(refusal)
        cell(kernel, "assert lookup('data') == 3")


def test_a_cell_stopped_while_it_deletes_a_name_is_interrupted() -> None:
    with capped_kernel() as kernel:
        cell(kernel, DELETE_HOG, "interrupted")


@pytest.mark.skipif(sys.platform != "linux", reason="RLIMIT_DATA counts mappings")
def test_a_kernel_left_at_its_allocation_limit_runs_the_next_cell() -> None:
    # The next cell's timers must not need a thread that cannot start.
    with capped_kernel() as kernel:
        cell(kernel, AT_LIMIT)
        after = cell(kernel, ALIVE)
        assert after["output"].strip() == "alive 1024"


def test_one_allocation_past_the_cap_raises_and_the_kernel_keeps_answering() -> None:
    # A single allocation sails past the 100 ms sample; the limit stops it.
    with capped_kernel() as kernel:
        failed = cell(kernel, ALLOCATE, "error")
        assert "MemoryError" in failed["output"]
        alive = cell(kernel, ALIVE)
        assert alive["output"].strip() == "alive 1024"


def test_reading_a_file_past_the_cap_whole_is_refused_with_a_way_out() -> None:
    with capped_kernel() as kernel:
        result = cell(kernel, BIG_READ)
        refusals = [
            line
            for line in result["output"].splitlines()
            if line.startswith("refused:")
        ]
        assert len(refusals) == 3, result["output"]
        for line in refusals:
            assert "files.read" in line
            assert "192 MiB" in line
        assert "chunk 1048576" in result["output"]
        assert "small hello" in result["output"]


def test_children_a_cell_starts_are_not_limited_like_the_kernel() -> None:
    with capped_kernel() as kernel:
        result = cell(kernel, CHILDREN)
        assert result["output"].count("child 402653184") == 2, result["output"]
        again = cell(kernel, ALLOCATE, "error")
        assert "MemoryError" in again["output"]


def test_large_values_move_to_disk_behind_handles_that_page() -> None:
    with capped_kernel() as kernel:
        cell(kernel, BIG_TEXT, None)
        out = cell(kernel, PAGE_TEXT)["output"]
        assert "type Paged 110000000" in out
        assert "read '0123456789\\n' '0123456789\\n'" in out
        assert "head '0123456789\\n0123456789\\n'" in out
        assert "tail '0123456789\\n'" in out
        assert "iter '0123456789\\n'" in out
        assert "load refused: True" in out
        assert "pickled True 0123" in out


def test_a_value_whose_size_probe_raises_stays_while_others_move_to_disk() -> None:
    with capped_kernel() as kernel:
        built = cell(kernel, ODD_SIZE, None)
        # The sampler may land after the text is built and before the cell
        # ends; the cap then interrupts the cell, and the move to disk is the
        # same.
        assert built["status"] in ("ok", "interrupted"), built
        before = int(built["output"].split("pid ", 1)[1].split()[0])
        after, out = pid(kernel, ODD_AFTER)
        assert before == after
        assert "Closed Paged" in out


def test_a_cell_stopped_by_the_cap_has_its_partial_list_moved_to_disk() -> None:
    with capped_kernel() as kernel:
        cell(kernel, GROW_ROWS, "interrupted")
        paged = cell(kernel, PAGE_ROWS)
        assert "type Paged True" in paged["output"]
        assert "head 'row 0\\nrow 1\\n'" in paged["output"]
        assert "iter row 0 5" in paged["output"]


def test_the_kernel_reports_itself_bloated_only_while_over_its_cap() -> None:
    # The daemon recycles a bloated kernel when its session rests, and
    # keeps a healthy one resident; this is the kernel's half.
    with capped_kernel() as kernel:
        cell(kernel, ALIVE)
        assert not any(f["bloated"] for f in kernel.observed("cells"))
        cell(kernel, BLOAT, None)
        assert kernel.observed("cells")[-1]["bloated"]


ALIVE = "print('alive', len(bytearray(1024)))"
# Untouched zero pages: the sampled footprint never sees them.
ALLOCATE = f"x = bytearray({4 * CAP})"
