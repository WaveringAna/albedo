"""Source ranges and diffs as syntax-highlighted images, for reviewing code by
its shape.

Rendering is albedo-render (native/render), run as a supervised `run` job
like the files plugin's searches; its pages attach to the running cell.
"""

import asyncio
import os
from collections.abc import Callable
from pathlib import Path
lazy import shutil
lazy import tempfile

from albedo_api import PythonApi, Text
from albedo_plugins.files import Search, _missing, _run
from albedo_shell import sh

# Built by native/render/install.sh next to the kernel's own files.
RENDERER = Path(__file__).resolve().parents[2] / "bin" / "albedo-render"
ROWS = 80  # display rows per image: legible after providers scale a page down
IMAGES = 4  # the kernel's per-cell image limit


def _make_code_resume(
    path: str | os.PathLike[str], end_line: int | None, columns: int
) -> Callable[[int, int], str]:
    def resume(line: int, row: int) -> str:
        end = f", {end_line}" if end_line is not None else ""
        width = f", columns={columns}" if columns != 79 else ""
        offset = f", start_row={row}" if row != 1 else ""
        return f"view_code({os.fspath(path)!r}, {line}{end}{width}{offset})"

    return resume


def _make_diff_resume(
    path: str | os.PathLike[str], *, staged: bool, columns: int
) -> Callable[[int, int], str]:
    def resume(line: int, row: int) -> str:
        index = ", staged=True" if staged else ""
        width = f", columns={columns}" if columns != 80 else ""
        offset = f", start_row={row}" if row != 1 else ""
        return f"view_diff({os.fspath(path)!r}, {line}{index}{width}{offset})"

    return resume


async def _run_view_code(
    attach: Callable[[bytes], str],
    require_images: Callable[[], None],
    path: str | os.PathLike[str],
    *,
    start_line: int,
    end_line: int | None,
    columns: int,
    start_row: int,
) -> Text:
    renderer, target = _renderer(require_images, "view_code"), _existing(path)
    if target.is_dir():
        raise IsADirectoryError(f"{path} is a directory; view_code shows one file")
    return await _render(
        renderer,
        attach,
        target,
        os.fspath(path),
        start_line=start_line,
        end_line=end_line,
        columns=columns,
        options=[],
        resume=_make_code_resume(path, end_line, columns),
        start_row=start_row,
    )


async def _run_view_diff(
    attach: Callable[[bytes], str],
    require_images: Callable[[], None],
    path: str | os.PathLike[str],
    *,
    start_line: int,
    staged: bool,
    columns: int,
    start_row: int,
) -> Text:
    renderer, target = _renderer(require_images, "view_diff"), _existing(path)
    with tempfile.TemporaryDirectory(prefix="albedo-diff-") as scratch:
        diff = Path(scratch) / "changes.diff"
        tool, command = _diff_command(target, diff, staged=staged)
        status, output, _ = await _run(command)
        if status != 0:
            detail = output.strip()[-400:] or f"exit {status}"
            raise RuntimeError(f"{tool} diff failed: {detail}")
        if diff.stat().st_size == 0:
            kind = "staged" if staged else "uncommitted"
            return Text(f"no {kind} changes under {os.fspath(path)}")
        label = f"diff of {os.fspath(path)}" + (" (staged)" if staged else "")
        return await _render(
            renderer,
            attach,
            diff,
            label,
            start_line=start_line,
            end_line=None,
            columns=columns,
            options=["--language", "diff", "--no-line-numbers"],
            resume=_make_diff_resume(path, staged=staged, columns=columns),
            start_row=start_row,
        )


def setup(api: PythonApi) -> dict[str, object]:
    attach = api.attach_media
    require_images = api.require_images

    def view_code(
        path: str | os.PathLike[str],
        start_line: int = 1,
        end_line: int | None = None,
        *,
        columns: int = 79,
        start_row: int = 1,
    ) -> Search[Text]:
        """See lines start_line through end_line (default: as far as fits) as
        syntax-highlighted images, returned to you with this cell's result.
        Lines wrap at `columns`. At most 4 images of 80 display rows each; a
        wrapped line takes several rows, so wrap-heavy code fits fewer source
        lines per image. The text names the lines each image shows and the
        call that continues. `start_row` is the 1-based display row within
        `start_line`. Await it: `await view_code(path, 40, 120)`. If
        albedo-render is unavailable (Linux remote kernels get it; other remote
        hosts may not), read the text with files.read."""
        _check_range(start_line, end_line, columns, start_row)
        return Search(
            "view_code",
            lambda: _run_view_code(
                attach,
                require_images,
                path,
                start_line=start_line,
                end_line=end_line,
                columns=columns,
                start_row=start_row,
            ),
            "images",
        )

    def view_diff(
        path: str | os.PathLike[str] = ".",
        start_line: int = 1,
        *,
        staged: bool = False,
        columns: int = 80,
        start_row: int = 1,
    ) -> Search[Text]:
        """See your uncommitted changes under `path` (git diff; staged=True for
        the index) as highlighted images: each hunk with its surrounding lines,
        + for added and - for removed. `columns` is 80 so a 79-column line and
        its mark fit. Files git does not track yet are not included; view them
        with view_code. start_line counts lines of the diff, to continue where
        a call stopped. `start_row` is the 1-based display row within
        `start_line`. Await it: `await view_diff()`. If albedo-render is
        unavailable (Remote Linux kernels get it; other remote hosts may not),
        review the diff as text with run('git', 'diff') or `jj diff`, or use
        files.read."""
        _check_range(start_line, None, columns, start_row)
        return Search(
            "view_diff",
            lambda: _run_view_diff(
                attach,
                require_images,
                path,
                start_line=start_line,
                staged=staged,
                columns=columns,
                start_row=start_row,
            ),
            "images",
        )

    return {"view_code": view_code, "view_diff": view_diff}


