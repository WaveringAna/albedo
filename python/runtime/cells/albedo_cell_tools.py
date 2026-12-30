"""Model-facing cell bindings: output, cells, media, display, parallel, end_turn."""

import ast
import asyncio
import codecs
import contextvars
import dataclasses
import inspect
import io
import os
import pathlib
import reprlib
import select
import threading
import traceback
import weakref
from collections.abc import (
    Awaitable,
    Callable,
    Iterable,
    Mapping,
    MutableMapping,
    Sequence,
)
from types import CodeType
from typing import Protocol, override

import albedo_api
import albedo_cell_metrics
import albedo_memory
import albedo_output
from albedo_capture import CELL_PREVIEW, PREVIEW, Capture
from albedo_cell_jobs import dict_items

REPR = reprlib.Repr()
REPR.maxstring = REPR.maxother = 4000
REPR.maxdict = REPR.maxlist = REPR.maxtuple = 50


def show(value: object) -> str:
    return (
        REPR.repr(value)
        .encode("utf-8", errors="replace")[:PREVIEW]
        .decode("utf-8", errors="ignore")
    )


def retained(archives: Mapping[str, Capture], id: str) -> Capture:
    capture = archives.get(id)
    if capture is None:
        raise LookupError(
            f"no retained output for {id!r}: only the 16 most recent cells and 64 "
            "most recent jobs keep output, so it may have rolled out; "
            "output.list() names what is kept, and a background job keeps its own "
            f"output on its handle: jobs[{id!r}].tail()"
        )
    return capture


def watch_output(
    watchers: MutableMapping[
        str, Callable[[], None] | weakref.WeakMethod[Callable[[], None]]
    ],
    id: str,
    notify: Callable[[], None],
) -> None:
    """Notify reads while the output is retained, without owning a bound
    method's job."""

    def expired(reference: weakref.WeakMethod[Callable[[], None]]) -> None:
        if watchers.get(id) is reference:
            watchers.pop(id, None)

    try:
        watchers[id] = weakref.WeakMethod(notify, expired)
    except TypeError:
        # Functions and other callables need a strong reference to stay usable.
        watchers[id] = notify


def notify_output_read(
    watchers: Mapping[str, Callable[[], None] | weakref.WeakMethod[Callable[[], None]]],
    id: str,
) -> None:
    notify = watchers.get(id)
    if isinstance(notify, weakref.WeakMethod):
        notify = notify()
    if notify is not None:
        notify()


def drain_native(
    *,
    lock: threading.RLock,
    native_fd: int,
    decoder: codecs.IncrementalDecoder,
    sinks: Mapping[asyncio.Task[object], Capture],
    native: Capture,
    final: bool = False,
) -> bool:
    """Fold whatever fd 1/2 already holds into the running cell; False once the
    pipe closes.

    Subprocesses and C extensions cannot be attributed through contextvars, so
    they are credited to the cell that is running, the way a terminal does.
    Both the pump thread and Python-level writes drain, so the two surfaces
    interleave in the order the bytes were produced. At a capture boundary,
    `final` hands over any unfinished UTF-8 sequence as a replacement character.
    """
    with lock:
        while True:
            try:
                data = os.read(native_fd, 65536)
                pipe_open = bool(data)
            except BlockingIOError:
                data, pipe_open = b"", True
            except OSError:
                data, pipe_open = b"", False
            text = decoder.decode(data, final=not data and (final or not pipe_open))
            if text:
                active_sinks = list(sinks.values())
                (active_sinks[0] if len(active_sinks) == 1 else native).write(text)
            if not data:
                return pipe_open


def native_output(fd: int, drain_fn: Callable[[], bool]) -> None:
    """Wake on output produced while no cell is writing."""
    try:
        while select.select([fd], [], [])[0] and drain_fn():
            pass
    except OSError:
        return


class Stream(io.TextIOBase):
    def __init__(
        self,
        *,
        lock: threading.RLock,
        drain_fn: Callable[[], bool],
        current_target: Callable[[], Capture],
    ) -> None:
        self._lock = lock
        self._drain = drain_fn
        self._current_target = current_target

    @override
    def writable(self) -> bool:
        return True

    @override
    def write(self, text: str) -> int:
        with self._lock:  # bytes already in the pipe were written first and stay first
            _ = self._drain()
            self._current_target().write(text)
        return len(text)

    @override
    def flush(self) -> None:
        pass

    @override
    def fileno(self) -> int:
        return 1


