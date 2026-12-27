"""A live job pins its kernel through the idle sweep, and a job that ends after
a daemon restart still wakes its idle, unloaded session.

Where a job notice is delivered (steered into a running turn, or a turn of its
own) is checked in process by apps/albedo/test/albedo/session/admission/queue_test.gleam
and input_cancellation_test.gleam; the kernel's side of a wake by
test/harness/jobs/job_wake_test.py."""

import json
import os
from collections.abc import Callable
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    latest_user,
    python,
    release_fifo,
    text,
    wait_until,
)

# A daemon under this limit sweeps every half second, so the detached job
# below outlives several sweeps.
IDLE_SECONDS = 2


def wait_for(predicate: Callable[[], Any], timeout: float = 40) -> Any:
    return wait_until(predicate, timeout, "background job did not wake session")


class Jobs:
    """The model: starts a slow job, released by `gate` once one is set."""

    def __init__(self) -> None:
        self.gate: Path | None = None

    def __call__(self, request: dict[str, Any]) -> Reply:
        last = request["messages"][-1]
        user = latest_user(request)
        if last.get("role") == "user" and "start a slow job" in user:
            seconds = IDLE_SECONDS * 2.5 if "detached" in user else 1.2
            program = (
                f"open({str(self.gate)!r}, 'rb').read(1); print('wake-done')"
                if self.gate is not None
                else f"import time; time.sleep({seconds}); print('wake-done')"
            )
            code = f"import sys\njob = run(sys.executable, '-c', {program!r})\njob.id"
            return python(code)
        return text("finished")


def users(provider: Provider) -> list[str]:
    return [latest_user(record["request"]) for record in provider.requests]


def wake_requests(provider: Provider) -> list[str]:
    return [user for user in users(provider) if "background job finished" in user]


def recent_jobs(app: Albedo, session: str) -> list[dict[str, Any]]:
    path = f"/extensions/run/sessions/{session}/jobs/recent"
    return json.loads(app.api(path).read())["items"]


def short_idle(app: Albedo) -> None:
    app.env["ALBEDO_IDLE_SECONDS"] = str(IDLE_SECONDS)


def test_live_job_survives_idle_kernel_sweep_and_restart() -> None:
    jobs = Jobs()
    with Provider(jobs) as provider, Albedo(provider, prepare=short_idle) as app:
        session = app.session()
        app.prompt(session, "start a slow job, detached").close()
        app.idle(session)
        assert len(users(provider)) == 2
        # No daemon contact while detached: a live job must pin its kernel.
        wait_for(lambda: len(users(provider)) >= 3)
        app.idle(session)
        assert len(users(provider)) == 3
        assert "background job finished" in users(provider)[2]

        # A job that ends after a restart still wakes its session: the restart
        # leaves the session idle and unloaded, and only its kernel comes back.
        restart_gate = app.workspace / "job-release-restart"
        jobs.gate = restart_gate
        os.mkfifo(restart_gate)
        app.prompt(session, "start a slow job").close()
        app.idle(session)
        job = next(
            item["id"]
            for item in recent_jobs(app, session)
            if item["state"] == "running"
        )
        app.restart()
        wait_for(lambda: release_fifo(restart_gate))
        wait_for(lambda: len(wake_requests(provider)) >= 2)
        app.idle(session)
        assert job in wake_requests(provider)[-1]
