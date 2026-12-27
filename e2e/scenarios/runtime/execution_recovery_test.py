"""A call a crash cut off is answered by the kernel that ran its cell: when the
cell ended while the daemon was down, the next turn sends the cell's own
result, not a stand-in.

A turn stopped before its first token, and a turn of more than a hundred tool
steps, are checked in process by
apps/albedo/test/albedo/session/turns/turn_lifecycle_test.gleam."""

import re
from collections.abc import Callable, Sequence
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    fresh_prompt,
    python,
    text,
    wait_until,
)

# Each "cut N" cell marks started-N, waits for go-N, then runs CELLS[N].
CELLS: dict[int, str] = {
    1: "print('ended while albedo was down')\n"
    "_ = pathlib.Path('ended-1').write_text('')",
}


def reply(request: dict[str, Any]) -> Reply:
    prompt = fresh_prompt(request)
    if not prompt:
        return text("done")
    if prompt.startswith("earlier"):
        return python(f"print({prompt!r})")
    if prompt.startswith("cut "):
        n = int(prompt[4:])
        gate = (
            f"while not pathlib.Path('go-{n}').exists():\n"
            "    await asyncio.sleep(0.02)\n"
        )
        return python(
            "import asyncio, pathlib\n"
            f"pathlib.Path('started-{n}').write_text('')\n" + gate + CELLS[n]
        )
    return text("after")


def recovered(
    app: Albedo,
    provider: Provider,
    session: str,
    n: int,
    prepare: Callable[[Albedo], Any] | None = None,
) -> list[str]:
    """The tool results the first turn after a crash sends, the crash
    cutting off cell `n`. `prepare` runs while no daemon is up."""
    app.prompt(session, f"cut {n}").close()
    wait_until((app.workspace / f"started-{n}").exists, 30, "the cell never started")
    app.restart(crash=True, prepare=prepare)
    start = len(provider.requests)
    app.prompt(session, "after").close()
    app.idle(session, timeout=60)
    return tool_results(provider.requests[start:])


def test_a_call_a_crash_cut_off_is_answered_by_the_kernel_that_ran_it() -> None:
    """A call a crash cut off is answered by the kernel that ran its cell,
    with its result when the cell ended while the daemon was down."""
    with Provider(reply) as provider, Albedo(provider) as app:
        session = app.session()
        for index in range(2):
            app.prompt(session, f"earlier {index}").close()
            app.idle(session)

        # The cell ended while the daemon was down: its result, after the
        # older turns, not the stand-in naming the cell.
        def end_while_down(app: Albedo) -> None:
            (app.workspace / "go-1").write_text("")
            wait_until((app.workspace / "ended-1").exists, 30, "the cell never ended")

        outputs = recovered(app, provider, session, 1, end_while_down)
        assert re.search(
            (
                r'^\{"status":"ok","duration":[0-9.]+,'
                r'"at":"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"\}\nended while '
                r"albedo was down\n$"
            ),
            outputs[-1],
        ), outputs


def tool_results(records: Sequence[dict[str, Any]]) -> list[str]:
    return [
        str(message.get("content"))
        for record in records
        for message in record["request"]["messages"]
        if message.get("role") == "tool"
    ]
