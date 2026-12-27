"""Bounded file-access evidence and before/after diffs for the terminal view.

This is observation, not a sandbox. External processes and native writes may bypass it.
"""

import contextlib
import contextvars
import functools
import inspect
import os
import shlex
import sys
import time
from collections.abc import Awaitable, Callable, Generator
from dataclasses import dataclass
from enum import Enum, auto
from importlib.machinery import SourceFileLoader
from pathlib import Path
from types import FrameType
from typing import Protocol
lazy import difflib  # 0.2 MB a kernel that edits no file never needs

import albedo_shell

GUARD = contextvars.ContextVar("albedo_trace_guard", default=False)
_UNDIFFED = contextvars.ContextVar("albedo_trace_undiffed", default=False)
LIMIT = 128 * 1024
SNAPSHOT_BUDGET = 256 * 1024
ACTIVITY_LIMIT = 64
DELIVERY_LIMIT = 16
CHANGE_LIMIT = 16
DETAIL_LIMIT = 16_000
# The audit events a trace records.
OBSERVED = frozenset(
    {
        "open",
        "os.rename",
        "os.replace",
        "os.listdir",
        "os.scandir",
        "subprocess.Popen",
    }
)
# The import system's own code, and the calls in it that find and load a module.
# They open its source, bytecode and directory, which is not the cell reading
# those files, and a large package would fill the trace with them. The same
# code also serves a cell that reads a package's data or writes through a loader.
IMPORT_SYSTEM = SourceFileLoader.get_data.__code__.co_filename
IMPORTING = frozenset({"find_spec", "get_code"})


class SnapshotState(Enum):
    MISSING = auto()
    UNAVAILABLE = auto()


@contextlib.contextmanager
def undiffed() -> Generator[None]:
    """Keep activities but don't snapshot writes in this context or its child tasks."""
    with _UNDIFFED.set(True):
        yield


@contextlib.contextmanager
def unobserved() -> Generator[None]:
    """Harness bookkeeping inside this block, and tasks created in it, stay out
    of the trace."""
    token = GUARD.set(True)
    try:
        yield
    finally:
        GUARD.reset(token)


def text(value: object) -> str:
    return (
        os.fsdecode(value)
        if isinstance(value, (str, bytes, os.PathLike))
        else str(value)
    )


def command(args: object) -> str:
    """The command as a person would type it: no `sh -c` wrapper, no store path
    on argv[0]."""
    if not isinstance(args, (list, tuple)):
        return text(args)
    argv = [text(arg) for arg in args]
    if not argv:
        return ""
    script = albedo_shell.shell_script(argv)
    if script is not None:
        return script
    first = Path(argv[0])
    name = first.name if first.is_absolute() else argv[0]
    return shlex.join([name, *argv[1:]])


# Records how a noted call ended: whether it worked, and what the person
# watching sees of its result.
class Done(Protocol):
    def __call__(self, *, ok: bool = True, detail: str = "") -> None: ...


def _ignored(*, ok: bool = True, detail: str = "") -> None:  # noqa: ARG001  # implements Done protocol
    return None


def _omit(before: str | SnapshotState, after: str | SnapshotState) -> bool:
    if before is SnapshotState.MISSING and after is SnapshotState.UNAVAILABLE:
        return True
    return before == after and before is not SnapshotState.UNAVAILABLE


def _serial(value: object) -> bool:
    return type(value) is int and 0 < value < 1 << 63


def _measurement(value: object) -> bool:
    return type(value) is int and 0 <= value < 1 << 53


def _delivery_hint(raw: object) -> dict[str, object] | None:
    """Rebuild only the known fields. Never include a payload or error string."""
    if not isinstance(raw, dict):
        return None
    phase = raw.get("phase")
    if phase not in (
        "no_helper",
        "after_commit_error",
        "answered",
        "refused",
        "timeout",
        "unavailable",
        "unknown",
    ):
        return None
    if not _serial(raw.get("serial")) or not _measurement(raw.get("host_us")):
        return None
    fields: dict[str, object] = {
        "phase": phase,
        "serial": raw["serial"],
        "host_us": raw["host_us"],
    }
    if "previous_serial" in raw and _serial(raw["previous_serial"]):
        fields["previous_serial"] = raw["previous_serial"]
    if _measurement(raw.get("before_us")) and _measurement(raw.get("wait_us")):
        fields.update(before_us=raw["before_us"], wait_us=raw["wait_us"])
        work = raw.get("work")
        if (
            isinstance(work, dict)
            and work.keys() == {"elapsed_us", "requests", "rate_limits", "backoff_us"}
            and all(_measurement(value) for value in work.values())
        ):
            fields["work"] = work.copy()
    return fields if len(fields) == len(raw) else None


