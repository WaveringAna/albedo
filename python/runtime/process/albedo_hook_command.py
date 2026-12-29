"""Runs the Claude Code command hooks hooks.json configures for one event
and prints their merged verdict as one JSON line (robot-docs/hooks.md). The
hooks extension starts one per event, with the request on stdin."""

import json
from pathlib import Path
from typing import TypedDict, Unpack
lazy import re
lazy import subprocess
lazy import tempfile
lazy from concurrent.futures import ThreadPoolExecutor

from albedo_helper_lifetime import Commands, read_request

CONTEXT_LIMIT = 10_000
OUTPUT_LIMIT = 1 << 20
# The extension reads at most 16 MiB of this helper's output and fails closed
# past it, so the printed verdict stays well under that.
VERDICT_LIMIT = 8 << 20
# Room kept for the note that says what was dropped.
DROPPED_NOTE_ROOM = 256


class VerdictFields(TypedDict, total=False, closed=True):
    block: str | None
    halt: str | None
    arguments: str | None
    context: list[str]
    notes: list[str]


class Verdict(TypedDict, closed=True):
    block: str | None
    halt: str | None
    arguments: str | None
    context: list[str]
    notes: list[str]


def verdict(**fields: Unpack[VerdictFields]) -> Verdict:
    result: Verdict = {
        "block": None,
        "halt": None,
        "arguments": None,
        "context": [],
        "notes": [],
    }
    result.update(fields)
    return result


def merge(into: Verdict, extra: Verdict) -> None:
    for key in ("block", "halt", "arguments"):
        if into[key] is None:
            into[key] = extra[key]
    for key in ("context", "notes"):
        into[key] += extra[key]


def bounded(result: Verdict, limit: int = VERDICT_LIMIT) -> Verdict:
    """`result` if its JSON fits `limit` bytes. Otherwise the decision fields
    (block, halt, arguments) are kept whole and context, then notes, are kept
    in order while they fit, with a note saying how many entries were
    dropped. When the decision fields alone do not fit, the verdict halts the
    turn: dropping any of them could drop a denial."""
    if len(json.dumps(result)) <= limit:
        return result
    kept = verdict(
        block=result["block"], halt=result["halt"], arguments=result["arguments"]
    )
    size = len(json.dumps(kept)) + DROPPED_NOTE_ROOM
    if size > limit:
        return verdict(halt=f"the hooks' verdict exceeds {limit} bytes")
    dropped = 0
    for key in ("context", "notes"):
        for item in result[key]:
            # The item and, after the list's first, the ", " json.dumps puts
            # before it; ASCII-only JSON, so characters are bytes.
            cost = len(json.dumps(item)) + (len(", ") if kept[key] else 0)
            if size + cost <= limit:
                kept[key].append(item)
                size += cost
            else:
                dropped += 1
    kept["notes"].append(
        f"{dropped} hook outputs were dropped to keep the verdict within {limit} bytes"
    )
    return kept


def matches(matcher: str, subject: str) -> bool:
    return matcher in ("", "*") or re.search(matcher, subject) is not None


def execute(
    commands: Commands, command: str, payload: dict[str, object], timeout: float
) -> tuple[int, str, str]:
    """One command in its own process group, the payload on stdin; output
    goes to files, so a backgrounded child holding a pipe cannot hang us."""
    raw_cwd = payload["cwd"]
    cwd = raw_cwd if isinstance(raw_cwd, str) and Path(raw_cwd).is_dir() else None
    with (
        tempfile.TemporaryFile() as stdin,
        tempfile.TemporaryFile() as out,
        tempfile.TemporaryFile() as err,
    ):
        stdin.write(json.dumps(payload).encode())
        stdin.seek(0)
        process = commands.start(
            command,
            cwd=cwd,
            stdin=stdin,
            stdout=out,
            stderr=err,
        )
        try:
            commands.wait(process, timeout)
        except subprocess.TimeoutExpired:
            raise TimeoutError(f"timed out after {timeout:g}s") from None
        finally:
            commands.finish(process)
        out.seek(0)
        err.seek(0)
        text = [f.read(OUTPUT_LIMIT).decode(errors="replace") for f in (out, err)]
        return process.returncode, text[0], text[1]


