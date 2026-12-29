"""The command hook runner over generated hooks.json files (robot-docs/hooks.md).

The defects: a group run for a subject its matcher does not match, a later
block, halt or argument replacement winning over an earlier one, a hook that
asks for approval letting the call run, context or notes lost or reordered, a
command that crashes, prints nonsense or outlives its timeout failing closed
instead of open with a note, plain output from a prompt hook not taken as
context, a block from a PostToolUse or Stop hook not marked as that hook's
input, a verdict past its byte budget printed whole or with a decision field
dropped, and a hooks.json at its 1 MiB bound refused or one past it read. The
runner is its own process with the request on stdin, as the hooks extension
starts it, so the test starts it the same way; a daemon adds nothing.
"""

import json
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from hypothesis import given, settings
from hypothesis import strategies as st

import hypothesis_profiles
import subproc
from albedo_hook_command import VERDICT_LIMIT, bounded, verdict

ROOT = Path(__file__).resolve().parents[3]

RUNNER = ROOT / "python" / "runtime/process/albedo_hook_command.py"
EVENTS = ["PreToolUse", "PostToolUse", "UserPromptSubmit", "Stop"]


@dataclass(frozen=True)
class Hook:
    """A command and what the documented rules make of it."""

    kind: str
    n: int

    @property
    def command(self) -> str:
        return {
            "pass": "exit 0",
            "block": f"echo NO{self.n} >&2; exit 2",
            "crash": f"echo CRASH{self.n} >&2; exit 1",
            "invalid": "echo '{invalid'",
            "plain": f"echo PLAIN{self.n}",
            "context": (
                """echo '{"hookSpecificOutput":"""
                f"""{{"additionalContext":"C{self.n}"}}}}'"""
            ),
            "rewrite": (
                """echo '{"hookSpecificOutput":"""
                f"""{{"updatedInput":{{"k":{self.n}}}}}}}'"""
            ),
            "deny": (
                """echo '{"hookSpecificOutput":{"permissionDecision":"deny","""
                f""""permissionDecisionReason":"D{self.n}"}}}}'"""
            ),
            "ask": (
                """echo '{"hookSpecificOutput":{"permissionDecision":"ask","""
                f""""permissionDecisionReason":"A{self.n}"}}}}'"""
            ),
            "halt": f"""echo '{{"continue":false,"stopReason":"S{self.n}"}}'""",
            "message": f"""echo '{{"systemMessage":"M{self.n}"}}'""",
            "slow": "sleep 5",
        }[self.kind]

    @property
    def timeout(self) -> float:
        return 0.3 if self.kind == "slow" else 10

    def expected(self, event: str) -> dict[str, Any]:
        """The verdict this one hook gives for `event`."""

        def failed(why: str) -> dict[str, Any]:
            return {"notes": [f"{event} hook {self.command!r} failed open: {why}"]}

        def context(text: str) -> dict[str, Any]:
            return {"context": [f"[{event} hook] {text}"]}

        prompt = event == "UserPromptSubmit"
        return {
            "pass": {},
            "block": {"block": f"NO{self.n}"},
            "crash": failed(f"exited 1: CRASH{self.n}"),
            "invalid": context("{invalid") if prompt else failed("invalid hook JSON"),
            "plain": context(f"PLAIN{self.n}")
            if prompt
            else failed("invalid hook JSON"),
            "context": context(f"C{self.n}"),
            "rewrite": {"arguments": json.dumps({"k": self.n})},
            "deny": {"block": f"D{self.n}"},
            "ask": {"block": f"A{self.n}"},
            "halt": {"halt": f"S{self.n}"},
            "message": {"notes": [f"M{self.n}"]},
            "slow": failed("timed out after 0.3s"),
        }[self.kind]


MATCHERS = ["", "*", "^python$", "^Bash$", "Bas"]

groups = st.lists(
    st.tuples(
        st.sampled_from(MATCHERS),
        st.lists(
            st.builds(
                Hook,
                st.sampled_from(
                    [
                        "pass",
                        "block",
                        "crash",
                        "invalid",
                        "plain",
                        "context",
                        "rewrite",
                        "deny",
                        "ask",
                        "halt",
                        "message",
                        "slow",
                    ]
                ),
                st.integers(0, 9),
            ),
            min_size=1,
            max_size=3,
        ),
    ),
    max_size=3,
)