class Trace:
    def __init__(self, *, snapshots: bool = False) -> None:
        self.snapshots = snapshots
        self.activities: dict[tuple[str, str], dict[str, object]] = {}
        self.delivery: list[dict[str, object]] = []
        self.delivery_truncated = False
        self.before: dict[str, str | SnapshotState] = {}
        self.truncated: bool = False
        self.sealed: bool = False

    def delivered(self, method: str, kernel_us: int, hint: object, *, ok: bool) -> None:
        """Completed host replies, not a claim about their external effects."""
        if self.sealed or self.delivery_truncated or not _measurement(kernel_us):
            return
        fields = _delivery_hint(hint)
        if fields is None:
            return
        if len(self.delivery) == DELIVERY_LIMIT:
            self.delivery_truncated = True
            return
        fields.update(method=method, kernel_us=kernel_us, ok=ok)
        self.delivery.append(fields)

    def _reject_activity(self) -> bool:
        """Whether to drop an activity: the trace is sealed, or out of slots,
        which marks it truncated."""
        full = not self.sealed and len(self.activities) >= ACTIVITY_LIMIT
        self.truncated |= full
        return self.sealed or full

    def activity(self, kind: str, target: object, detail: str = "") -> Done:
        if self._reject_activity():
            return _ignored
        target = str(target)[:1000]
        entry: dict[str, object] = {"kind": kind, "target": target}
        started = time.monotonic()

        def done(*, ok: bool = True, detail: str = "") -> None:
            if self.sealed:
                return
            entry["ms"] = round((time.monotonic() - started) * 1000)
            entry["ok"] = ok
            if detail:
                self.truncated |= len(detail) > DETAIL_LIMIT
                entry["detail"] = detail[:DETAIL_LIMIT]

        if detail:
            self.truncated |= len(detail) > DETAIL_LIMIT
            entry["detail"] = detail[:DETAIL_LIMIT]
        self.activities[kind, target] = entry
        return done

    def renamed(self, source: str, destination: str) -> None:
        if self.sealed or _UNDIFFED.get() or source == destination:
            return
        # Atomic editors write a temporary file then replace the real target.
        # The temporary file is not an edit; snapshot the destination before rename.
        self.writing(destination)
        self.before.pop(source, None)

    def writing(self, path: str) -> None:
        if self.sealed or _UNDIFFED.get() or path in self.before or scratch(path):
            return
        if len(self.before) >= CHANGE_LIMIT:
            self.truncated = True
            return
        self.before[path] = snapshot(path)

    def display(self, content: str, title: str = "", description: str = "") -> None:
        if self._reject_activity():
            return
        label = (
            title.strip()
            or description.strip()
            or next((line.strip() for line in content.splitlines() if line.strip()), "")
            or "content"
        )[:1000]
        header = "\n".join(
            part
            for part in (
                f"**{title.strip()[:1000]}**" if title.strip() else "",
                description.strip()[:4000],
            )
            if part
        )
        detail = f"{header}\n\n{content}" if header and content else (header or content)
        self.truncated |= len(detail) > DETAIL_LIMIT
        entry: dict[str, object] = {
            "kind": "display",
            "target": label,
            "title": title.strip()[:1000],
            "description": description.strip()[:4000],
            "detail": content[:DETAIL_LIMIT],
        }
        self.activities[f"display:{len(self.activities)}", label] = entry

    def artifact(self, id: str, version: int, title: str) -> None:
        if self._reject_activity():
            return
        entry: dict[str, object] = {
            "kind": "artifact",
            "target": title[:1000],
            "artifact": {"id": id, "version": version},
        }
        self.activities[f"artifact:{len(self.activities)}", id] = entry

    def skill(self, name: str, scope: str, source: str) -> None:
        if ("skill", name) in self.activities or self._reject_activity():
            return
        self.activities["skill", name] = {
            "kind": "skill",
            "target": name[:1000],
            "skill": {"scope": scope[:64], "source": source[:1000]},
        }

    def _diff_change(
        self, path: str, old_text: str | None, after: str
    ) -> dict[str, object]:
        lines = list(
            difflib.unified_diff(
                (old_text or "").splitlines(keepends=True),
                after.splitlines(keepends=True),
                fromfile=path,
                tofile=path,
            )
        )
        diff = "".join(lines)
        self.truncated |= len(diff) > DETAIL_LIMIT
        return {
            "path": path[:1000],
            "kind": "diff",
            "diff": diff[:DETAIL_LIMIT],
            "added": sum(line.startswith("+") for line in lines[2:]),
            "removed": sum(line.startswith("-") for line in lines[2:]),
        }

    def delivery_report(self) -> dict[str, object]:
        """Private timings, never part of the persistable trace from finish()."""
        if not self.delivery:
            return {}
        report: dict[str, object] = {"delivery": self.delivery.copy()}
        if self.delivery_truncated:
            report["delivery_truncated"] = True
        return report

    def finish(self) -> dict[str, object]:
        if self.sealed:
            raise RuntimeError("trace is already sealed")
        self.sealed = True
        with unobserved():
            changes: list[dict[str, object]] = []
            snapshot_bytes = 0
            budget_spent = False
            for path, before in self.before.items():
                after = snapshot(path)
                if _omit(before, after):
                    continue
                if (
                    before is SnapshotState.UNAVAILABLE
                    or after is SnapshotState.UNAVAILABLE
                ):
                    changes.append(
                        {
                            "path": path[:1000],
                            "kind": "unavailable",
                            "reason": "binary, unreadable, or larger than 128 KiB",
                        }
                    )
                    continue
                old_text = before if isinstance(before, str) else None
                new_text = after if isinstance(after, str) else ""
                change = self._diff_change(path, old_text, new_text)
                if self.snapshots and not budget_spent:
                    snapshot_bytes, budget_spent = _attach_snapshot(
                        change, old_text, new_text, snapshot_bytes
                    )
                changes.append(change)
            return {
                "activities": [
                    activity.copy() for activity in self.activities.values()
                ],
                "changes": changes,
                "truncated": self.truncated,
            }

    def release(self) -> None:
        if not self.sealed:
            raise RuntimeError("trace must be sealed before release")
        self.before.clear()
        self.activities.clear()
        self.delivery.clear()


