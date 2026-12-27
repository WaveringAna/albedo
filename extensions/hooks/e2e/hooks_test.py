"""Command hooks from hooks.json through the assembled daemon.

The defect class: the hooks extension's helper process never asked, the
event it is given mapped wrongly (tool names, payload fields), or a verdict
lost on the way back across the kernel for calls made inside a cell. The
helper is a Python process the daemon starts per hook event and the gated
calls run in the real kernel, so only the assembled system shows them. The
loop's handling of verdicts is tested in
apps/albedo/test/albedo/agent/model_loop/hook_verdicts_test.gleam, the command
runner in test/harness/plugins/hook_command_test.py, and verdict merging in
packages/albedo_sdk/test/albedo_sdk/api/hook_test.gleam. Compaction hooks are
here for the same reason: the helper is asked mid-fold, a session's own
Python hook crosses the kernel, the extension's table and a kernel restart,
its question goes to the model over the session's request, and the answers
must reach the summaries and notes rewrites and never the transcript. A
session hook on a cell's own write runs while that cell holds the kernel,
which only a real kernel and daemon show. How the kernel runs session hooks
is tested in test/harness/plugins/session_hooks_test.py. The test owns the global
hooks.json."""

import json
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    conversation,
    python,
    text,
)


def configure(app: Albedo, *definitions: tuple[str, str, str, int]) -> None:
    hooks = {}
    for n, (event, matcher, body, timeout) in enumerate(definitions):
        script = app.workspace / f"hook-{n}.sh"
        script.write_text(body)
        command = {"type": "command", "command": f"sh {script}", "timeout": timeout}
        hooks.setdefault(event, []).append({"matcher": matcher, "hooks": [command]})
    (app.home / "hooks.json").write_text(json.dumps({"hooks": hooks}))


def enable(app: Albedo) -> None:
    with app.api("/settings/extensions") as response:
        validator = response.getheader("ETag")
        response.read()
    app.api(
        "/settings/extensions",
        {"defaults": {"hooks": True}},
        method="PATCH",
        headers={"If-Match": validator},
    ).close()


def turn(
    app: Albedo,
    provider: Provider,
    sid: str,
    prompt: str,
    *,
    timeout: float = 30,
) -> list[dict[str, Any]]:
    before = len(provider.requests)
    app.prompt(sid, prompt).close()
    app.idle(sid, timeout=timeout)
    return [r["request"] for r in provider.requests[before:]]


def test_inner_calls_are_gated_and_rewritten() -> None:
    replies: list[Reply] = []
    with (
        Provider(lambda _: replies.pop(0) if replies else text("done")) as provider,
        Albedo(provider, protocol="responses") as app,
    ):
        enable(app)
        sid = app.session()
        configure(
            app,
            ("UserPromptSubmit", "", "cat > prompt-input", 5),
            ("PreToolUse", "^Bash$", "grep -q forbidden && exit 2; exit 0", 5),
            (
                "PreToolUse",
                "^Write$",
                (
                    """echo '{"hookSpecificOutput":{"updatedInput":"""
                    """{"file_path":"rewritten","content":"safe"}}}'"""
                ),
                5,
            ),
            (
                "PostToolUse",
                "^Bash$",
                """echo '{"hookSpecificOutput":{"additionalContext":"POST_BASH"}}'""",
                5,
            ),
        )
        replies[:] = [
            python(
                "try:\n    run('touch', 'forbidden')\n"
                "except PermissionError as e:\n    print('REFUSED', e)\n"
                "files.write('original', 'oops')\n"
                "job = run('true'); await job; print(job.tail())"
            ),
            text("done"),
        ]
        requests = turn(app, provider, sid, "actual prompt")
        payload = json.loads((app.workspace / "prompt-input").read_text())
        assert payload["hook_event_name"] == "UserPromptSubmit"
        assert payload["prompt"] == "actual prompt"
        assert payload["session_id"] == sid
        assert payload["cwd"] == str(app.workspace)
        assert not (app.workspace / "forbidden").exists()
        assert not (app.workspace / "original").exists()
        assert (app.workspace / "rewritten").read_text() == "safe"
        result = json.dumps(conversation(requests[-1]))
        assert "REFUSED" in result
        assert "POST_BASH" in result


