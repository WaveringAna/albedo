"""A post the daemon broke off, a job finishing while a notice posts, and reading a
posted notice's result are races the daemon E2E wake test cannot reliably force."""

from collections.abc import Generator
from contextlib import closing, contextmanager
from typing import Any

from job_owner_support import Owner

RETRY_WINDOW = 3.2  # NOTICE_RETRY plus slack; must not mistake a retry for silence


@contextmanager
def run_owner() -> Generator[Owner]:
    """A ready kernel with the run plugin."""
    with closing(Owner(["run"])) as owner:
        assert owner.wait_for(lambda f: f.get("type") == "ready")["type"] == "ready"
        yield owner


def start_job(owner: Owner, *argv: str) -> Any:
    reply = owner.invoke("j1", name="run", args=list(argv))
    assert reply["ok"]
    return reply["handle"]


def wait_job_done(owner: Owner) -> dict[str, Any]:
    """Wait on the raw completion frame; awaiting the job would retire the wake."""
    start = owner.wait_for(lambda f: f.get("type") == "job_start")
    return owner.wait_for(
        lambda f: f.get("type") == "job" and f.get("id") == start["id"]
    )


def reply(owner: Owner, frame: dict[str, Any], value: Any) -> None:
    owner.send({"type": "reply", "id": frame["id"], "value": value})


def posted(owner: Owner, timeout: float = 10.0) -> dict[str, Any]:
    return owner.wait_for(
        lambda f: f.get("type") == "call" and f.get("method") == "jobs.completed",
        timeout=timeout,
    )


def test_a_post_cut_off_is_retried_under_its_key_and_a_refusal_gives_up() -> None:
    with run_owner() as owner:
        start_job(owner, "echo", "retry-echo")
        wait_job_done(owner)
        first = posted(owner)
        reply(
            owner,
            first,
            {
                "ok": False,
                "code": "unknown",
                "message": "albedo restarted while this call ran",
            },
        )
        # It may have been stored already: the retry posts under the same key.
        retry = posted(owner, timeout=RETRY_WINDOW)
        assert retry["args"]["key"] == first["args"]["key"]
        reply(
            owner, retry, {"ok": False, "code": "unavailable", "message": "no session"}
        )
        owner.expect_no_call("jobs.completed", RETRY_WINDOW)


def test_a_job_finishing_while_a_notice_posts_gets_the_next_one() -> None:
    with run_owner() as owner:
        start_job(owner, "echo", "first-echo")
        wait_job_done(owner)
        first = posted(owner)
        assert len(first["args"]["jobs"]) == 1
        start_job(owner, "echo", "second-echo")
        wait_job_done(owner)
        reply(owner, first, {"ok": True, "value": None})
        second = posted(owner)
        assert len(second["args"]["jobs"]) == 1
        assert "second-echo" in second["args"]["display"]
        assert second["args"]["key"] != first["args"]["key"]
        reply(owner, second, {"ok": True, "value": None})
        owner.expect_no_call("jobs.completed", RETRY_WINDOW)


def test_reading_the_result_withdraws_its_notice() -> None:
    with run_owner() as owner:
        handle = start_job(owner, "echo", "read-echo")
        wait_job_done(owner)
        notice = posted(owner)
        reply(owner, notice, {"ok": True, "value": None})
        tail = owner.invoke("t1", target={"handle": handle}, name="tail")
        assert "read-echo" in tail["value"]
        withdrawn = owner.wait_for(
            lambda f: f.get("type") == "call" and f.get("method") == "jobs.withdraw"
        )
        assert withdrawn["args"]["keys"] == [notice["args"]["key"]]
        reply(owner, withdrawn, {"ok": True, "value": None})


def test_a_wait_its_cell_gave_up_on_leaves_the_wake_owed() -> None:
    with run_owner() as owner:
        owner.send(
            {
                "type": "execute",
                "id": "c1",
                "code": "import asyncio\n"
                "job = run('sleep', '1')\n"
                "try:\n"
                "    await asyncio.wait_for(asyncio.shield(job), 0.1)\n"
                "except TimeoutError:\n"
                "    pass\n",
            }
        )
        owner.wait_for(lambda f: f.get("type") == "done" and f.get("id") == "c1")
        assert len(posted(owner)["args"]["jobs"]) == 1


def test_an_await_its_cell_finished_owes_no_wake() -> None:
    with run_owner() as owner:
        owner.send({"type": "execute", "id": "c1", "code": "await run('true')"})
        owner.wait_for(lambda f: f.get("type") == "done" and f.get("id") == "c1")
        owner.expect_no_call("jobs.completed", RETRY_WINDOW)
