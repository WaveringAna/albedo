"""An idle kernel is released to disk and restored for the next turn.

The release ends the kernel process and the restore boots another from the
saved state, so only a real daemon with real kernels shows both. What a
snapshot keeps is the kernel's own and is checked with no daemon in
test/harness/kernel/kernel_snapshot_test.py; which saved files expire is
apps/albedo/test/albedo/lifecycle/expiry_test.gleam.

A lossless restore must also leave the provider request as it was: every
request carries the tools and system prompt, and if any of it came from the
live kernel, a release followed by a restore would change the bytes and the
provider would read no cache on every resumed turn.
"""

import json
from pathlib import Path
from typing import Any

import pytest

from harness import (
    Albedo,
    Provider,
    Reply,
    alive,
    before_note,
    latest_user,
    python,
    system_prompt,
    text,
    wait_until,
)
from wait import poll_until

# Short enough that the test waits seconds, long enough to outlast a turn.
IDLE_SECONDS = 2


def test_a_kernel_released_under_pressure_logs_the_budget() -> None:
    def script(request: dict[str, Any]) -> Reply:
        if request["input"][-1].get("role") == "user":
            return python("1")
        return text("ok")

    with (
        Provider(script) as provider,
        Albedo(
            provider,
            protocol="responses",
            prepare=lambda app: app.env.update(ALBEDO_KERNEL_BUDGET_MB="0"),
        ) as app,
    ):
        session = app.session()
        app.prompt(session, "run a cell").close()
        app.idle(session)
        log = app.home / "daemon.log"
        prefix = f"kernel: restart session={session} "
        wait_until(lambda: prefix in log.read_text(), 15, "kernel not released")
        line = next(line for line in log.read_text().splitlines() if prefix in line)
        assert " cause=budget " in line, line


@pytest.mark.parametrize("budget", [0, 1024])
def test_a_model_wait_releases_the_kernel_only_under_pressure(
    tmp_path: Path, budget: int
) -> None:
    kernel_pid = tmp_path / "kernel-pid"
    released: list[bool] = []

    def script(request: dict[str, Any]) -> Reply:
        if request["input"][-1].get("role") == "user":
            return python(
                "import os\nfrom pathlib import Path\n"
                f"Path({str(kernel_pid)!r}).write_text(str(os.getpid()))"
            )
        pid = int(kernel_pid.read_text())
        released.append(bool(poll_until(lambda: not alive(pid), 10)))
        return text("ok")

    with (
        Provider(script) as provider,
        Albedo(
            provider,
            protocol="responses",
            prepare=lambda app: app.env.update(ALBEDO_KERNEL_BUDGET_MB=str(budget)),
        ) as app,
    ):
        session = app.session()
        app.prompt(session, "run a cell").close()
        app.idle(session)
        assert released == [budget == 0]


def test_a_released_kernel_restores_its_state_and_the_request_extends(
    tmp_path: Path,
) -> None:
    kernel_pid = tmp_path / "kernel-pid"
    modules = str(tmp_path)
    (tmp_path / "reap_helper.py").write_text("VALUE = 'helper'\n")

    def script(request: dict[str, Any]) -> Reply:
        if request["input"][-1].get("role") == "user":
            prompt = before_note(latest_user(request))
            if prompt == "remember handles":
                return python(
                    "import sys, json, os\n"
                    "from pathlib import Path\n"
                    f"Path({str(kernel_pid)!r}).write_text(str(os.getpid()))\n"
                    f"sys.path.insert(0, {modules!r})\n"
                    "import reap_helper\n"
                    "codec = json\n"
                    "done = run('true')\n"
                    "await done"
                )
            if prompt == "recall handles":
                return python(
                    "print('handles', reap_helper.VALUE, codec.dumps([1]), "
                    "done.exit_code, done.command, type(done).__name__)"
                )
        return text("ok")

    with (
        Provider(script) as provider,
        Albedo(
            provider,
            protocol="responses",
            prepare=lambda app: app.env.update(
                ALBEDO_TEST_TIME_SCALE="100",
                ALBEDO_IDLE_SECONDS=str(IDLE_SECONDS),
            ),
        ) as app,
    ):
        session = app.session()
        app.prompt(session, "remember handles").close()
        app.idle(session)
        before = len(provider.requests)
        pid = int(kernel_pid.read_text())
        wait_until(lambda: not alive(pid), IDLE_SECONDS * 4, "idle kernel still alive")
        assert (app.home / "kernels" / f"{session}.state").exists()

        app.prompt(session, "recall handles").close()
        app.idle(session)
        requests = [item["request"] for item in provider.requests]
        # A lossless restore adds no note to the turn.
        assert latest_user(requests[before]) == "recall handles"
        outputs = [item.get("output", "") for item in requests[-1]["input"]]
        assert any("handles helper [1] 0 true Job" in output for output in outputs), (
            outputs
        )
        last_before, first_after = requests[before - 1], requests[before]
        assert first_after["tools"] == last_before["tools"]
        assert system_prompt(first_after) == system_prompt(last_before)
        prefix = last_before["input"]
        assert json.dumps(first_after["input"][: len(prefix)], sort_keys=True) == (
            json.dumps(prefix, sort_keys=True)
        ), "history before the release changed"


def test_a_resting_kernel_whose_save_skipped_a_name_is_released_and_names_it(
    tmp_path: Path,
) -> None:
    kernel_pid = tmp_path / "kernel-pid"

    def script(request: dict[str, Any]) -> Reply:
        if request["input"][-1].get("role") == "user":
            prompt = before_note(latest_user(request))
            if prompt == "keep a match":
                return python(
                    "import os, re\n"
                    "from pathlib import Path\n"
                    f"Path({str(kernel_pid)!r}).write_text(str(os.getpid()))\n"
                    "found = re.match('a', 'a')\n"
                    "kept = 'still here'"
                )
            if prompt == "recall it":
                return python("print(kept)")
        return text("ok")

    with (
        Provider(script) as provider,
        Albedo(
            provider,
            protocol="responses",
            prepare=lambda app: app.env.update(ALBEDO_TEST_TIME_SCALE="100"),
        ) as app,
    ):
        session = app.session()
        app.prompt(session, "keep a match").close()
        app.idle(session)
        pid = int(kernel_pid.read_text())
        # The rest timer, not the much longer sweep, lets it go.
        wait_until(lambda: not alive(pid), 20, "resting kernel kept for a skipped name")

        app.prompt(session, "recall it").close()
        app.idle(session)
        requests = [item["request"] for item in provider.requests]
        # The restore runs with the next cell, so its notice reaches the
        # request after it.
        later = json.dumps(requests[-1]["input"])
        assert "These were not restored: found (" in later, later
        outputs = [item.get("output", "") for item in requests[-1]["input"]]
        assert any("still here" in output for output in outputs), outputs
