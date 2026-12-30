"""Large namespace values moved to disk behind a handle that pages like job output.

A kernel past its memory cap after a cell moves each large top-level value to
a file in the output directory and binds the name to a `Paged` handle: a str,
bytes or list of lines is written as text or raw bytes, anything else is
pickled. The handle is small and pickles, so it survives a release.
"""

import contextlib
import ctypes
import gc
import itertools
import os
import pickle
import sys
import types
from collections import Counter
from collections.abc import Iterator, Sized
from pathlib import Path
from typing import BinaryIO, TypeGuard, override

import albedo_api
import albedo_capture
import albedo_memory
import albedo_output
import albedo_state
from albedo_memory import mebibytes

# A value this large is moved: the size the saved state would skip anyway.
MOVE_MIN = albedo_state.STATE_MAX_VALUE
WRITE_CHUNK = 1 << 20
SAMPLE = 200


def size_of(value: object) -> int:
    """What a value holds, cheaply: exact for str, bytes and arrays, sampled
    for containers, shallow for anything else. A value whose size probe raises
    (an `nbytes` or `__sizeof__` of its own) counts as 0 and stays in memory."""
    try:
        return _measure(value)
    except Exception:  # noqa: BLE001 -- user __sizeof__/nbytes probe failure counts as 0
        return 0