def show_media_on(
    capture: Capture,
    items: tuple[bytes | bytearray | memoryview | str | os.PathLike[str], ...],
    fps: float | None,
) -> albedo_api.Text:
    sources: list[bytes | os.PathLike[str]] = []
    for item in items:
        if isinstance(item, (bytes, bytearray, memoryview)):
            sources.append(bytes(item))
        elif isinstance(item, (str, os.PathLike)):
            sources.append(pathlib.Path(item))
        else:
            raise TypeError(
                f"show_media takes bytes or a path, not {type(item).__name__}"
            )
    return albedo_api.Text("\n".join(capture.attach_all(sources, fps)))


def display_on(
    capture: Capture | None,
    *,
    active: bool,
    content: str,
    title: str = "",
    description: str = "",
) -> albedo_api.Text:
    fields = {"content": content, "title": title, "description": description}
    for field, value in fields.items():
        if not isinstance(value, str):
            if field == "content":
                albedo_cell_metrics.reject("display_content")
            raise TypeError(f"display {field} must be str, not {type(value).__name__}")
    if capture is None or capture.kind != "cell" or not active:
        raise RuntimeError(
            "display attaches to a running cell; "
            "background work has no trace to carry it"
        )
    capture.display_trace(content, title=title, description=description)
    lines = len(content.splitlines()) if content else 0
    unit = "line" if lines == 1 else "lines"
    return albedo_api.Text(f"displayed content to user ({lines} {unit})")


async def _awaited(item: Awaitable[object]) -> object:
    """Await one item from inside its own coroutine. asyncio.gather keys its
    arguments in a dict, so it needs them hashable; a handle like a remote
    reference compares by value and is not."""
    return await item


async def parallel(*items: object, return_exceptions: bool = False) -> list[object]:
    """Await several awaitables at once and return their results in order.

    Pass job handles and calls together as they are created, or one iterable of
    them. Results come back in argument order. The
    first failure raises unless `return_exceptions=True`, which keeps the
    successes in their place."""
    calls: list[Awaitable[object]] = []
    for item in items:
        if inspect.isawaitable(item):
            calls.append(item)
            continue
        if isinstance(item, Iterable) and not isinstance(item, (str, bytes)):
            for part in item:
                if not inspect.isawaitable(part):
                    albedo_cell_metrics.reject("parallel_argument")
                    raise TypeError(
                        "parallel takes awaitables, not "
                        f"{type(part).__name__} in an iterable"
                    )
                calls.append(part)
            continue
        albedo_cell_metrics.reject("parallel_argument")
        raise TypeError(
            "parallel takes awaitables or an iterable of them, not "
            f"{type(item).__name__}"
        )
    return list(
        await asyncio.gather(
            *(_awaited(call) for call in calls), return_exceptions=return_exceptions
        )
    )


async def end_turn_call(
    *,
    host: albedo_api.Host,
    drain_final: Callable[[], bool],
    capture: Capture | None,
    force: bool,
) -> None:
    if capture is None:
        raise RuntimeError("end_turn works only from a cell: it ends the cell's turn")
    if not force:
        _ = drain_final()
        if capture.seen or capture.images:
            raise RuntimeError(
                "end_turn cannot run when the cell has stdout/stderr output or "
                "attached media; use a separate silent cell or pass force=True"
            )
    try:
        await host(
            "cells.end_turn", {} if capture.turn is None else {"turn": capture.turn}
        )
    except albedo_api.HostError as error:
        if error.code != "cell" or str(error) != "unknown cells operation":
            raise
        await host("cells.no_reply", {})