def run(config: object, event: str, subject: str, cwd: str) -> dict[str, Any]:
    return run_bytes(json.dumps(config).encode(), event, subject, cwd)


def run_bytes(config: bytes, event: str, subject: str, cwd: str) -> dict[str, Any]:
    return json.loads(run_line(config, event, subject, cwd))


def run_line(config: bytes, event: str, subject: str, cwd: str) -> bytes:
    """The runner's output line for `config`."""
    with tempfile.NamedTemporaryFile("wb", suffix=".json", delete=False) as file:
        file.write(config)
    request = {
        "event": event,
        "subject": subject,
        "config": file.name,
        "input": {"hook_event_name": event, "cwd": cwd, "session_id": "s"},
    }
    try:
        process = subproc.popen(
            [sys.executable, str(RUNNER)],
            cwd=ROOT / "python",
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
        )
        assert process.stdin is not None and process.stdout is not None
        # The runner reads one line, then treats the end of stdin as a cancel.
        process.stdin.write(json.dumps(request).encode() + b"\n")
        process.stdin.flush()
        line = process.stdout.readline()
        process.stdin.close()
        process.stdout.close()
        process.wait(timeout=30)
        return line
    finally:
        Path(file.name).unlink()


def _merge_hook_expected(expected: dict[str, Any], hook: Hook, event: str) -> None:
    for key, value in hook.expected(event).items():
        if isinstance(value, list):
            expected[key] += value
        elif expected[key] is None:
            expected[key] = value


def _expected_merged_verdict(
    groups: list[tuple[str, list[Hook]]], event: str, subject: str
) -> dict[str, Any]:
    expected: dict[str, Any] = {
        "block": None,
        "halt": None,
        "arguments": None,
        "context": [],
        "notes": [],
    }
    for matcher, hooks in groups:
        if matcher not in ("", "*") and not re.search(matcher, subject):
            continue
        for hook in hooks:
            _merge_hook_expected(expected, hook, event)
    if expected["block"] is not None and event in ("PostToolUse", "Stop"):
        expected["block"] = f"[{event} hook] {expected['block']}"
    return expected


@settings(max_examples=hypothesis_profiles.cases(40))
@given(groups, st.sampled_from(EVENTS), st.sampled_from(["python", "Bash"]))
def test_matching_hooks_merge_in_order_and_fail_open(
    groups: list[tuple[str, list[Hook]]], event: str, subject: str
) -> None:
    config = {
        "hooks": {
            event: [
                {
                    "matcher": matcher,
                    "hooks": [
                        {
                            "type": "command",
                            "command": hook.command,
                            "timeout": hook.timeout,
                        }
                        for hook in hooks
                    ],
                }
                for matcher, hooks in groups
            ]
        }
    }
    expected = _expected_merged_verdict(groups, event, subject)
    with tempfile.TemporaryDirectory() as cwd:
        assert run(config, event, subject, cwd) == expected


def test_an_ask_without_a_reason_blocks() -> None:
    # A regression: an ask merged as an empty verdict, so the call ran.
    command = """echo '{"hookSpecificOutput":{"permissionDecision":"ask"}}'"""
    config = {
        "hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": command}]}]}
    }
    with tempfile.TemporaryDirectory() as cwd:
        verdict = run(config, "PreToolUse", "Bash", cwd)
    assert verdict["block"] == "needs approval, and albedo has no approval prompt"


def test_a_config_without_hooks_fails_open() -> None:
    with tempfile.TemporaryDirectory() as cwd:
        verdict = run([], "Stop", "", cwd)
    assert verdict["block"] is None
    assert len(verdict["notes"]) == 1
    assert "failed open" in verdict["notes"][0]


@settings(max_examples=hypothesis_profiles.cases(10))
@given(st.sampled_from(["utf-16", "utf-16-le", "utf-16-be", "utf-32", "utf-8-sig"]))
def test_a_config_that_is_not_plain_utf8_fails_open(encoding: str) -> None:
    # Valid JSON in another encoding, or behind a byte-order mark, that
    # would block if it were read. The runner reads the file as bounded
    # bytes; handing those to `json.loads` would detect UTF-16 and UTF-32
    # and strip the mark.
    config = {
        "hooks": {
            "Stop": [{"hooks": [{"type": "command", "command": "echo NO >&2; exit 2"}]}]
        }
    }
    with tempfile.TemporaryDirectory() as cwd:
        verdict = run_bytes(json.dumps(config).encode(encoding), "Stop", "", cwd)
    assert verdict["block"] is None
    assert len(verdict["notes"]) == 1
    assert "failed open" in verdict["notes"][0]


