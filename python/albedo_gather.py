"""What the daemon's folder browser and project readers need from a remote host.

    albedo_gather.py

reads one JSON request line on stdin and prints one JSON snapshot. The daemon
interprets the snapshot with the same code it uses on its own disk
(albedo/workspace/folders.gleam, albedo/workspace/vcs.gleam), so this side only
collects: directory entries, which repository markers exist, the vcs
commands the daemon planned, file sizes, and project files. Everything comes
back in one ssh round trip per question.

Request: `{route, dir, files, plans, tracked, deadline, counted}`, `dir`
absolute and normalised. `route` is list, repo, preview or project, or exists,
which answers `directory` alone. A list runs its plans only with `files`. The
file route takes `{route, path, limit}` instead and answers `{size, modified,
data}` (base64, left out past `limit`) or
`{error}`. The run route takes `{route, root, commands, reads, cap,
head_limit, head_budget, deadline}`: it runs each command (an argv) at `root`
side by side and answers `{outputs, heads}`, an output `{status, stdout,
truncated}` (stdout base64, at most `cap` bytes) or `{timed_out}` or
`{missing}`, a head `{size, lines, data}` (as daemon/changes.gleam reads it) or
null. `tracked` names, per kind, the planned command
that lists a preview's tracked files and the separator its output uses.

Snapshot: `{directory, entries: {dir: [[name, dir, modified, symlink, size]]}, exists:
[path], outputs: {key: stdout}, sizes: {path: bytes}, files: {relative:
base64}}`. An output's key is its program and arguments joined by NUL; only
commands that exit 0 within the deadline answer.
"""

import base64
import json
import os
import stat
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Literal, NotRequired, TypedDict

type WireCommand = list[str | list[str]]


class Tracked(TypedDict, closed=True):
    command: WireCommand
    separator: str


class FileRequest(TypedDict, closed=True):
    route: Literal["file"]
    path: str
    limit: int


class RunRequest(TypedDict, closed=True):
    route: Literal["run"]
    root: str
    deadline: float
    commands: list[list[str]]
    cap: int
    reads: list[str]
    head_limit: int
    head_budget: int


class DirectoryRequest(TypedDict, closed=True):
    route: Literal["repo", "list", "preview", "project", "exists"]
    dir: str
    workspace: NotRequired[str]
    files: NotRequired[bool]
    plans: NotRequired[dict[str, list[WireCommand]]]
    tracked: NotRequired[dict[str, Tracked]]
    deadline: NotRequired[float]
    counted: NotRequired[int]


type Request = FileRequest | RunRequest | DirectoryRequest


class FileHead(TypedDict, closed=True):
    size: int
    lines: int
    data: str


class CommandOutput(TypedDict, closed=True):
    status: int
    stdout: str
    truncated: bool


class CommandTimedOut(TypedDict, closed=True):
    timed_out: bool


class CommandMissing(TypedDict, closed=True):
    missing: bool


MARKERS = (".jj", ".git")
SUBDIRECTORIES = 256  # child directories whose entries a preview lists
PROJECT_FILES = 512
PROJECT_BYTES = 8 * 1024 * 1024
FILE_BYTES = 1024 * 1024 + 1  # one past the instruction limit, so it still warns


def child(directory: str, name: str) -> str:
    return "/" + name if directory == "/" else f"{directory}/{name}"


def shown(name: str) -> bool:
    """Names the daemon can show and send back: valid UTF-8."""
    try:
        name.encode()
    except UnicodeEncodeError:
        return False
    else:
        return True


def entries(directory: str) -> list[list[object]]:
    try:
        names = [entry.name for entry in Path(directory).iterdir()]
    except OSError:
        return []
    listed: list[list[object]] = []
    for name in filter(shown, names):
        path = child(directory, name)
        symlink = Path(path).is_symlink()
        try:
            info = Path(path).stat()
            listed.append(
                [
                    name,
                    stat.S_ISDIR(info.st_mode),
                    int(info.st_mtime),
                    symlink,
                    info.st_size,
                ]
            )
        except OSError:
            listed.append([name, False, 0, symlink, 0])
    return listed


def marks(directory: str, exists: list[str]) -> str | None:
    """Record the markers at `directory`; the kind it roots, .jj first."""
    found = None
    for marker in MARKERS:
        path = child(directory, marker)
        if os.path.lexists(path) and (Path(path).is_file() or Path(path).is_dir()):
            exists.append(path)
            found = found or marker
    return found


def parent(directory: str) -> str | None:
    return None if directory == "/" else str(Path(directory).parent) or "/"