def _evaluate_hook(
    commands: Commands,
    event: str,
    definition: dict[str, object],
    payload: dict[str, object],
) -> Verdict:
    command, timeout = definition.get("command"), definition.get("timeout", 600)
    if definition.get("type") != "command" or not isinstance(command, str):
        raise ValueError("only command hooks are supported")
    if (
        not isinstance(timeout, int | float)
        or isinstance(timeout, bool)
        or not 0 < timeout < float("inf")
    ):
        raise ValueError("timeout must be a positive number of seconds")
    # A compaction waits on its hooks, so they get at most 10 seconds.
    if event in ("PreCompact", "PostCompact"):
        timeout = min(timeout, 10)
    status, stdout, stderr = execute(commands, command, payload, timeout)
    if status == 2:
        return verdict(block=stderr.strip() or "blocked by a hook")
    if status != 0:
        raise ValueError(f"exited {status}: {stderr.strip()}")
    if not stdout.strip():
        return verdict()
    try:
        output = json.loads(stdout)
    except ValueError:
        if event != "UserPromptSubmit":
            raise ValueError("invalid hook JSON") from None
        output = {"hookSpecificOutput": {"additionalContext": stdout.strip()}}
    return answer(event, output)


def judge(
    commands: Commands, definition: dict[str, object], payload: dict[str, object]
) -> Verdict:
    """What one command said, in the shape the hooks extension decodes. A
    command that fails or answers nonsense fails open with a note."""
    event = str(payload["hook_event_name"])
    try:
        return _evaluate_hook(commands, event, definition, payload)
    except Exception as error:  # noqa: BLE001 -- failed hook command fails open with a note
        return verdict(
            notes=[f"{event} hook {definition.get('command')!r} failed open: {error}"]
        )


# The reason for a refusal whose hook gave none. Nothing here can prompt for
# approval, so an ask is refused too.
REFUSED = {
    "deny": "denied",
    "ask": "needs approval, and albedo has no approval prompt",
}


def answer(event: str, output: object) -> Verdict:
    if not isinstance(output, dict):
        raise TypeError("hook output must be a JSON object")
    specific = output.get("hookSpecificOutput") or {}
    result = verdict()
    if output.get("continue") is False:
        result["halt"] = str(output.get("stopReason") or "stopped by a hook")
    if output.get("decision") == "block":
        result["block"] = str(output.get("reason") or "blocked by a hook")
    if (decision := specific.get("permissionDecision")) in ("deny", "ask"):
        result["block"] = str(
            specific.get("permissionDecisionReason") or REFUSED[decision]
        )
    if isinstance(specific.get("updatedInput"), dict):
        result["arguments"] = json.dumps(specific["updatedInput"])
    if context := str(specific.get("additionalContext") or ""):
        if len(context) > CONTEXT_LIMIT:
            context = context[: CONTEXT_LIMIT - 12] + "\n[truncated]"
        result["context"] = [f"[{event} hook] {context}"]
    if output.get("systemMessage"):
        result["notes"] = [str(output["systemMessage"])]
    return result


# The extension refuses a larger file before starting this helper; this bounds
# a file that grew after its check.
CONFIG_LIMIT = 1_048_576


def read_config(path: Path) -> str:
    """The config as text. `json.loads` would detect UTF-16 and UTF-32 in
    bytes and strip a byte-order mark, so the bytes are decoded strictly as
    UTF-8 first: the extension reads the same file as UTF-8 JSON, and a
    `str` starting with a byte-order mark is refused by `json.loads`."""
    with path.open("rb") as file:
        data = file.read(CONFIG_LIMIT + 1)
    if len(data) > CONFIG_LIMIT:
        raise ValueError(f"exceeds {CONFIG_LIMIT} bytes")
    return data.decode("utf-8")


def main() -> None:
    request = json.loads(read_request())
    commands = Commands()
    event, payload = request["event"], request["input"]
    result = verdict()
    try:
        config = json.loads(read_config(Path(request["config"])))
        definitions = [
            definition
            for group in config["hooks"].get(event, [])
            if matches(group.get("matcher", ""), request["subject"])
            for definition in group["hooks"]
        ]
    except Exception as error:  # noqa: BLE001 -- malformed hook config fails open with a note
        result["notes"].append(f"{request['config']} failed open: {error!r}")
        definitions = []
    with ThreadPoolExecutor(max_workers=8) as pool:
        for extra in pool.map(lambda item: judge(commands, item, payload), definitions):
            merge(result, extra)
    # These blocks reach the model as input of their own, not as a refusal.
    if result["block"] is not None and event in ("PostToolUse", "Stop"):
        result["block"] = f"[{event} hook] {result['block']}"
    print(json.dumps(bounded(result)))


if __name__ == "__main__":
    main()
