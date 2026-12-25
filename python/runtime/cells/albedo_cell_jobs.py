"""Backgrounded cell job views, sidecar persistence, kernel state, and wakes."""

import asyncio
import base64
import contextlib
import inspect
import json
import os
import pathlib
import threading
import time
from collections.abc import Awaitable, Callable, Mapping, MutableMapping, Sequence
lazy import tempfile

import albedo_api
import albedo_notices
import albedo_output
import albedo_trace
from albedo_capture import Capture

MAX_JOB_SOURCE = 16_384


def dict_items(value: object) -> list[dict[str, object]]:
    if not isinstance(value, list):
        return []
    return [item for item in value if isinstance(item, dict)]


def int_field(record: dict[str, object], key: str) -> int:
    value = record.get(key)
    return value if isinstance(value, int) else 0


def file_id(path: str) -> tuple[int, int] | None:
    try:
        stat = pathlib.Path(path).stat()
    except OSError:
        return None
    return stat.st_mtime_ns, stat.st_size


def _capture_of(entry: dict[str, object]) -> Capture:
    capture = entry["capture"]
    if not isinstance(capture, Capture):
        raise TypeError(f"expected Capture, got {type(capture).__name__}")
    return capture


def cell_job_record(entry: dict[str, object]) -> dict[str, object]:
    return {k: v for k, v in entry.items() if k not in ("capture", "source")} | {
        "bytes": _capture_of(entry).seen
    }