def checkout(directory: str, exists: list[str]) -> tuple[str, str] | None:
    """The nearest enclosing repository: (kind, root)."""
    current: str | None = directory
    while current is not None:
        found = marks(current, exists)
        if found is not None:
            return found[1:], current
        current = parent(current)
    return None


def key(program: str, args: list[str]) -> str:
    return "\0".join([program, *args])


def plan_command(command: WireCommand) -> tuple[str, list[str], str]:
    program, args, at = command
    if (
        isinstance(program, str)
        and isinstance(args, list)
        and all(isinstance(arg, str) for arg in args)
        and isinstance(at, str)
    ):
        return program, args, at
    raise ValueError("expected a gather command with program, arguments and location")


def run(
    command: WireCommand,
    root: str,
    directory: str,
    deadline: float,
) -> tuple[str, str | None]:
    program, args, at = plan_command(command)
    try:
        done = subprocess.run(  # noqa: S603 -- vetted gather plan argv list
            [program, *args],
            cwd=root if at == "root" else directory,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=deadline,
            check=False,
        )
    except OSError, subprocess.TimeoutExpired:
        return key(program, args), None
    output = done.stdout.decode(errors="replace") if done.returncode == 0 else None
    return key(program, args), output


def _collect_instruction_files(directory: str) -> list[str]:
    picked: list[str] = []
    for relative in ("", ".agents", ".albedo"):
        base = child(directory, relative) if relative else directory
        try:
            names = sorted(
                filter(shown, (entry.name for entry in Path(base).iterdir()))
            )
        except OSError:
            continue
        for name in names:
            if name.lower().endswith(".md") and Path(child(base, name)).is_file():
                picked.append(f"{relative}/{name}" if relative else name)
    return picked


def _collect_skill_files(directory: str, picked: list[str]) -> None:
    for relative in (".agents/skills", ".albedo/skills"):
        for root, directories, names in os.walk(child(directory, relative)):
            directories.sort()
            for name in sorted(filter(shown, names)):
                path = Path(root) / name
                if path.is_file() and len(picked) < PROJECT_FILES:
                    picked.append(os.path.relpath(path, directory))


def project(directory: str, workspace: str | None = None) -> dict[str, str]:
    """Project instruction files and skills, relative to `directory`."""
    picked = _collect_instruction_files(directory)
    _collect_skill_files(directory, picked)
    files: dict[str, str] = {}
    budget = PROJECT_BYTES
    for relative in picked:
        path = Path(child(directory, relative))
        try:
            source = path if workspace is None else path.resolve(strict=True)
            if workspace is not None and not source.is_relative_to(workspace):
                continue
            with source.open("rb") as handle:
                data = handle.read(min(FILE_BYTES, budget))
        except OSError:
            continue
        budget -= len(data)
        files[relative] = base64.b64encode(data).decode()
        if budget <= 0:
            break
    return files


def _stat_regular_file(path: str) -> os.stat_result | str:
    try:
        info = Path(path).stat()
    except FileNotFoundError, NotADirectoryError:
        return "does not exist"
    except OSError:
        return "cannot be read"
    if stat.S_ISDIR(info.st_mode):
        return "is a directory"
    if not stat.S_ISREG(info.st_mode):
        return "is not a regular file"
    return info


def read(path: str, limit: int) -> dict[str, object]:
    """A regular file's size, mtime and bytes: at most one byte past `limit`,
    so a file that grew since the stat still reads as too large."""
    info = _stat_regular_file(path)
    if isinstance(info, str):
        return {"error": info}
    found: dict[str, object] = {"size": info.st_size, "modified": int(info.st_mtime)}
    if info.st_size > limit:
        return found
    try:
        with Path(path).open("rb") as handle:
            data = handle.read(limit + 1)
    except OSError:
        return {"error": "cannot be read"}
    found["data"] = base64.b64encode(data).decode()
    return found


SNIFF = 8000  # bytes that tell a binary file
COUNTED = 64 * 1024 * 1024  # lines are counted in files up to this size