class Output:
    def __init__(
        self,
        *,
        host: albedo_api.Host,
        retained: Callable[[str], Capture],
        notify_read: Callable[[str], None],
        list_archives: Callable[[], Iterable[Capture]],
    ) -> None:
        self._host = host
        self._retained = retained
        self._notify_read = notify_read
        self._list_archives = list_archives

    async def read_shell(
        self, id: str, offset: int = 0, limit: int = 4000
    ) -> albedo_api.Record:
        """Read this session's retained human shell output, without running a command.

        Offsets count sanitized UTF-8 bytes. Follow next_offset until it is None;
        each page has text and next_offset and never splits a codepoint.
        """
        if not isinstance(id, str) or not id:
            raise ValueError("id must identify a user shell command in this session")
        if type(offset) is not int or offset < 0:
            raise ValueError("offset must be a nonnegative byte offset")
        if type(limit) is not int or not 4 <= limit <= PREVIEW:
            raise ValueError(f"limit must be between 4 and {PREVIEW} bytes")
        page = await self._host(
            "user_shell_output.read", {"id": id, "offset": offset, "limit": limit}
        )
        if not isinstance(page, dict):
            raise TypeError("expected page dict from user_shell_output.read")
        return albedo_api.Record(page)

    def read(
        self, id: str, offset: int = 0, limit: int = 4000
    ) -> albedo_api.OutputPage:
        """Read retained output by cell or job id, at most 64 KiB per call.
        Resume at page.next_offset. An unchanged offset means no more bytes
        can be read yet."""
        if limit > PREVIEW:
            albedo_cell_metrics.reject("output_limit")
            raise ValueError(
                f"limit is at most {PREVIEW} per read; "
                "page through the rest with offset="
            )
        capture = self._retained(id)
        result = albedo_output.read_page(capture, offset, limit)
        self._notify_read(id)
        return result

    def list(self) -> albedo_api.ReadyList[dict[str, object]]:
        """Every retained channel: cells, background jobs, and 'native'.

        'native' holds bytes written to fd 1/2 while no cell was running; bytes a
        cell's subprocesses write land in that cell's own output instead.
        """
        return albedo_api.ReadyList(
            {"id": c.id, "kind": c.kind, "bytes": c.seen, "retained": c.retained}
            for c in self._list_archives()
        )


def _saved_cell_fields(raw: object, method: str) -> tuple[str, str, dict[str, bool]]:
    if not isinstance(raw, dict):
        raise TypeError(f"expected cell dict from {method}")
    cell_id, source = raw.get("id"), raw.get("source")
    if not isinstance(cell_id, str) or not isinstance(source, str):
        raise TypeError(f"expected id and source strings from {method}")
    failed = raw.get("source_failed_v1")
    observation = {"source_failed_v1": failed} if isinstance(failed, bool) else {}
    return cell_id, source, observation


def _forward_saved_cell_output(outer: Capture, capture: Capture, cell_id: str) -> None:
    outer.write("[cell " + cell_id + "]\n" + capture.read(0, CELL_PREVIEW))
    for item in capture.images:
        # a saved cell's receipt can't attach to its caller.
        if isinstance(item.payload, str):
            continue
        try:
            note = outer.attach(item.payload, item.fps)
            if note.startswith("not attached"):
                outer.write(f"[image from cell {cell_id} {note}]\n")
        except ValueError as dropped:
            outer.write(f"[image from cell {cell_id} dropped: {dropped}]\n")


def _check_limit(limit: int) -> None:
    if not isinstance(limit, int) or limit < 1:
        raise ValueError("limit must be a positive integer")


def _parse_replacements(
    replacements: Iterable[Sequence[object]],
) -> list[tuple[str, str]]:
    pairs: list[tuple[str, str]] = []
    for raw_pair in replacements:
        pair = tuple(raw_pair)
        if len(pair) != 2 or not (
            isinstance(pair[0], str) and isinstance(pair[1], str)
        ):
            raise ValueError("replacements must be (old, new) string pairs")
        pairs.append((pair[0], pair[1]))
    return pairs


class _EvaluateCell(Protocol):
    async def __call__(
        self,
        source: str,
        cell_id: str,
        *,
        durable: bool = False,
        on_started: Callable[[], None] | None = None,
    ) -> object: ...