@functools.cache
def _temporary() -> tuple[str, ...]:
    # Where tempfile.gettempdir() looks, read without calling it: it opens a
    # probe file under a lock, and that open would come back to this hook.
    roots = {"/tmp", "/var/tmp", "/dev/shm"}
    roots |= {
        os.environ[name] for name in ("TMPDIR", "TEMP", "TMP") if os.environ.get(name)
    }
    return tuple({os.path.realpath(root).rstrip(os.sep) or os.sep for root in roots})


def scratch(path: str) -> bool:
    """Whether a write is scratch rather than an edit: in a temporary directory,
    outside the kernel's working directory and outside any git or jj checkout.
    A long turn writes many such files, and diffing them only buries the edits."""
    real = os.path.realpath(path)
    root = next((root for root in _temporary() if real.startswith(root + os.sep)), None)
    if root is None:
        return False
    try:
        if real.startswith(str(Path.cwd().resolve()) + os.sep):
            return False
    except OSError:
        pass
    folder = Path(real).parent
    while str(folder).startswith(root + os.sep):
        if (folder / ".git").exists() or (folder / ".jj").exists():
            return False
        folder = folder.parent
    return True


def snapshot(path: str) -> str | SnapshotState:
    try:
        if not Path(path).exists():
            return SnapshotState.MISSING
        if not Path(path).is_file() or Path(path).stat().st_size > LIMIT:
            return SnapshotState.UNAVAILABLE
        with Path(path).open("rb") as file:
            value = file.read(LIMIT + 1)
        return (
            value.decode("utf-8")
            if len(value) <= LIMIT and b"\0" not in value
            else SnapshotState.UNAVAILABLE
        )
    except OSError, UnicodeError:
        return SnapshotState.UNAVAILABLE


class TracedCapture(Protocol):
    trace: Trace


def _no_capture() -> None:
    return None


@dataclass
class _State:
    get_capture: Callable[[], TracedCapture | None] = _no_capture


_STATE = _State()


def current() -> TracedCapture | None:
    return _STATE.get_capture()


def note(kind: str, target: str, detail: str = "") -> Done:
    """Record what a harness tool did for the running cell, as it was asked
    for: the command run() started, the pattern files.find searched. `detail`
    is what the person watching sees of its result, such as a search's answer.
    Answers `done(ok=True, detail="")`, which records how the call ended and
    how long it took, while the cell's trace is still open."""
    capture = current()
    if capture is None:
        return _ignored
    return capture.trace.activity(kind, target, detail)