def _measure(value: object) -> int:
    if isinstance(value, (str, bytes, bytearray)):
        return sys.getsizeof(value)
    if isinstance(value, memoryview):
        return value.nbytes
    nbytes = getattr(value, "nbytes", None)
    if isinstance(nbytes, int):
        return nbytes
    if isinstance(value, dict):
        items = list(itertools.islice(value.items(), SAMPLE))
        each = sum(sys.getsizeof(k) + sys.getsizeof(v) for k, v in items)
    elif isinstance(value, (list, tuple, set, frozenset)):
        items = list(itertools.islice(value, SAMPLE))
        each = sum(sys.getsizeof(item) + 8 for item in items)
    else:
        return sys.getsizeof(value)
    shallow = sys.getsizeof(value)
    return shallow + (each * len(value) // len(items) if items else 0)


class Paged:
    """A value held on disk. `read(offset, limit)` pages its bytes as text,
    `head()` and `tail()` preview it, `load()` brings it back whole (refused
    past the memory cap), and a text or line value iterates its lines."""

    def __init__(
        self, path: str, kind: str, size: int, length: int | None, container: str = ""
    ) -> None:
        self.path = path
        self.kind = kind  # "text", "bytes", "lines" or "pickle"
        self.size = size
        self.length = length
        self.container = container  # "list" or "tuple" for kind "lines"

    def __len__(self) -> int:
        if self.length is None:
            raise TypeError("the value on disk has no length")
        return self.length

    @override
    def __repr__(self) -> str:
        count = {"text": "characters", "bytes": "bytes", "lines": "lines"}.get(
            self.kind, "items"
        )
        held = f", {self.length:,} {count}" if self.length is not None else ""
        return (
            f"<on disk: {self.kind} ({mebibytes(self.size)}{held}) at {self.path};"
            " page it with .read(offset, limit), .head(), .tail(lines=)>"
        )

    def _require_text(self) -> None:
        if self.kind == "pickle":
            raise TypeError(
                f"a pickled {self.container or 'value'} cannot be paged;"
                " .load() brings it back if it fits under the memory cap"
            )

    def _bytes(self, offset: int, limit: int) -> bytes:
        try:
            with Path(self.path).open("rb") as file:
                file.seek(offset)
                return file.read(limit)
        except FileNotFoundError:
            raise FileNotFoundError(
                f"{self.path} is gone (spill files are kept for 14 days)"
            ) from None

    def read(
        self, offset: int = 0, limit: int = albedo_api.OUTPUT_PREVIEW
    ) -> albedo_api.Text:
        """A page of at most `limit` bytes from byte `offset`, cut on
        characters; advance by the bytes the page used (`len(page.encode())`)."""
        self._require_text()
        if offset < 0 or not 4 <= limit <= albedo_api.OUTPUT_PREVIEW:
            raise ValueError(
                f"offset >= 0 and 4 <= limit <= {albedo_api.OUTPUT_PREVIEW};"
                " page with offset="
            )
        data = self._bytes(offset, limit)
        skip = albedo_output.continuation_bytes(
            data[: max(0, min(3, self.size - offset))]
        )
        data = data[skip:]
        if offset + skip + len(data) < self.size:
            data = data[: albedo_output.whole_characters(data)]
        return albedo_api.Text(data.decode("utf-8", errors="replace"))

    def head(self, n: int = 4000, *, lines: int | None = None) -> albedo_api.Text:
        self._require_text()
        data = self._bytes(0, albedo_api.OUTPUT_PREVIEW)
        return albedo_api.excerpt(
            data.decode("utf-8", errors="ignore"),
            n,
            lines,
            end=False,
            clipped=self.size > len(data),
        )

    def tail(self, n: int = 4000, *, lines: int | None = None) -> albedo_api.Text:
        self._require_text()
        start = max(0, self.size - albedo_api.OUTPUT_PREVIEW)
        data = self._bytes(start, albedo_api.OUTPUT_PREVIEW)
        return albedo_api.excerpt(
            data.decode("utf-8", errors="ignore"),
            n,
            lines,
            end=True,
            clipped=start > 0,
        )

    def __iter__(self) -> Iterator[str]:
        self._require_text()
        if self.kind == "bytes":
            raise TypeError("bytes on disk have no lines; page them with .read()")
        with Path(self.path).open(newline="") as file:
            for line in file:
                yield line.rstrip("\n") if self.kind == "lines" else line

    def load(self) -> object:
        """The value, whole. Refused when it is past the memory cap."""
        if self.size > albedo_memory.LIMIT:
            raise MemoryError(
                f"{self.path} is {mebibytes(self.size)}, past the kernel's"
                f" {mebibytes(albedo_memory.LIMIT)} memory cap; page it with .read(),"
                " iterate it, or files.read(path, start_line=, end_line=)"
            )
        if self.kind == "pickle":
            with Path(self.path).open("rb") as file:
                return albedo_state.engine()[0].load(file)
        with Path(self.path).open("rb") as file:
            data = file.read()
        if self.kind == "bytes":
            return data
        text = data.decode("utf-8")
        if self.kind == "text":
            return text
        lines = text.split("\n")[:-1] if text else []
        return tuple(lines) if self.container == "tuple" else lines


def _destination(name: str, suffix: str) -> tuple[BinaryIO, str]:
    handle, path = albedo_capture.new_spill_file(prefix=f"value-{name}-", suffix=suffix)
    return os.fdopen(handle, "wb"), path


def _write_text(file: BinaryIO, text: str) -> None:
    for start in range(0, len(text), WRITE_CHUNK):
        _ = file.write(text[start : start + WRITE_CHUNK].encode("utf-8"))


def _is_lines(value: object) -> TypeGuard[list[str] | tuple[str, ...]]:
    return (
        isinstance(value, (list, tuple))
        and bool(value)
        and all(
            isinstance(item, str) and "\n" not in item and "\r" not in item
            for item in value
        )
    )


def _write_paged(
    file: BinaryIO,
    value: object,
    lines: list[str] | tuple[str, ...] | None,
) -> None:
    with file:
        if isinstance(value, str):
            _write_text(file, value)
        elif isinstance(value, (bytes, bytearray)):
            _ = file.write(value)
        elif lines is not None:
            for start in range(0, len(lines), 100_000):
                _write_text(file, "\n".join(lines[start : start + 100_000]) + "\n")
        else:
            albedo_state.engine()[0].dump(value, file)


def move(name: str, value: object) -> Paged | None:
    """`value` written to the output directory, or None when it cannot be
    (an unpicklable object, or no directory)."""
    if albedo_capture.STATE.spill_dir is None:
        return None
    length = len(value) if isinstance(value, Sized) else None
    lines = value if _is_lines(value) else None
    if isinstance(value, str):
        kind, suffix, container = "text", ".txt", ""
    elif isinstance(value, (bytes, bytearray)):
        kind, suffix, container = "bytes", ".bin", ""
    elif lines is not None:
        kind, suffix, container = "lines", ".txt", type(value).__name__
    else:
        kind, suffix, container = "pickle", ".pkl", type(value).__name__
    try:
        file, path = _destination(name, suffix)
    except OSError:
        return None
    try:
        _write_paged(file, value, lines)
        return Paged(path, kind, Path(path).stat().st_size, length, container)
    except OSError, pickle.PicklingError, TypeError, AttributeError:
        with contextlib.suppress(OSError):
            Path(path).unlink()
        return None
    except BaseException:
        with contextlib.suppress(OSError):
            Path(path).unlink()
        raise


def trim() -> None:
    """Gives freed memory back to the system where the allocator can."""
    _ = gc.collect()
    with contextlib.suppress(OSError, AttributeError):
        ctypes.CDLL("libc.so.6").malloc_trim(0)


def ranked(
    namespace: dict[str, object], injected: set[str]
) -> list[tuple[int, str, type[object]]]:
    """Size, name and type of each value a cell bound, largest first."""
    return sorted(
        (
            (size_of(value), name, type(value))
            for name, value in list(dict.items(namespace))
            if not name.startswith("_")
            and name not in injected
            and not isinstance(
                value, (types.ModuleType, types.FunctionType, type, Paged)
            )
        ),
        key=lambda item: item[0],
        reverse=True,
    )


DYNAMIC_HELPER = (
    "Cannot discard old variables because a helper looks up names dynamically."
)


def unused(
    namespace: albedo_state.LazyNamespace,
    held: list[tuple[int, str, type[object]]],
    through: int,
) -> dict[str, int] | None:
    protected = namespace.helper_globals()
    if protected is None:
        return None
    return {
        name: size
        for size, name, _ in held
        if name not in protected
        and namespace.last_used.get(name, namespace.cell_number) <= through
    }


def discard_unused(
    namespace: albedo_state.LazyNamespace,
    injected: set[str],
    through: int,
    keep: set[str],
    *,
    busy: bool,
) -> dict[str, int]:
    if busy:
        raise RuntimeError("wait for other cells to finish before discarding variables")
    if through >= namespace.cell_number:
        raise ValueError("through must name a previous cell")
    old = unused(namespace, ranked(namespace, injected), through)
    if old is None:
        raise RuntimeError(DYNAMIC_HELPER)
    for name in keep:
        old.pop(name, None)
    for name in old:
        del namespace[name]
        namespace.last_used.pop(name, None)
    trim()
    return old


def usage(
    namespace: albedo_state.LazyNamespace,
    injected: set[str],
    limit: int,
) -> albedo_api.Record:
    held = ranked(namespace, injected)
    return albedo_api.Record(
        footprint_bytes=albedo_memory.footprint(),
        cap_bytes=albedo_memory.LIMIT,
        cell_number=namespace.cell_number,
        variables=len(held),
        estimated_bytes=sum(size for size, _, _ in held),
        note="Shallow estimates can miss nested data or count shared data twice.",
        types=dict(_types(held, limit)),
        largest=[
            albedo_api.Record(
                name=name,
                type=kind.__name__,
                estimated_bytes=size,
                last_used=namespace.last_used.get(name),
            )
            for size, name, kind in held[:limit]
        ],
    )


def _types(
    held: list[tuple[int, str, type[object]]], limit: int
) -> list[tuple[str, int]]:
    return Counter(kind.__name__ for _, _, kind in held).most_common(limit)


def near_cap(
    namespace: albedo_state.LazyNamespace, injected: set[str], start: int
) -> str:
    used = albedo_memory.footprint()
    if used is None or used < albedo_memory.warning(start):
        return ""
    held = ranked(namespace, injected)
    large = ", ".join(
        f"{name} ({mebibytes(size)})" for size, name, _ in held[:3] if size >= 1 << 20
    )
    note = (
        f"[kernel memory is {mebibytes(used)} of its {mebibytes(albedo_memory.LIMIT)}"
        " cap, and a cell that passes the cap is interrupted."
    )
    if large:
        note += f" Largest values: {large}."
    if len(held) >= 100:
        common = ", ".join(f"{n} {kind}" for kind, n in _types(held, 3))
        note += f" Most common: {common}."
    note += " See cells.usage() for sizes and last use."
    through = namespace.cell_number - 30
    old = unused(namespace, held, through)
    if old is None:
        note += f" {DYNAMIC_HELPER}"
    elif old:
        note += (
            f" {len(old)} variables last used by cell {through},"
            f" about {mebibytes(sum(old.values()))} together."
            " Put names you still need in keep:"
            f" cells.discard_unused(through={through}, keep=('name', ...))."
        )
    return note + "]\n"


def relieve(namespace: dict[str, object], injected: set[str]) -> str:
    """When the kernel is past its cap, moves every large value the namespace
    binds to disk and returns the note that names them, or "" when nothing
    moved. The moved names are rebound to `Paged` handles."""
    used = albedo_memory.footprint()
    if used is None or used <= albedo_memory.LIMIT:
        return ""
    held = ranked(namespace, injected)
    moved: list[str] = []
    handles: dict[int, Paged] = {}
    value: object = None
    with albedo_memory.headroom():
        for size, name, _ in held:
            if size < MOVE_MIN:
                break
            value = namespace[name]
            paged = handles.get(id(value)) or move(name, value)
            if paged is None:
                continue
            handles[id(value)] = paged
            namespace[name] = paged
            moved.append(f"{name} ({mebibytes(size)})")
        del value
        handles.clear()
    if not moved:
        return ""
    trim()
    now = albedo_memory.footprint() or 0
    stays = (
        " The process stays above the cap until its session rests and it is recycled."
        if now > albedo_memory.LIMIT
        else ""
    )
    return (
        f"[kernel memory was {mebibytes(used)}, cap {mebibytes(albedo_memory.LIMIT)}:"
        f" {', '.join(moved)} moved to disk, {mebibytes(now)} held now. Page a value"
        " with name.read(offset, limit), name.head() or name.tail(lines=), iterate it"
        f" for its lines, or name.load() (refused past the cap).{stays}]\n"
    )
