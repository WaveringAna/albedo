"""Guard raw cell process launches and blocking sleeps on the kernel loop.

Libraries, plugins and worker threads retain their normal APIs. Only a
binding that the kernel has set up can supply replacement calls.
"""

import os
import shlex
import sys
import threading
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path
from string.templatelib import Template
from types import FrameType
from typing import SupportsFloat, SupportsIndex
lazy import time

SHELLS = {"sh", "bash", "zsh", "dash", "ksh", "fish", "nu"}
CELL_PREFIX = "<albedo:"  # the filename every cell compiles under
BLOCKING_SLEEP = 1.0  # seconds; a shorter time.sleep from a cell is let through
SPAWN_EVENTS = {
    "subprocess.Popen",
    "os.system",
    "os.posix_spawn",
    "os.exec",
    "os.spawn",
}
# stdlib frames sit between a cell and the spawn it asked for; site-packages do
# not. shlex is a plain stdlib source file: sysconfig would cost 2 MB per kernel.
STDLIB = str(Path(shlex.__file__).parent)


class Refused(PermissionError):
    """An operation cells cannot perform directly."""


def shell_script(argv: Sequence[str]) -> str | None:
    """The script of `sh -c script` and its spellings (`bash -lc`), else None."""
    if not argv or Path(argv[0]).name not in SHELLS:
        return None
    for index, arg in enumerate(argv[1:], 1):
        if arg.startswith("--"):
            continue  # --norc, --login
        if not arg.startswith("-"):
            return None
        if "c" in arg[1:]:
            return argv[index + 1] if index + 1 < len(argv) else ""
    return None


def _shell_word(value: object) -> str:
    if isinstance(value, (str, bytes, os.PathLike)):
        return os.fsdecode(value)
    return str(value)


def sh(template: Template) -> str:
    """Render a POSIX shell template, quoting every interpolated value.

    Values that are lists or tuples are shell-joined as argv words. Pass
    format spec ``raw`` to splice a pre-built shell fragment verbatim.
    """
    parts: list[str] = []
    for item in template:
        if isinstance(item, str):
            parts.append(item)
        elif item.format_spec == "raw":
            parts.append(str(item.value))
        elif item.format_spec:
            raise ValueError(f"unsupported shell template spec: {item.format_spec!r}")
        elif isinstance(item.value, (list, tuple)):
            parts.append(shlex.join(_shell_word(part) for part in item.value))
        else:
            parts.append(shlex.quote(_shell_word(item.value)))
    return "".join(parts)


type SpawnAdvice = Callable[
    [str, str | None, Sequence[str] | None, str | None], Refused
]


@dataclass
class _State:
    installed: bool = False
    advice: SpawnAdvice | None = None
    sleep_hint: str = ""


_STATE = _State()


def on_spawn_refused(advice: SpawnAdvice, *, sleep_hint: str) -> None:
    """Register guidance at binding setup, never during spare preloading."""
    _STATE.advice = advice
    _STATE.sleep_hint = sleep_hint


def _from_cell(skip: int) -> bool:
    """Whether the spawn under way was asked for by cell code itself, rather
    than by a plugin or library the cell called. skip counts the audit hook's
    own frames above the spawning call."""
    try:
        frame: FrameType | None = sys._getframe(skip)  # noqa: SLF001 -- CPython frame inspection
    except ValueError:
        return False
    while frame is not None:
        name = frame.f_code.co_filename
        if name.startswith(CELL_PREFIX):
            return True
        stdlib = (
            name.startswith("<frozen")
            or (name.startswith(STDLIB) and "-packages" not in name)
            or name.endswith("/albedo_memory.py")
        )
        if not stdlib:
            return False
        frame = frame.f_back
    return False


def _strings(args: object) -> list[str]:
    if isinstance(args, (str, bytes, os.PathLike)):
        return [os.fsdecode(args)]
    if isinstance(args, (list, tuple)):
        return [
            os.fsdecode(arg) if isinstance(arg, (str, bytes, os.PathLike)) else str(arg)
            for arg in args
        ]
    return []


def sleep_refusal(seconds: float) -> Refused:
    """Why a cell may not block the kernel with time.sleep."""
    return Refused(
        f"time.sleep({seconds:g}) blocks the kernel; "
        f"use {_STATE.sleep_hint}`await asyncio.sleep({seconds:g})`."
    )


def guard(event: str, args: tuple[object, ...]) -> None:
    """Refuse direct spawns even in a kernel without a process binding."""
    if event not in SPAWN_EVENTS or not _from_cell(skip=2):
        return
    what = "subprocess" if event == "subprocess.Popen" else event
    advice = _STATE.advice
    if advice is None:
        raise Refused(f"cells cannot start programs directly with {what}")
    if event == "os.system":
        raise advice(what, _strings(args[0])[0], None, None)
    argv = _strings(args[2] if event == "os.spawn" else args[1])
    cwd = (
        _strings(args[2])[0]
        if event == "subprocess.Popen" and args[2] is not None
        else None
    )
    script = shell_script(argv)
    raise advice(what, script, argv if script is None else None, cwd)


def install() -> None:
    if not _STATE.installed:
        _STATE.installed = True
        real_sleep = time.sleep

        def _guarded_sleep(seconds: SupportsFloat | SupportsIndex, /) -> None:
            if (
                isinstance(seconds, (int, float))
                and seconds >= BLOCKING_SLEEP
                and threading.current_thread() is threading.main_thread()
                and _from_cell(skip=2)
            ):
                raise sleep_refusal(seconds)
            real_sleep(seconds)

        time.__dict__["sleep"] = _guarded_sleep
        sys.addaudithook(guard)