def artifact(id: str, version: int, title: str) -> bool:
    """Record that the running cell made or revised an artifact, so both
    clients can open it. Answers whether a cell's trace was there to take it."""
    capture = current()
    if capture is None:
        return False
    capture.trace.artifact(id, version, title)
    return True


def skill(load: dict[str, str]) -> None:
    """Record that the running cell loaded a skill, as the daemon named it:
    `name`, `scope`, and its installed `SKILL.md` as `source`."""
    capture = current()
    if capture is not None:
        capture.trace.skill(load["name"], load["scope"], load["source"])


async def noted[Result](
    kind: str,
    target: str,
    work: Awaitable[Result],
    judge: Callable[[Result], tuple[bool, str]] | None = None,
    detail: str = "",
) -> Result:
    """Awaits `work`, noted in the cell's trace with how long it took and how
    it ended: failed if it raised, else as `judge` reads its result (whether
    it worked, and the detail to show in place of `detail`)."""
    done = note(kind, target, detail)
    try:
        result = await work
    except BaseException:
        done(ok=False)
        raise
    if not judge:
        done()
    else:
        ok, judged_detail = judge(result)
        done(ok=ok, detail=judged_detail)
    return result


def _fs_path(value: object, label: str) -> str:
    if not isinstance(value, (str, bytes, os.PathLike)):
        raise TypeError(f"invalid {label} path")
    return os.fsdecode(value)


def _attach_snapshot(
    change: dict[str, object],
    old_text: str | None,
    new_text: str,
    snapshot_bytes: int,
) -> tuple[int, bool]:
    size = len((old_text or "").encode("utf-8")) + len(new_text.encode("utf-8"))
    if snapshot_bytes + size <= SNAPSHOT_BUDGET:
        change["old_text"] = old_text
        change["new_text"] = new_text
        return snapshot_bytes + size, False
    return snapshot_bytes, True


def _audit_open(capture: TracedCapture, raw_path: str | bytes, flags: object) -> None:
    path = os.path.normpath(Path(os.fsdecode(raw_path)).absolute())
    if path == "/proc" or path.startswith("/proc/"):
        # Process supervision is harness bookkeeping, not user exploration.
        return
    if path == os.devnull:
        return
    if not isinstance(flags, int):
        raise TypeError("invalid open flags")
    if flags & (os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC | os.O_APPEND):
        capture.trace.writing(path)
    else:
        capture.trace.activity("read", path)


def _audit_event(capture: TracedCapture, event: str, args: tuple[object, ...]) -> None:
    if event == "open" and isinstance(args[0], (str, bytes)):
        _audit_open(capture, args[0], args[2])
    elif event in ("os.rename", "os.replace") and len(args) >= 2:
        source = os.path.normpath(Path(_fs_path(args[0], "rename")).absolute())
        destination = os.path.normpath(Path(_fs_path(args[1], "rename")).absolute())
        capture.trace.renamed(source, destination)
    elif event in ("os.listdir", "os.scandir"):
        path = _fs_path(args[0], "list") if args else "."
        if path != "/proc" and not path.startswith("/proc/"):
            capture.trace.activity("list", path)
    elif event == "subprocess.Popen":
        capture.trace.activity("run", command(args[1]))


def _importing(hook: FrameType | None) -> bool:
    """Whether finding or loading a module raised the event that `hook`, an
    audit hook's own frame, is handling."""
    frame = hook.f_back if hook is not None else None
    while frame is not None and frame.f_code.co_filename == IMPORT_SYSTEM:
        if frame.f_code.co_name in IMPORTING:
            return True
        frame = frame.f_back
    return False


def install(get_capture: Callable[[], TracedCapture | None]) -> None:
    _STATE.get_capture = get_capture

    def audit(event: str, args: tuple[object, ...]) -> None:
        if event not in OBSERVED:
            return
        capture = get_capture()
        if capture is None or capture.trace.sealed or GUARD.get():
            return
        token = GUARD.set(True)
        try:
            # Guarded, since asking for the frame raises an audit event itself.
            if not _importing(inspect.currentframe()):
                _audit_event(capture, event, args)
        except Exception:  # noqa: BLE001 -- audit hook must never disrupt traced code; mark trace truncated
            if not capture.trace.sealed:
                capture.trace.truncated = True
        finally:
            GUARD.reset(token)

    sys.addaudithook(audit)