def _diff_command(target: Path, diff: Path, *, staged: bool) -> tuple[str, str]:
    where = target if target.is_dir() else target.parent
    jj_root = None if staged else _jj_root(where)
    if jj_root is not None:
        jj_diff = [
            "jj",
            "-R",
            str(jj_root),
            "diff",
            "--git",
            "--no-pager",
            "--color=never",
            "--",
            str(target.resolve()),
        ]
        command = sh(t"{jj_diff} > {diff}")
        return "jj", command
    git = ["git", "-C", str(where)]
    changes = [
        *git,
        "diff",
        "--no-color",
        "--no-ext-diff",
        *(["--staged"] if staged else []),
        "--",
        str(target.resolve()),
    ]
    # Outside a repository git diff compares paths instead; ask first.
    command = sh(
        t"{[*git, 'rev-parse', '--git-dir']} > /dev/null && {changes} > {diff}"
    )
    return "git", command


def _jj_root(start: Path) -> Path | None:
    resolved = start.resolve()
    for directory in (resolved, *resolved.parents):
        if (directory / ".git").exists():
            return None
        if (directory / ".jj").is_dir():
            return directory
    return None


def _check_range(
    start_line: int, end_line: int | None, columns: int, start_row: int
) -> None:
    if start_line < 1 or (end_line is not None and end_line < start_line):
        raise ValueError("start_line >= 1 and end_line >= start_line")
    if start_row < 1:
        raise ValueError("start_row >= 1")
    if not 20 <= columns <= 400:
        raise ValueError("20 <= columns <= 400")


def _renderer(
    require_images: Callable[[], None],
    tool: str,
) -> str:
    """The renderer to run, checked before any work that needs it."""
    require_images()
    renderer = (
        str(RENDERER) if os.access(RENDERER, os.X_OK) else shutil.which("albedo-render")
    )
    if renderer is None:
        fallback = (
            "review the diff as text with run('git', 'diff') or jj diff, or "
            "use files.read"
            if tool == "view_diff"
            else "use files.read for the text"
        )
        raise RuntimeError(
            "albedo-render is not built or not on PATH; "
            f"{fallback}. Remote Linux kernels get it automatically."
        )
    return renderer


def _existing(path: str | os.PathLike[str]) -> Path:
    target = Path(path).expanduser()
    if not target.exists():
        raise FileNotFoundError(_missing(target, path))
    return target


async def _render(
    renderer: str,
    attach: Callable[[bytes], str],
    file: Path,
    label: str,
    *,
    start_line: int,
    end_line: int | None,
    columns: int,
    options: list[str],
    resume: Callable[[int, int], str],
    start_row: int,
) -> Text:
    """Render `file` and attach its pages to the cell. `resume` names the call
    that continues from a display row within a source line."""
    resolved = await asyncio.to_thread(file.resolve)
    with tempfile.TemporaryDirectory(prefix="albedo-view-") as out:
        argv = [
            renderer,
            resolved,
            "--out",
            out,
            "--start",
            start_line,
            "--end",
            end_line or 2**32,
            "--columns",
            columns,
            "--max-rows",
            ROWS,
            "--max-images",
            IMAGES,
            *options,
            *(["--start-row", start_row] if start_row != 1 else []),
        ]
        command = sh(t"{argv}")
        status, output, _ = await _run(command)
        if status != 0:
            failure = [
                line
                for line in output.splitlines()
                if line.startswith("albedo-render:")
            ]
            raise RuntimeError(
                failure[-1].removeprefix("albedo-render: ")
                if failure
                else f"albedo-render did not finish: {output.strip()[-400:]}"
            )
        return _attach_pages(attach, label, output, resume, (start_line, start_row))


def _parse_render_report(
    report: str,
) -> tuple[str, list[tuple[str, int, int, str]], tuple[int, int] | None]:
    language = "plain"
    shown: list[tuple[str, int, int, str]] = []
    rest: tuple[int, int] | None = None
    for line in report.splitlines():
        kind, _, fields = line.partition(" ")
        if kind == "language":
            language = fields
        elif kind == "image":
            file, first, last, size = fields.rsplit(" ", 3)
            shown.append((file, int(first), int(last), size))
        elif kind == "remaining":
            first, _, *row = fields.split()
            rest = (int(first), int(row[0]) if row else 1)
    return language, shown, rest


def _attach_pages(
    attach: Callable[[bytes], str],
    label: str,
    report: str,
    resume: Callable[[int, int], str],
    start: tuple[int, int],
) -> Text:
    """Attach each page the renderer wrote, in order, and say what was shown."""
    language, shown, rest = _parse_render_report(report)
    notes = [f"{label} ({language})"]
    for number, (file, first, last, size) in enumerate(shown, 1):
        try:
            _ = attach(Path(file).read_bytes())
        except ValueError as full:
            notes.append(f"image {number} not attached: {full}")
            rest = start if first == start[0] else (first, 1)
            break
        notes.append(f"image {number}: lines {first}-{last}, {size}")
    if rest is not None:
        line, row = rest
        display_row = f", display row {row}" if row != 1 else ""
        notes.append(f"not shown from line {line}{display_row}: {resume(line, row)}")
    return Text("\n".join(notes))