@settings(max_examples=hypothesis_profiles.cases(200))
@given(
    st.one_of(st.none(), st.text(max_size=300)),
    st.one_of(st.none(), st.text(max_size=300)),
    st.one_of(st.none(), st.text(max_size=300)),
    st.lists(st.text(max_size=200), max_size=12),
    st.lists(st.text(max_size=200), max_size=12),
    st.integers(300, 4000),
)
def test_a_verdict_keeps_its_decisions_within_its_budget(
    block: str | None,
    halt: str | None,
    arguments: str | None,
    context: list[str],
    notes: list[str],
    limit: int,
) -> None:
    whole = verdict(
        block=block, halt=halt, arguments=arguments, context=context, notes=notes
    )
    out = bounded(whole, limit)
    assert len(json.dumps(out)) <= limit
    if len(json.dumps(whole)) <= limit:
        assert out == whole
        return
    decisions = verdict(block=block, halt=halt, arguments=arguments)
    if len(json.dumps(decisions)) + 256 <= limit:
        assert (out["block"], out["halt"], out["arguments"]) == (block, halt, arguments)
        assert is_subsequence(out["context"], context)
        assert is_subsequence(out["notes"][:-1], notes)
    else:
        assert out["halt"] is not None
        assert out["block"] is None


@settings(max_examples=hypothesis_profiles.cases(100))
@given(
    st.lists(st.text(max_size=6), max_size=6),
    st.lists(st.text(max_size=6), max_size=6),
    st.integers(0, 150),
    st.integers(0, 2000),
)
def test_a_verdict_of_many_entries_stays_within_its_budget(
    context: list[str], notes: list[str], repeats: int, over: int
) -> None:
    # Hundreds of small entries, each budgeted with the ", " before it, at
    # a limit from the whole verdict's own size down to 2000 bytes under.
    whole = verdict(context=context * repeats, notes=notes * repeats)
    limit = max(300, len(json.dumps(whole)) - over)
    out = bounded(whole, limit)
    assert len(json.dumps(out)) <= limit
    if over == 0:
        assert out == whole


def test_five_thousand_empty_notes_stay_within_their_budget() -> None:
    # A regression: budgeting one byte per ", " printed 1,034 bytes here.
    out = bounded(verdict(notes=[""] * 5000), 1000)
    assert len(json.dumps(out)) <= 1000


def test_a_block_survives_notes_past_the_budget() -> None:
    # Nine hooks each print a 1 MiB message beside one that blocks.
    big = (
        f"{sys.executable} -c "
        '"import json; print(json.dumps({\\"systemMessage\\": \\"x\\" * 1000000}))"'
    )
    hooks = [{"type": "command", "command": big} for _ in range(9)]
    hooks.append({"type": "command", "command": "echo NO >&2; exit 2"})
    config = {"hooks": {"PreToolUse": [{"hooks": hooks}]}}
    with tempfile.TemporaryDirectory() as cwd:
        line = run_line(json.dumps(config).encode(), "PreToolUse", "x", cwd)
    assert len(line) <= VERDICT_LIMIT + 1
    assert json.loads(line)["block"] == "NO"


@settings(max_examples=hypothesis_profiles.cases(4))
@given(st.sampled_from([0, 1]))
def test_a_config_is_read_up_to_its_bound(over: int) -> None:
    config = {
        "hooks": {
            "Stop": [{"hooks": [{"type": "command", "command": "echo NO >&2; exit 2"}]}]
        }
    }
    text = json.dumps(config).encode()
    padded = text + b" " * (1_048_576 + over - len(text))
    with tempfile.TemporaryDirectory() as cwd:
        verdict_ = run_bytes(padded, "Stop", "", cwd)
    if over:
        assert verdict_["block"] is None
        assert len(verdict_["notes"]) == 1
    else:
        assert verdict_["block"] == "[Stop hook] NO"


def is_subsequence(part: list[str], whole: list[str]) -> bool:
    items = iter(whole)
    return all(any(item == candidate for candidate in items) for item in part)