def test_session_hooks_gate_a_cells_write_and_see_the_prompt() -> None:
    replies: list[Reply] = []
    with (
        Provider(lambda _: replies.pop(0) if replies else text("done")) as provider,
        Albedo(provider, protocol="responses") as app,
    ):
        enable(app)
        sid = app.session()
        replies[:] = [
            python(
                "def no_secrets(event):\n"
                "    if 'SECRET' in event.tool_input.content:\n"
                "        return {'block': 'no secrets on disk'}\n"
                "def remind(event):\n"
                "    return 'REMEMBER_THE_PLAN for ' + event.prompt\n"
                "await hooks.set(\n"
                "    'guard', 'PreToolUse', no_secrets, matcher='^Write$'\n"
                ")\n"
                "await hooks.set('remind', 'UserPromptSubmit', remind)"
            ),
            text("done"),
        ]
        turn(app, provider, sid, "set them")
        replies[:] = [
            python(
                "try:\n    files.write('leak', 'SECRET')\n"
                "except PermissionError as e:\n    print('REFUSED', e)\n"
                "files.write('fine', 'ok')"
            ),
            text("done"),
        ]
        # The guard runs while the cell waits on its write; a hook the daemon
        # reached through the kernel's busy loop would stall until its 30s wait.
        requests = turn(app, provider, sid, "write them", timeout=20)
        assert not (app.workspace / "leak").exists()
        assert (app.workspace / "fine").read_text() == "ok"
        assert "REMEMBER_THE_PLAN for write them" in json.dumps(
            conversation(requests[0])
        )
        assert "REFUSED blocked by a hook: no secrets on disk" in json.dumps(
            conversation(requests[-1])
        )


# The cell that sets the session's fold hook; it reads the workspace and asks
# the model, and uses only builtins, so a restarted kernel can rebuild it.
FOLD_HOOK = (
    "async def before_fold(event):\n"
    "    focus = open(event.cwd + '/focus').read().strip()\n"
    "    reply = await event.ask(\n"
    "        f'WHAT_SHOULD_THE_FOLD_KEEP via {event.strategy} ({event.trigger})'\n"
    "    )\n"
    "    return focus + ' ' + reply\n"
    "print(await hooks.set('before-fold', 'PreCompact', before_fold, "
    "matcher='^manual$'))"
)

# What a notes layer's rewrite asks, as opposed to a strategy's summary.
NOTES = ("keeping notes for yourself", "Rewrite your compaction notes now")


def test_compaction_hooks_steer_the_fold_and_hear_its_outcome() -> None:
    replies: list[Reply] = []

    def answer(request: dict[str, Any]) -> Reply:
        asked = json.dumps(request)
        # The question itself, not the cell that set it.
        if "(manual)</system-note>" in asked:
            return text("KEEP_THE_PLAN")
        return replies.pop(0) if replies else text("done")

    with (
        Provider(answer) as provider,
        Albedo(provider, protocol="responses") as app,
    ):
        enable(app)
        sid = app.session()
        context = """'{"hookSpecificOutput":{"additionalContext":"FOLD_THIS_FACT"}}'"""
        configure(
            app,
            ("PreCompact", "^manual$", f"cat > pre-compact; echo {context}", 5),
            ("PostCompact", "^manual$", "cat > post-compact", 5),
        )
        (app.workspace / "focus").write_text("SESSION_FOCUS")
        replies[:] = [python(FOLD_HOOK), text("done")]
        turn(app, provider, sid, "history 0")
        for index in range(1, 4):
            turn(app, provider, sid, f"history {index}")
        # The fold's kernel has only the hook's saved source to run.
        app.api(f"/sessions/{sid}/kernel/restart", {}, method="POST").close()

        def fold(strategy: str) -> list[dict[str, Any]]:
            before = len(provider.requests)
            result = app.compact(sid, {"strategy": strategy})
            assert result["state"] == "compacted", result
            app.idle(sid)
            folding = [r["request"] for r in provider.requests[before:]]
            [question] = [
                r for r in folding if "(manual)</system-note>" in json.dumps(r)
            ]
            assert f"via {strategy} (manual)" in json.dumps(question)
            steered = [r for r in folding if "FOLD_THIS_FACT" in json.dumps(r)]
            for request in steered:
                assert "SESSION_FOCUS KEEP_THE_PLAN" in json.dumps(request)
            return steered

        rolled = fold("rolling")
        assert any(not any(n in json.dumps(r) for n in NOTES) for r in rolled)
        assert any(any(n in json.dumps(r) for n in NOTES) for r in rolled)
        # A forced snapcompact keeps a tail a tenth of the request's size, which
        # the session's prompt and tools alone would outgrow.
        for index in range(4, 10):
            turn(app, provider, sid, f"history {index} " + "filler " * 1500)
        snapped = fold("snapcompact")
        assert any(any(n in json.dumps(r) for n in NOTES) for r in snapped)
        kept = json.dumps(app.history(sid))
        for answer_text in ("FOLD_THIS_FACT", "KEEP_THE_PLAN", "SESSION_FOCUS"):
            assert answer_text not in kept
        payload = json.loads((app.workspace / "pre-compact").read_text())
        assert payload["hook_event_name"] == "PreCompact"
        assert payload["session_id"] == sid
        assert payload["strategy"] == "snapcompact"
        assert payload["trigger"] == "manual"
        outcome = json.loads((app.workspace / "post-compact").read_text())
        assert outcome["hook_event_name"] == "PostCompact"
        assert outcome["folds"] > 0