@dataclasses.dataclass(frozen=True)
class CellsRuntime:
    host: albedo_api.Host
    usage: Callable[[int], albedo_api.Record]
    discard_unused: Callable[[int, set[str]], dict[str, int]]
    cold_values: Callable[[tuple[str, ...] | None], dict[str, int]]
    compile_cell: Callable[[str, str], tuple[CodeType, CodeType | None, ast.Module]]
    evaluate: _EvaluateCell
    cell_read: Callable[[str], None]
    cancel_cell: Callable[[str], bool]
    current_capture: Callable[[], Capture | None]
    set_capture: Callable[[Capture], contextvars.Token[Capture | None]]
    reset_capture: Callable[[contextvars.Token[Capture | None]], None]
    remember: Callable[[Capture], None]
    swap_sink: Callable[[Capture | None], Capture | None]
    deliver_trace: Callable[[Capture], None]
    result_images: Callable[[Capture], list[object]]
    cell_traceback: Callable[[BaseException], str]


class Cells:
    """Immutable saved source. Repairs never automatically repeat side effects."""

    last_id: str | None = None

    def __init__(self, runtime: CellsRuntime) -> None:
        self._runtime = runtime

    def usage(self, limit: int = 20) -> albedo_api.Record:
        """Kernel footprint and cap in bytes, with shallow estimates for live variables.
        Show up to `limit` common types and largest values by name. `last_used` is
        a cell number or None if unknown. Untouched saved values are excluded.
        """
        _check_limit(limit)
        return self._runtime.usage(limit)

    def discard_unused(
        self, *, through: int, keep: Sequence[str] = ()
    ) -> dict[str, int]:
        """Drop old live variables except names in `keep` and helper globals."""
        if type(through) is not int or through < 0:
            raise ValueError("through must be a nonnegative cell number")
        if not isinstance(keep, (list, tuple)) or not all(
            isinstance(name, str) for name in keep
        ):
            raise ValueError("keep must be a sequence of names, e.g. ('data',)")
        return self._runtime.discard_unused(through, set(keep))

    def cold(self, limit: int = 10) -> dict[str, int]:
        """Return up to `limit` untouched variables by saved size in bytes."""
        _check_limit(limit)
        sizes = self._runtime.cold_values(None)
        largest = sorted(sizes, key=sizes.__getitem__, reverse=True)[:limit]
        return {name: sizes[name] for name in largest}

    def discard_cold(self, *names: str) -> dict[str, int]:
        """Drop named variables still untouched since restore and return their sizes."""
        return self._runtime.cold_values(names)

    async def _check_draft(
        self, id: str, pairs: Sequence[tuple[str, str]]
    ) -> str | None:
        source = await self._runtime.host(
            "cells.draft", {"id": id, "replacements": pairs}
        )
        if not isinstance(source, str):
            raise TypeError("expected source string from cells.draft")
        try:
            _ = self._runtime.compile_cell(source, "<albedo:" + id + ":check>")
        except (SyntaxError, ValueError) as error:
            return "".join(traceback.format_exception_only(type(error), error)).strip()
        return None

    def _nested_capture(self, cell_id: str, outer: Capture | None) -> Capture:
        capture = outer.child(cell_id) if outer is not None else Capture(cell_id)
        self._runtime.remember(capture)
        return capture

    async def read(
        self,
        id: str,
        *,
        start_line: object = 1,
        end_line: object = None,
        limit: object = 8000,
    ) -> str:
        """Return source lines, capped at `limit` bytes. Narrow with
        start_line/end_line."""
        if (
            not isinstance(start_line, int)
            or start_line < 1
            or (
                end_line is not None
                and (not isinstance(end_line, int) or end_line < start_line)
            )
        ):
            raise ValueError("expected positive inclusive line numbers")
        if not isinstance(limit, int) or limit < 1:
            raise ValueError("limit must be a positive byte count")
        self._runtime.cell_read(id)
        _, source, _ = _saved_cell_fields(
            await self._runtime.host("cells.read", {"id": id}), "cells.read"
        )
        lines = source.splitlines(keepends=True)
        data = "".join(lines[start_line - 1 : end_line]).encode(
            "utf-8", errors="replace"
        )
        if len(data) <= limit:
            return data.decode("utf-8", errors="ignore")
        return data[:limit].decode("utf-8", errors="ignore") + (
            f"\n[{limit} of {len(data)} bytes; the cell has {len(lines)} lines; "
            f"narrow with start_line/end_line or raise limit]"
        )

    async def info(self, id: str) -> albedo_api.Record:
        """Status (ok, error, interrupted, started, saved, lost, unavailable),
        parentage, whether the cell started, and how long a finished cell
        ran, without its source."""
        self._runtime.cell_read(id)
        cell = await self._runtime.host("cells.read", {"id": id})
        if not isinstance(cell, dict):
            raise TypeError("expected cell dict from cells.read")
        return albedo_api.Record(
            (str(key), value) for key, value in cell.items() if key != "source"
        )

    async def cancel(self, id: str) -> bool:
        """Request cancellation of a running cell and suppress its completion wake."""
        return self._runtime.cancel_cell(id)

    async def list(self, limit: int = 20) -> albedo_api.ReadyList[albedo_api.Record]:
        """Session cells, newest first: id, status, parent, and first line.
        Unlike output.list(), it reaches cells whose output has rolled out."""
        cells = await self._runtime.host("cells.list", {"limit": limit})
        return albedo_api.ReadyList(
            albedo_api.Record(cell) for cell in dict_items(cells)
        )

    async def trace(self, id: str) -> dict[str, object]:
        """Recorded cell activity and file diffs, not a complete list of effects.

        Diffs can be large; inspect the fields rather than printing the whole trace.
        """
        self._runtime.cell_read(id)
        trace = await self._runtime.host("cells.trace", {"id": id})
        if not isinstance(trace, dict):
            raise TypeError("expected trace dict from cells.trace")
        return trace

    async def run(
        self,
        id: str,
        replacements: Iterable[Sequence[object]] = (),
        *,
        allow_partial: bool = False,
        check: bool = False,
    ) -> object:
        """Repair exact unique text and execute a new saved copy.

        check=True compiles the rewrite and returns its compile error, or None when
        it compiles; nothing is saved and nothing runs.
        Use the compile-only check first for a cell that started. Traces can omit
        effects; inspect relevant external state too. Use allow_partial=True only
        if rerunning the whole cell is safe and authorized. A cell that failed to
        compile does not need the replay override.
        """
        pairs = _parse_replacements(replacements)
        if check:
            return await self._check_draft(id, pairs)
        cell_id, cell_source, observation = _saved_cell_fields(
            await self._runtime.host(
                "cells.prepare",
                {"id": id, "replacements": pairs, "allow_partial": allow_partial},
            ),
            "cells.prepare",
        )
        self.last_id = cell_id
        outer = self._runtime.current_capture()
        capture = self._nested_capture(cell_id, outer)
        token = self._runtime.set_capture(capture)
        outer_sink = self._runtime.swap_sink(capture)
        loop = asyncio.get_running_loop()
        began = loop.time()
        value: object = None
        error: BaseException | None = None
        status = "ok"
        try:
            value = await self._runtime.evaluate(cell_source, cell_id, durable=True)
            text = "" if value is None else show(value)
        except BaseException as failure:  # noqa: BLE001 -- capture any cell evaluation failure as durable cell status
            error = failure
            status = (
                "interrupted"
                if isinstance(
                    failure,
                    (
                        KeyboardInterrupt,
                        asyncio.CancelledError,
                        albedo_memory.CellMemoryCap,
                    ),
                )
                else "error"
            )
            capture.write(self._runtime.cell_traceback(failure))
            text = ""
        finally:
            _ = self._runtime.swap_sink(outer_sink)
            self._runtime.reset_capture(token)
            if outer is not None:
                _forward_saved_cell_output(outer, capture, cell_id)
        self._runtime.deliver_trace(capture)
        _ = await self._runtime.host(
            "cells.finish",
            {
                "id": cell_id,
                "outcome": {
                    "id": cell_id,
                    "status": status,
                    "duration": round(loop.time() - began, 3),
                    "output": capture.preview(status),
                    "value": text,
                    "truncated": capture.seen > CELL_PREVIEW,
                    "images": self._runtime.result_images(capture),
                    **observation,
                },
            },
        )
        capture.clear_images()
        if error is not None:
            raise error
        return value