class Backgrounded(dict[str, dict[str, object]]):
    """Backgrounded cells by id, as job records, under `lock`: the cell's
    serving task and the job views read them from other threads."""

    def __init__(self, limits: Mapping[str, int]) -> None:
        super().__init__()
        self.lock = threading.Lock()
        self.limits = limits  # read at each record, so a changed limit holds

    def knows(self, cell_id: str) -> bool:
        with self.lock:
            return cell_id in self

    def forget(self, cell_id: str) -> None:
        with self.lock:
            self.pop(cell_id, None)

    def live(self) -> list[dict[str, object]]:
        with self.lock:
            return [
                {k: e[k] for k in ("id", "command", "started_at")}
                for e in self.values()
                if e["state"] == "running"
            ]

    def record(self, capture: Capture, code: str, started_at: int) -> None:
        limit = self.limits["cell"]
        title = next(
            (
                s.lstrip("#").strip()[:120]
                for r in code.splitlines()
                if (s := r.strip())
            ),
            "",
        )
        with self.lock:
            if capture.id in self:
                return
            self[capture.id] = {
                "id": capture.id,
                "command": title or "python cell",
                "source": code[:MAX_JOB_SOURCE],
                "state": "running",
                "exit_code": None,
                "timed_out": False,
                "service": False,
                "kind": "cell",
                "parent_id": None,
                "started_at": started_at,
                "ended_at": None,
                "capture": capture,
            }
            for key, value in list(self.items()):
                if len(self) > limit and value["state"] != "running":
                    self.pop(key, None)

    def exited(
        self, cell_id: str, done: Mapping[str, object], *, timed_out: bool
    ) -> None:
        with self.lock:
            if (entry := self.get(cell_id)) and entry["state"] == "running":
                status = done.get("status")
                entry.update(
                    state="exited",
                    ended_at=int(time.time() * 1000),
                    timed_out=timed_out,
                    exit_code=0
                    if status == "ok"
                    else (None if status == "interrupted" else 1),
                )

    def normalize(self, record: dict[str, object]) -> dict[str, object]:
        pid = record.get("parent_id")
        if record.get("kind", "command") == "command" and isinstance(pid, str):
            with self.lock:
                parent = self.get(pid)
                keep = parent is not None and (
                    record.get("state") == "exited" or parent["state"] == "running"
                )
            if not keep:
                record["parent_id"] = None
        return record

    def view(self, msg: dict[str, object]) -> dict[str, object] | None:
        with self.lock:
            if msg["type"] == "job_list":
                entries = list(self.values())
                return {
                    "ok": True,
                    "jobs": [cell_job_record(e) for e in reversed(entries)],
                }
            job_id = msg.get("job")
            entry = self.get(job_id) if isinstance(job_id, str) else None
        if entry is None:
            return None
        raw_offset = msg.get("offset")
        offset = raw_offset if isinstance(raw_offset, int) else None
        raw_limit = msg.get("limit")
        if not isinstance(raw_limit, int):
            raise TypeError("limit must be an integer")
        start, next_offset, text = albedo_output.read_window(
            _capture_of(entry),
            offset,
            raw_limit,
            finished=entry["state"] != "running",
        )
        return {
            "ok": True,
            "job": cell_job_record(entry),
            "offset": start,
            "next_offset": next_offset,
            "text": text,
            "source": entry.get("source"),
        }

    def _sidecar_jobs(self, sidecar: str, seen: set[str]) -> list[dict[str, object]]:
        with contextlib.suppress(OSError, ValueError):
            with pathlib.Path(sidecar).open() as handle:
                raw = json.load(handle)
            if isinstance(raw, dict) and isinstance(raw.get("jobs"), list):
                return [
                    self.normalize(dict(item))
                    for item in raw["jobs"]
                    if isinstance(item, dict) and str(item.get("id")) not in seen
                ]
        return []

    def save(self, path: str) -> list[dict[str, object]]:
        with self.lock:
            entries = [dict(e) for e in self.values() if e["state"] != "running"]
        saved: list[dict[str, object]] = []
        jobs: list[dict[str, object]] = []
        for entry in entries:
            if persisted := _capture_of(entry).persist():
                rec, tail = cell_job_record(entry), persisted.get("tail")
                source = entry.get("source")
                saved.append(
                    {**rec, "source": source} if isinstance(source, str) else rec
                )
                jobs.append(
                    {
                        **rec,
                        **({"source": source} if isinstance(source, str) else {}),
                        "spill": persisted["spill"],
                        "spilled": persisted["spilled"],
                        "tail": base64.b64encode(tail).decode()
                        if isinstance(tail, bytes)
                        else None,
                    }
                )
        sidecar = path + ".jobs.json"
        jobs += self._sidecar_jobs(sidecar, {str(r["id"]) for r in jobs})
        if jobs:
            _write_sidecar_jobs(sidecar, jobs)
        return saved

    def restore(self, saved: object, captures: Mapping[str, Capture]) -> None:
        with self.lock:
            for entry in dict_items(saved):
                if (cid := str(entry["id"])) in captures and cid not in self:
                    self[cid] = {**entry, "state": "exited", "capture": captures[cid]}


def _write_sidecar_jobs(sidecar: str, jobs: list[dict[str, object]]) -> None:
    jobs.sort(key=lambda r: int_field(r, "started_at"), reverse=True)
    with albedo_trace.undiffed():
        sidecar_dir = pathlib.Path(sidecar).parent
        sidecar_dir.mkdir(exist_ok=True, parents=True)
        fd, tmp = tempfile.mkstemp(dir=sidecar_dir, prefix=".jobs.")
        try:
            with os.fdopen(fd, "w") as handle:
                json.dump({"jobs": jobs[:100]}, handle)
            pathlib.Path(tmp).replace(sidecar)
        except BaseException:
            with contextlib.suppress(OSError):
                pathlib.Path(tmp).unlink()
            raise