def ran(
    command: list[str], root: str, deadline: float, cap: int
) -> CommandOutput | CommandTimedOut | CommandMissing:
    try:
        done = subprocess.run(  # noqa: S603 -- vetted gather command argv list
            command,
            cwd=root,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=deadline,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return {"timed_out": True}
    except OSError:
        return {"missing": True}
    return {
        "status": done.returncode,
        "stdout": base64.b64encode(done.stdout[:cap]).decode(),
        "truncated": len(done.stdout) > cap,
    }


def _read_head_and_lines(path: str, size: int, want: int) -> tuple[bytearray, int]:
    lines, last = 0, b""
    kept = bytearray()
    with Path(path).open("rb") as handle:
        if size > COUNTED:
            kept.extend(handle.read(want))
        else:
            while chunk := handle.read(1 << 20):
                if len(kept) < want:
                    kept.extend(chunk[: want - len(kept)])
                lines += chunk.count(b"\n")
                last = chunk[-1:]
            if last not in (b"", b"\n"):
                lines += 1
    return kept, lines


def head(path: str, limit: int, budget: int) -> tuple[FileHead | None, int]:
    """A file's size, line count and first bytes: all of them while it fits
    `limit` and `budget`, else enough to tell binary content."""
    try:
        info = Path(path).stat()
    except OSError:
        return None, budget
    if not stat.S_ISREG(info.st_mode):
        return None, budget
    size = info.st_size
    whole = size <= limit and size <= budget
    want = size if whole else min(size, SNIFF)
    try:
        kept, lines = _read_head_and_lines(path, size, want)
    except OSError:
        return None, budget
    found: FileHead = {
        "size": size,
        "lines": lines,
        "data": base64.b64encode(kept).decode(),
    }
    return found, budget - (size if whole else 0)


def changes(request: RunRequest) -> dict[str, object]:
    root, deadline = request["root"], float(request["deadline"])
    commands = request["commands"]
    with ThreadPoolExecutor(max_workers=max(1, len(commands))) as pool:
        outputs = list(
            pool.map(lambda c: ran(c, root, deadline, int(request["cap"])), commands)
        )
    heads = []
    budget = int(request["head_budget"])
    for relative in request["reads"]:
        found, budget = head(child(root, relative), int(request["head_limit"]), budget)
        heads.append(found)
    return {"outputs": outputs, "heads": heads}


def _populate_preview_subdirs(
    directory: str, listed: dict[str, list[list[object]]]
) -> None:
    children = [
        child(directory, str(name))
        for name, is_directory, *_ in listed[directory]
        if is_directory and not str(name).startswith(".")
    ]
    for path in children[:SUBDIRECTORIES]:
        listed[path] = entries(path)


def _collect_preview_sizes(
    request: DirectoryRequest,
    kind: str,
    directory: str,
    outputs: dict[str, str],
) -> dict[str, int]:
    relatives: list[str] = []
    tracked = request.get("tracked", {}).get(kind)
    if tracked is not None:
        program, args, _ = plan_command(tracked["command"])
        listing = outputs.get(key(program, args)) or ""
        relatives = listing.split(tracked["separator"])
    sizes: dict[str, int] = {}
    for relative in relatives[: int(request.get("counted", 0))]:
        if not relative:
            continue
        path = child(directory, relative)
        try:
            info = Path(path).stat()
        except OSError:
            continue
        if stat.S_ISREG(info.st_mode):
            sizes[path] = info.st_size
    return sizes


def _mark_subdirs(
    directory: str, listed: list[list[object]], exists: list[str]
) -> None:
    for name, is_directory, *_ in listed:
        if is_directory:
            marks(child(directory, str(name)), exists)


def gather(request: Request) -> dict[str, object]:
    if request["route"] == "file":
        return read(request["path"], int(request["limit"]))
    if request["route"] == "run":
        return changes(request)
    route, directory = request["route"], request["dir"]
    snapshot: dict[str, object] = {"directory": Path(directory).is_dir()}
    if not snapshot["directory"] or route == "exists":
        return snapshot
    if route == "project":
        snapshot["files"] = project(directory, request.get("workspace"))
        return snapshot
    exists: list[str] = []
    listed = {directory: entries(directory)}
    snapshot.update(entries=listed, exists=exists)
    if route == "list":
        _mark_subdirs(directory, listed[directory], exists)
        if not request.get("files"):
            return snapshot
    found = checkout(directory, exists)
    if route == "preview":
        _populate_preview_subdirs(directory, listed)
    if found is not None:
        kind, root = found
        deadline = float(request.get("deadline", 2.0))
        plan = request.get("plans", {}).get(kind, [])
        with ThreadPoolExecutor(max_workers=max(1, len(plan))) as pool:
            answers = dict(pool.map(lambda c: run(c, root, directory, deadline), plan))
        outputs = {k: v for k, v in answers.items() if v is not None}
        snapshot["outputs"] = outputs
        if route == "preview":
            snapshot["sizes"] = _collect_preview_sizes(
                request, kind, directory, outputs
            )
    return snapshot


def main() -> int:
    request: Request = json.loads(sys.stdin.readline())
    print(json.dumps(gather(request)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
