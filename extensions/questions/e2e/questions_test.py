"""A blocking question asked from the Python kernel pauses the turn, appears
on the questions extension's HTTP routes, and wakes the kernel with typed
answers.

The question set rules are albedo_questions' (packages/albedo_questions/test).
Only the assembled daemon carries a question from the kernel binding to the
extension's service and the answer back to the waiting cell."""

import json
import re
from typing import Any
from urllib.error import HTTPError

import pytest

from harness import Albedo, Provider, python, text, wait_until


def api_json(
    daemon: Albedo, method: str, path: str, body: object = None
) -> dict[str, Any]:
    with daemon.api(path, body, method=method) as response:
        return json.load(response)


def cell_outputs(history: dict[str, Any]) -> list[str]:
    return [
        json.loads(part["value"])["output"]
        for entry in history["items"]
        if entry["kind"] == "tool" and entry["tool"]["name"] == "python"
        for part in entry["content"]
        if part["kind"] == "json" and part["field"] == "result"
    ]


def say(app: Albedo, session: str, words: str) -> None:
    app.prompt(session, words).close()
    app.idle(session)


def test_blocking_question_pauses_turn_and_wakes_with_typed_answers() -> None:
    asked_id: list[str] = []

    def dispatch(request: dict[str, Any]) -> object:
        last = request["input"][-1]
        raw = json.dumps(last)
        if last.get("type") == "function_call_output":
            return text("all set")
        if "ask me blocking" in raw:
            return python(
                """
q = await ask(
    [
        {
            "id": "auth",
            "label": "Auth",
            "question": "Which auth flow?",
            "options": [
                {"label": "Device code", "description": "Headless"},
                {"label": "Local callback", "description": "Browser"},
            ],
            "recommended": 0,
        },
        {
            "id": "scopes",
            "label": "Scopes",
            "question": "Which scopes?",
            "options": [{"label": "Read"}, {"label": "Write"}],
            "multi": True,
        },
        {
            "id": "notes",
            "label": "Notes",
            "question": "Any extra notes?",
            "options": [],
        },
    ],
    blocking=True,
    title="CLI auth design",
)
print("ASKED:" + q.id)
"""
            )
        match = re.search(r'<answers id=\\?"(q_[0-9a-f]+)', raw)
        if match:
            qid = match.group(1)
            asked_id.append(qid)
            return python(
                f"""
got = await questions.get({qid!r})
assert got.status == "answered"
assert got.resolved.auth == "Device code"
assert got.answers.auth.note == "not on CI"
assert got.resolved.scopes == ["Read", "deploy:preview"]
assert got.resolved.notes is None
assert got.answers.notes.skipped is True
print("VERIFIED:" + got.resolved.auth + ":" + ",".join(got.resolved.scopes))
"""
            )
        return text("ok")

    with Provider(dispatch) as provider, Albedo(provider, protocol="responses") as app:
        session = app.session()
        say(app, session, "ask me blocking")

        # Blocking ask ended the turn cleanly without waiting for another model reply.
        listed = api_json(
            app, "GET", f"/extensions/questions/sessions/{session}?status=open"
        )
        assert len(listed["sets"]) == 1
        qset = listed["sets"][0]
        assert qset["blocking"]
        assert qset["title"] == "CLI auth design"
        assert qset["revision"] == 1

        # Stale revision is rejected with 409 conflict.
        with pytest.raises(HTTPError) as ctx:
            api_json(
                app,
                "POST",
                f"/extensions/questions/sets/{qset['id']}/answer",
                {"answers": {"auth": "Device code"}, "revision": 999},
            )
        assert ctx.value.code == 409

        # Submitting with valid revision settles the set and wakes the session.
        settled = api_json(
            app,
            "POST",
            f"/extensions/questions/sets/{qset['id']}/answer",
            {
                "answers": {
                    "auth": {
                        "selected": ["Device code"],
                        "custom": "",
                        "note": "not on CI",
                    },
                    "scopes": {"selected": ["Read"], "custom": "deploy:preview"},
                    "notes": None,
                },
                "revision": qset["revision"],
            },
        )
        assert settled["status"] == "answered"
        assert settled["resolved"]["auth"] == "Device code"
        assert settled["resolved"]["scopes"] == ["Read", "deploy:preview"]
        assert settled["resolved"]["notes"] is None

        wait_until(
            lambda: (
                "VERIFIED:Device code:Read,deploy:preview"
                in "\n".join(cell_outputs(app.history(session)))
            ),
            seconds=20,
            message="session did not wake with verified typed answers",
        )
        # No open sets remain after answering.
        after = api_json(
            app, "GET", f"/extensions/questions/sessions/{session}?status=open"
        )
        assert after["sets"] == []