def save_kernel(
    path: str,
    *,
    archives: Mapping[str, Capture],
    state_hooks: Mapping[str, tuple[albedo_api.SaveState, albedo_api.RestoreState]],
    backgrounded: Backgrounded,
) -> dict[str, object]:
    """Retained cell and job output, described by spill files, and the plugins'
    own state, so a kernel restored from `path` reads them as this one did.
    What could not be kept is named in "lost" for the restore to report."""
    saved_archives: list[dict[str, object]] = []
    lost: list[str] = []
    for capture in archives.values():
        if capture.kind in ("cell", "job", "native"):
            saved = capture.persist()
            if saved is None:
                lost.append(capture.id)
            else:
                saved_archives.append(saved)
    plugins: dict[str, object] = {}
    for name, (save, _) in state_hooks.items():
        try:
            plugins[name] = save(path)
        except albedo_api.PartialSave as partial:
            plugins[name] = partial.state
            lost.extend(f"{name}: {part}" for part in partial.lost)
        except Exception as error:  # noqa: BLE001 -- isolate plugin state save failure and record it as lost
            # Lost like before it could be saved; the reason reaches the daemon.
            lost.append(f"{name}: {type(error).__name__}: {error}"[:200])
    return {
        "archives": saved_archives,
        "backgrounded": backgrounded.save(path),
        "plugins": plugins,
        "lost": lost,
    }


def _restore_archives(
    raw_archives: object,
    lost: list[str],
    *,
    archives: Mapping[str, Capture],
    remember: Callable[[Capture], None],
    set_native: Callable[[Capture], None],
) -> dict[str, Capture]:
    captures: dict[str, Capture] = {}
    for entry in dict_items(raw_archives):
        try:
            capture = Capture.revive(entry)
            if capture.spill is not None and not pathlib.Path(capture.spill).exists():
                raise FileNotFoundError(capture.spill)
        except OSError:
            lost.append(str(entry["id"]))
            continue
        captures[capture.id] = capture
        if capture.kind == "native":
            set_native(capture)
        elif capture.id not in archives:
            remember(capture)
    return captures


def _restore_plugins(
    raw_plugins: object,
    captures: dict[str, Capture],
    lost: list[str],
    state_hooks: Mapping[str, tuple[albedo_api.SaveState, albedo_api.RestoreState]],
) -> None:
    plugins = raw_plugins if isinstance(raw_plugins, dict) else {}
    for name, (_, restore) in state_hooks.items():
        if name in plugins:
            try:
                restore(plugins[name], captures)
            except Exception as error:  # noqa: BLE001 -- isolate plugin state restore failure and record it as lost
                lost.append(f"{name}: {type(error).__name__}: {error}"[:200])


def restore_kernel(
    saved: object,
    *,
    archives: Mapping[str, Capture],
    state_hooks: Mapping[str, tuple[albedo_api.SaveState, albedo_api.RestoreState]],
    backgrounded: Backgrounded,
    remember: Callable[[Capture], None],
    set_native: Callable[[Capture], None],
) -> list[str]:
    """Revive retained output and the plugins' state; returns what was lost:
    output the save could not keep or whose file is gone, and plugin state
    that would not save or restore."""
    if not isinstance(saved, dict):
        return []
    raw_lost = saved.get("lost")
    lost = (
        [item for item in raw_lost if isinstance(item, str)]
        if isinstance(raw_lost, list)
        else []
    )
    captures = _restore_archives(
        saved.get("archives"),
        lost,
        archives=archives,
        remember=remember,
        set_native=set_native,
    )
    backgrounded.restore(saved.get("backgrounded"), captures)
    _restore_plugins(saved.get("plugins"), captures, lost, state_hooks)
    return lost


async def _call_job_view(
    handler: Callable[
        [dict[str, object]],
        dict[str, object] | None | Awaitable[dict[str, object] | None],
    ],
    message: dict[str, object],
) -> tuple[dict[str, object] | None, dict[str, object] | None]:
    try:
        raw = handler(message)
        res = await raw if inspect.isawaitable(raw) else raw
    except ValueError as error:
        return None, {"ok": False, "code": "invalid", "error": str(error)}
    except LookupError as error:
        return None, {"ok": False, "code": "lost", "error": str(error)}
    except Exception as error:  # noqa: BLE001 -- translate plugin job view failure into failed reply
        return None, {"ok": False, "code": "failed", "error": str(error).lower()}
    return res, None


