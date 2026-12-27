"""A family of child agents through the real daemon and their own kernels.

Each child boots a Python kernel process and answers its parent with
`mail.submit` through the kernel binding; the parent closes one through the
`agents` binding, which must stop that child's kernel and the background job
it started. Only the assembled daemon has the kernel processes, so the
family rules themselves are checked in process
(apps/albedo/test/albedo/session/agents/family_model_test.gleam,
agents_control_test.gleam, agents_verifier_test.gleam, mail_wake_test.gleam).
"""

import json
import os
import re
from collections.abc import Callable
from typing import Any

import wait
from harness import (
    Albedo,
    Provider,
    Reply,
    alive,
    latest_user,
    operation_id,
    python,
    text,
    wait_until,
)

HEAVY = os.environ.get("ALBEDO_E2E_HEAVY") == "1"
ROOTS = 4 if HEAVY else 2
CHILDREN = 12 if HEAVY else 4
HOLDER = "count and hold a job"
CLOSE = "close the holder"


def mail_senders(app: Albedo, roots: list[str]) -> list[list[str]]:
    answers = []
    for root in roots:
        with app.api(f"/sessions/{root}/history?limit=200") as response:
            items = json.load(response)["items"]
        answers.append(
            [
                item["mail"]["sender_session_id"]
                for item in items
                if item["kind"] == "user"
                and (item.get("mail") or {}).get("kind") == "message"
                and item["content"][0]["text"] == "done"
            ]
        )
    return answers


def _script_for(holder: list[str], request: dict[str, Any]) -> Reply:
    last = request["messages"][-1]
    user = latest_user(request)
    if last.get("role") == "user" and 'kind="task"' in user:
        if HOLDER in user:
            return python(
                "import os\n"
                "job = run('sleep', '300')\n"
                "process = await job.spawning\n"
                "await mail.submit('parent', 'done')\n"
                "print('held', os.getpid(), process.pid)"
            )
        return python("await mail.submit('parent', 'done')\nprint('cell ran')")
    if last.get("role") == "user" and user == CLOSE:
        return python(
            f"child = await agents.get({holder[0]!r})\n"
            "print('closed', await child.close(), await child.close())"
        )
    return text("done")


def _spawn_children(
    app: Albedo, roots: list[str], holder: list[str]
) -> tuple[list[str], dict[str, list[str]]]:
    children: list[str] = []
    children_by_root: dict[str, list[str]] = {root: [] for root in roots}
    for root in roots:
        for number in range(CHILDREN):
            child = operation_id()
            task = f"count to {number}"
            if not holder:
                holder.append(child)
                task = HOLDER
            with app.api(
                f"/sessions/{child}",
                {
                    "kind": "child",
                    "parent_id": root,
                    "address": f"sp-{number}",
                    "name": f"sp-{number}",
                    "initial_input_id": operation_id(),
                    "task": task,
                },
                method="PUT",
                headers={"If-None-Match": "*"},
            ) as response:
                assert json.load(response)["id"] == child
            children.append(child)
            children_by_root[root].append(child)
    return children, children_by_root


def _wait_for_child_answers(
    app: Albedo,
    roots: list[str],
    children: list[str],
    children_by_root: dict[str, list[str]],
    stopwatch: Callable[[], wait.Stopwatch] = wait.Stopwatch,
) -> float:
    slowest = 0.0

    def ready() -> bool:
        nonlocal slowest
        answers = mail_senders(app, roots)
        timed = stopwatch()
        for root in roots:
            with app.api(f"/sessions?family_id={root}") as response:
                assert len(json.load(response)["items"]) == CHILDREN + 1
        for child in children[::6]:
            with app.api(f"/sessions/{child}?tail=0") as response:
                json.load(response)
        slowest = max(slowest, timed.elapsed())
        return all(
            set(senders) == set(children_by_root[root])
            for root, senders in zip(roots, answers, strict=True)
        )

    wait.poll_until(ready, 300, interval=0.5)
    return slowest


def test_children_boot_answer_and_close_with_their_kernels() -> None:
    holder: list[str] = []
    with (
        Provider(lambda request: _script_for(holder, request)) as provider,
        Albedo(provider) as app,
    ):
        roots = [app.session() for _ in range(ROOTS)]
        boot_deadline = wait.Deadline(30)
        children, children_by_root = _spawn_children(app, roots, holder)
        assert boot_deadline.remaining(), "spawn must not await kernel boot"
        slowest = _wait_for_child_answers(app, roots, children, children_by_root)
        for session in children + roots:
            app.idle(session)
        for root, senders in zip(roots, mail_senders(app, roots), strict=True):
            assert sorted(senders) == sorted(children_by_root[root]), root
        assert slowest < 5, "status and tree calls must stay responsive"
        # Fast kernels can finish before the first status poll. Their
        # completed Python outputs prove every child actually booted.
        outputs = [
            record["request"]["messages"][-1].get("content", "")
            for record in provider.requests
            if record["request"]["messages"][-1].get("role") == "tool"
        ]
        assert sum("cell ran" in output for output in outputs) == ROOTS * CHILDREN - 1
        held = next(
            re.search(r"held (\d+) (\d+)", output)
            for output in outputs
            if "held " in output
        )
        assert held is not None
        pids = [int(held.group(1)), int(held.group(2))]
        assert all(alive(pid) for pid in pids), pids

        # Closing a child through the parent's agents binding stops its
        # kernel and the job it started, and a second close is a no-op.
        app.prompt(roots[0], CLOSE).close()
        app.idle(roots[0])
        assert "closed True True" in json.dumps(
            provider.requests[-1]["request"]["messages"]
        )
        wait_until(
            lambda: not [pid for pid in pids if alive(pid)],
            10,
            "a closed child's kernel or job outlived the close",
        )
        with app.api(f"/sessions/{holder[0]}?tail=0") as response:
            assert json.load(response)["closed"]
        with app.api("/server") as response:
            assert json.load(response)["state"] == "ready"