def test_a_chosen_suggestion_starts_its_session_without_a_turn() -> None:
    """The daemon runs the start an agent stored. Only the assembled daemon
    joins the service to the session coordinator."""
    peers: list[str] = []
    seen: list[str] = []
    turns = 0

    def dispatch(request: dict[str, Any]) -> object:
        raw = json.dumps(request["input"])
        if "You are peer agent" in raw:
            result = "PARSER-RESULT" if "PARSER-BRIEF" in raw else "WORKTREE-RESULT"
            if result in raw:
                return text("done")
            if "You owe a reply to" in raw:
                return python(f"await mail.submit({session!r}, {result!r})")
            peers.append(raw)
            return text("finished, and forgot to answer")
        nonlocal turns
        turns += 1
        seen.append(raw)
        if turns > 1:
            return text("pick any")
        return python(
            """
[model] = await agents.models()
await questions.suggest([
    {"name": "Fix the parser", "description": "Two tests fail.",
     "task": "PARSER-BRIEF", "model": model},
    {"name": "Isolated work", "task": "WORKTREE-BRIEF", "model": model,
     "worktree": True},
    {"name": "Lost folder", "task": "LOST-BRIEF", "model": model,
     "cwd": "no-such-folder"},
])
"""
        )

    with Provider(dispatch) as provider, Albedo(provider, protocol="responses") as app:
        session = app.session()
        say(app, session, "what next")
        listing = f"/extensions/questions/sessions/{session}?status=all"
        [offered] = api_json(app, "GET", listing)["sets"]
        assert not offered["blocking"]
        path = f"/extensions/questions/sets/{offered['id']}/start"
        app.idle(session)
        asked = turns

        started = api_json(app, "POST", path, {"suggestion": 0, "via": "web"})
        [first, second, _] = started["questions"][0]["options"]
        assert first["start"]["state"] == "started", first
        assert second["start"]["state"] == "ready"
        assert started["status"] == "open"
        peer = first["start"]["session_id"]
        app.idle(peer)
        assert api_json(app, "GET", f"/sessions/{peer}")["name"] == "Fix the parser"
        # Both clients list it in the chat that suggested it.
        listed = api_json(app, "GET", f"/sessions?started_by={session}")
        assert [item["id"] for item in listed["items"]] == [peer]
        # A session that stops without answering is told that it owes the
        # answer, which wakes the suggesting session. The start gave no turn.
        wait_until(
            lambda: "PARSER-RESULT" in seen[-1],
            seconds=30,
            message="the first result did not reach the suggesting session",
        )
        app.idle(session)
        assert all("PARSER-RESULT" in raw for raw in seen[asked:])
        assert len(peers) == 1
        assert "PARSER-BRIEF" in peers[0]
        asked = turns

        # A second choice of the same suggestion starts nothing.
        with pytest.raises(HTTPError) as twice:
            api_json(app, "POST", path, {"suggestion": 0})
        assert twice.value.code == 409

        # The set keeps the reason, and the suggestion can be tried again.
        failed = api_json(app, "POST", path, {"suggestion": 2})
        assert failed["questions"][0]["options"][2]["start"]["state"] == "failed"
        assert failed["questions"][0]["options"][2]["start"]["error"]

        # The workspace is a plain folder, which becomes a repository. The note
        # goes to the new session.
        isolated = api_json(
            app, "POST", path, {"suggestion": 1, "note": "ONLY-THE-LEXER"}
        )
        third = isolated["questions"][0]["options"][1]["start"]
        assert third["state"] == "started", third
        wait_until(
            lambda: "WORKTREE-RESULT" in seen[-1],
            seconds=30,
            message="the second result did not reach the suggesting session",
        )
        app.idle(session)
        assert all("WORKTREE-RESULT" in raw for raw in seen[asked:])
        assert "WORKTREE-BRIEF" in peers[1]
        assert "ONLY-THE-LEXER" in peers[1]
        assert isolated["status"] == "open"
        asked = turns

        # A note alone decides nothing and is the user's message to the agent.
        reply = path.removesuffix("start") + "reply"
        noted = api_json(app, "POST", reply, {"suggestion": 2, "note": "WHICH-ONE"})
        assert noted["status"] == "open"
        wait_until(
            lambda: turns > asked and "WHICH-ONE" in seen[-1],
            seconds=20,
            message="the note did not reach the suggesting session",
        )
        app.idle(session)

        # Saying no to the last one settles the set.
        declined = api_json(app, "POST", reply, {"suggestion": 2, "decline": True})
        assert declined["questions"][0]["options"][2]["start"]["state"] == "declined"
        assert declined["status"] == "answered"