async def collect_job_view(
    message: dict[str, object],
    *,
    backgrounded: Backgrounded,
    job_views: Sequence[
        Callable[
            [dict[str, object]],
            dict[str, object] | None | Awaitable[dict[str, object] | None],
        ]
    ],
) -> dict[str, object]:
    """Answer a `job_list` or `job_read` for the port owner: each plugin that runs
    jobs lists its own, and the first to know a job's id reads it."""
    listing = message["type"] == "job_list"
    jobs: list[dict[str, object]] = []
    answer: dict[str, object] = (
        {"ok": True}
        if listing
        else {"ok": False, "code": "not_found", "error": "job not found"}
    )
    for handler in (backgrounded.view, *reversed(job_views)):
        res, error_answer = await _call_job_view(handler, message)
        if error_answer is not None:
            answer = error_answer
            break
        if res is None:
            continue
        if not listing:
            job_rec = res.get("job")
            if isinstance(job_rec, dict):
                res["job"] = backgrounded.normalize(job_rec)
            answer = res
            break
        jobs.extend(dict_items(res.get("jobs")))
    if listing and answer["ok"]:
        answer["jobs"] = sorted(
            (backgrounded.normalize(dict(i)) for i in jobs),
            key=lambda i: (
                i.get("state") != "running",
                i.get("kind") != "cell",
                -int_field(i, "started_at"),
            ),
        )[:100]
    return answer


def unjournaled(result: dict[str, object]) -> str:
    return "" if result.get("journaled", True) else ", result not journaled"


def _format_cell_announcement(batch: dict[str, dict[str, object]]) -> tuple[str, str]:
    display = "\n".join(
        (
            f"cell finished (status={result['status']}"
            f"{unjournaled(result)}, ran {result['duration']}s): "
            f"{result['summary']}"
        )
        for result in batch.values()
    )
    listed = "; ".join(
        (
            f"{id}: status={result['status']}{unjournaled(result)}, "
            f"ran {result['duration']}s"
        )
        for id, result in batch.items()
    )
    text = (
        "<system-note>background python cells finished: "
        + listed
        + ". output.read(id) reads the output and await cells.info(id) reads "
        f"the status; {albedo_notices.IDLE}</system-note>"
    )
    return display, text


async def _deliver_cell_announcement(
    batch: dict[str, dict[str, object]],
    display: str,
    text: str,
    *,
    archives: Mapping[str, Capture],
    host: Callable[[str, dict[str, object]], Awaitable[object]],
) -> str | None:
    posted = albedo_notices.key()
    while True:
        try:
            await host(
                "cells.completed",
                {"key": posted, "display": display, "text": text},
            )
        except Exception as error:  # noqa: BLE001 -- retry unknown daemon errors and preserve batch on failure
            # The daemon may have stored it before the call broke off; the
            # same key stores it once.
            if getattr(error, "code", "") == "unknown":
                await asyncio.sleep(2)
                continue
            for cell_id in batch:
                capture = archives.get(cell_id)
                if capture is not None:
                    capture.write(f"\n[completion notice not delivered: {error}]\n")
            return None
        else:
            return posted


async def announce_cells(
    *,
    background_results: MutableMapping[str, dict[str, object]],
    archives: Mapping[str, Capture],
    noticed: set[str],
    cell_notices: albedo_notices.Notices,
    host: Callable[[str, dict[str, object]], Awaitable[object]],
) -> None:
    while background_results:
        batch = dict(background_results)
        display, text = _format_cell_announcement(batch)
        posted = await _deliver_cell_announcement(
            batch, display, text, archives=archives, host=host
        )
        # A cell read while the notice was being stored left these already.
        unread = [cell_id for cell_id in batch if cell_id in background_results]
        for cell_id in batch:
            background_results.pop(cell_id, None)
        if posted is not None:
            noticed.update(unread)
            cell_notices.watch(
                host,
                posted,
                lambda batch=list(batch): not noticed.intersection(batch),
            )
            if len(unread) < len(batch):
                cell_notices.poke()
