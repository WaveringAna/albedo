"""Translate refused commands into calls to the active run binding."""

import os
import re
import shlex
from collections.abc import Sequence
from pathlib import Path
lazy import getopt

from albedo_shell import Refused, shell_script


def words(items: Sequence[object]) -> list[str]:
    """run()'s arguments as argv: text, paths, and numbers."""
    argv = []
    for item in items:
        if isinstance(item, (str, bytes, os.PathLike)):
            argv.append(os.fsdecode(item))
        elif isinstance(item, (int, float)) and not isinstance(item, bool):
            argv.append(str(item))
        else:
            raise TypeError(
                "run() arguments are text, paths, or numbers, "
                f"not {type(item).__name__}"
            )
    return argv


def call(
    argv: Sequence[str], cwd: str | None = None, env: dict[str, str] | None = None
) -> str:
    """Format `argv` as the `run()` call that starts it."""
    parts = [repr(arg) for arg in argv]
    if cwd:
        parts.append(f"cwd={cwd!r}")
    if env:
        parts.append(f"env={env!r}")
    return f"run({', '.join(parts)})"


SSH_OPTIONS = "46AaCfGgKkMNnqsTtVvXxYyZB:b:c:D:E:e:F:I:i:J:L:l:m:O:o:P:p:Q:R:S:W:w:"
SSH_SILENT = frozenset("FGiJNOQVW")


def ssh_target(argv: Sequence[str]) -> str | None:
    """The remote.connect() target for an ssh call that runs a remote command;
    None for tunnels, control calls, and calls with no remote command."""
    if not argv or Path(argv[0]).name != "ssh":
        return None
    try:
        options, rest = getopt.getopt(list(argv[1:]), SSH_OPTIONS)
    except getopt.GetoptError:
        return None
    if len(rest) < 2 or any(flag[1:] in SSH_SILENT for flag, _ in options):
        return None
    values = dict(options)
    destination = rest[0]
    port = values.get("-p")
    if destination.startswith("ssh://"):
        return None if "-l" in values or port is not None else destination
    dest_user, _, host = destination.rpartition("@")
    if not host or (port is not None and not port.isdigit()):
        return None
    login = values.get("-l") or dest_user
    who = f"{login}@" if login else ""
    return f"ssh://{who}{host}:{port}" if port else who + host


def ssh_hint(target: str) -> str:
    """One line naming the remote.connect() call that keeps an ssh destination."""
    return (
        f"ssh {target} runs one command per sign-in. "
        f'remote.connect("{target}") keeps one connection: '
        f'rem = await remote.connect("{target}"); await rem.run("uname").text()'
    )


def _unquoted(script: str) -> str:
    """Blank quoted text in `script` so shell syntax outside quotes shows."""
    out, quote, escaped = [], "", False
    for char in script:
        if escaped:
            out.append(" ")
            escaped = False
        elif char == "\\" and quote != "'":
            out.append(" ")
            escaped = True
        elif quote:
            out.append(" ")
            quote = "" if char == quote else quote
        elif char in "'\"":
            out.append(" ")
            quote = char
        else:
            out.append(char)
    return "".join(out)


_LIMIT = re.compile(r"^(head|tail)(?:\s+-n\s*(\d+)|\s+-(\d+))?$")


def _split(text: str, plain: str, separator: str) -> list[tuple[str, str]]:
    """text, and its unquoted form, cut where separator stands outside quotes."""
    parts, start = [], 0
    for match in re.finditer(separator, plain):
        parts.append((text[start : match.start()], plain[start : match.start()]))
        start = match.end()
    parts.append((text[start:], plain[start:]))
    return parts


def _stage(text: str) -> tuple[list[str], dict[str, str]]:
    """One pipeline stage's argv and the NAME=value words before it."""
    argv = shlex.split(text)
    env: dict[str, str] = {}
    for index, word in enumerate(argv):
        if not re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", word):
            return argv[index:], env
        name, _, value = word.partition("=")
        env[name] = value
    raise ValueError("a stage with no program")


def _parse_pipeline(script: str, plain: str) -> tuple[str | None, list[str]] | None:
    cwd: str | None = None
    stages: list[str] | None = None
    for text, part in _split(script, plain, r"&&|;|\n"):
        if not text.strip():
            continue
        piped = [stage for stage, _ in _split(text, part, r"\|")]
        if any(not stage.strip() for stage in piped):
            return None
        words = shlex.split(piped[0])
        if words[:1] == ["cd"] and stages is None:
            if (
                cwd is not None
                or len(piped) != 1
                or len(words) != 2
                or not words[1]
                or words[1].startswith("-")
            ):
                return None
            cwd = words[1]
        elif stages is None:
            stages = piped
        else:
            return None
    return None if stages is None else (cwd, stages)


def _render_pipeline(stages: list[str], cwd: str | None) -> str | None:
    limit = _LIMIT.match(stages[-1].strip()) if len(stages) > 1 else None
    if limit is not None:
        stages = stages[:-1]
    calls = []
    for index, stage in enumerate(stages):
        words, env = _stage(stage)
        inner = shell_script(words)
        if inner is not None:  # a shell inside the line: read what it runs
            return (
                translate(inner)
                if len(stages) == 1 and limit is None and not env and cwd is None
                else None
            )
        call_text = call(words, cwd, env)
        calls.append(
            call_text if index == 0 else ".pipe" + call_text.removeprefix("run")
        )
    read = (
        "tail()"
        if limit is None
        else f"{limit.group(1)}(lines={limit.group(2) or limit.group(3) or 10})"
    )
    return f"job = {''.join(calls)}\nawait job\njob.{read}"


def _translate_pipeline(script: str, plain: str) -> str | None:
    parsed = _parse_pipeline(script, plain)
    if parsed is None:
        return None
    cwd, stages = parsed
    return _render_pipeline(stages, cwd)


def translate(script: str) -> str | None:
    """The run() code a simple shell line means, or None when it does more than
    start programs: `cd cli && go test ./... | tail -5` is
    `job = run('go', 'test', './...', cwd='cli')`, `await job`, then
    `job.tail(lines=5)`, and each other `|` is a .pipe(...)."""
    plain = _unquoted(script)
    if "2>&1" in plain:
        if "|" in plain:
            return None  # a shell pipes the merged stream; .pipe() carries stdout only
        # the job's output joins stderr to stdout anyway
        for match in re.finditer(r"2>&1", plain):
            script = script[: match.start()] + "    " + script[match.end() :]
        plain = plain.replace("2>&1", "    ")
    if (
        re.search(r"[$`*?<>(){}&]|(?:^|\s)~", plain.replace("&&", "  "))
        or "||" in plain
    ):
        return None
    try:
        return _translate_pipeline(script, plain)
    except ValueError:
        return None


def refusal(
    what: str,
    script: str | None = None,
    argv: Sequence[str] | None = None,
    cwd: str | None = None,
) -> Refused:
    """Why `what` is refused, with the run() call it means when there is one."""
    suggestion = (
        translate(script)
        if script is not None
        else (f"job = await {call(argv, cwd)}\njob.tail()" if argv else None)
    )
    if suggestion:
        return Refused(
            f"use run() instead of {what}:\n"
            + "".join(f"    {line}\n" for line in suggestion.splitlines())
        )
    return Refused(
        f"use run(program, *args, cwd=, env=) instead of {what}; "
        "pipe with .pipe(), preview with .tail()/.head()."
    )
