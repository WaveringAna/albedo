"""Context formation and folding through persistent-agent and coding-lcm.

The assembled daemon writes memories in the background through the request
the agent's turn just sent. A fold shows those memories as the agent's own turns.

The planner's rules (which memories merge, when, and within what budget) are
checked in extensions/persistent_agent/test; the fold's mechanics are
coding-lcm's, in
apps/albedo/test/albedo/assembly/composition/history/lcm_test.gleam. This
scenario keeps the wiring only the assembled daemon has: the extension's
settings file, the session selection over HTTP, the background former, and
the stored memory nodes."""

import json
import sqlite3
from typing import Any

from harness import Albedo, Provider, python, system_prompt, text, wait_until

FORM = "It is time to form a new memory"
LONG = "lorem ipsum dolor sit amet " * 200
SETTINGS = {
    "foldTokens": 10000,
    "tailTokens": 3000,
    "memoryTokens": 9000,
    "chunkTokens": 1000,
}
DRAW = """import base64
show_media(base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ"
    "AAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
))"""


def last_user(request: dict[str, Any]) -> str:
    for item in reversed(request["input"]):
        if item.get("role") == "user":
            content = item.get("content")
            return content if isinstance(content, str) else json.dumps(content)
    return ""


def contents(request: dict[str, Any]) -> list[tuple[Any, str]]:
    return [
        (item.get("role"), json.dumps(item.get("content", "")))
        for item in request["input"]
    ]


class Agent:
    """A session on one daemon, with the fake provider's script and helpers."""

    def __init__(self) -> None:
        self.formed = 0
        self.cells: list[str] = []
        self.provider: Provider
        self.app: Albedo
        self.session = ""

    def __call__(self, request: dict[str, Any]) -> Any:
        if FORM in last_user(request):
            self.formed += 1
            return text(f"MEMORY-{self.formed}: what i lived")
        if self.cells:
            return python(self.cells.pop(0))
        return text("answer")

    def select(self, name: str) -> None:
        route = f"/sessions/{self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        self.app.api(
            route,
            {"selection": {"extensions": {name: True}}},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()

    def turn(self, prompt: str) -> None:
        self.app.prompt(self.session, prompt).close()
        self.app.idle(self.session, timeout=60)

    def compact(self) -> dict[str, Any]:
        result = self.app.compact(self.session, {})
        self.app.idle(self.session)
        return result

    def requests(self) -> list[dict[str, Any]]:
        return [entry["request"] for entry in self.provider.requests]

    def formations(self) -> list[dict[str, Any]]:
        return [r for r in self.requests() if FORM in last_user(r)]

    def await_formations(self, count: int) -> None:
        def formed() -> bool:
            return (
                len(self.formations()) >= count
                and self.rows(
                    """
                    SELECT
                        (SELECT COUNT(*) FROM lcm_pending_memory WHERE session = ?)
                        + (SELECT COUNT(*) FROM lcm_compaction_node WHERE session = ?)
                    """,
                    self.session,
                    self.session,
                )[0][0]
                >= count
            )

        wait_until(formed, 30, "no memory formed")
        self.app.idle(self.session)

    def rows(self, sql: str, *args: Any) -> list[tuple[Any, ...]]:
        db = sqlite3.connect(self.app.home / "albedo.sqlite", timeout=10)
        try:
            return db.execute(sql, args).fetchall()
        finally:
            db.close()


def prepare(app: Albedo) -> None:
    app.write_extensions({"persistent-agent": SETTINGS})


def test_memories_form_through_the_turns_request_and_fold_in_as_its_turns() -> None:
    agent = Agent()
    # Usage in proportion to what each reply read and wrote, so the sizes the
    # daemon learns from it follow the text.
    with (
        Provider(agent, usage="proportional") as provider,
        Albedo(provider, protocol="responses", prepare=prepare) as app,
    ):
        agent.provider, agent.app = provider, app
        # A second session writes seq 1 before `agent.session` starts, and
        # writes between its turns, so `after + 1` is always a foreign row.
        other = app.session()
        app.prompt(other, "other before").close()
        app.idle(other, timeout=60)
        agent.session = app.session()
        agent.select("persistent-agent")
        for n in range(3):
            agent.turn(f"prompt {n} " + LONG)
            agent.await_formations(n + 1)
            app.prompt(other, f"other between {n}").close()
            app.idle(other, timeout=60)
        # Every formed memory (pending or already folded into nodes) starts and
        # ends on this session's own transcript rows, never on `other`'s
        # (including seq 1).
        formed_rows = agent.rows(
            """
            SELECT r.first_seq, r.last_seq,
                   (SELECT t.session FROM transcript t WHERE t.seq = r.first_seq),
                   (SELECT t.session FROM transcript t WHERE t.seq = r.last_seq)
            FROM (
                SELECT first_seq, last_seq FROM lcm_pending_memory WHERE session = ?
                UNION ALL
                SELECT first_seq, last_seq FROM lcm_compaction_node WHERE session = ?
            ) r
            ORDER BY r.first_seq
            """,
            agent.session,
            agent.session,
        )
        assert len(formed_rows) == 3
        assert formed_rows[0][0] > 1
        assert all(
            first_owner == agent.session and last_owner == agent.session
            for _, _, first_owner, last_owner in formed_rows
        )
        # A memory forms through the request the turn just sent: same tools,
        # same instructions, the turn's input with one question appended.
        formation = agent.formations()[0]
        turn = next(
            r
            for r in reversed(agent.requests())
            if FORM not in last_user(r) and r["input"] == formation["input"][:-1]
        )
        assert turn["tools"] == formation["tools"]
        assert system_prompt(turn) == system_prompt(formation)
        assert "prompt 0 lorem ipsum" in last_user(formation)

        # A fold shows the memories as the agent's own answers, without notes.
        assert agent.compact()["state"] == "compacted"
        agent.turn("after the fold")
        sent = contents(agent.requests()[-1])
        first_memory = next(
            index
            for index, (role, content) in enumerate(sent)
            if role == "assistant" and "MEMORY-1" in content
        )
        assert sent[first_memory - 1][0] == "user"
        assert "compaction notes" not in json.dumps(sent)
        assert "after the fold" in json.dumps(sent)
        node_rows = agent.rows(
            """
            SELECT n.voice, n.first_seq,
                   (SELECT t.session FROM transcript t WHERE t.seq = n.first_seq),
                   (SELECT t.session FROM transcript t WHERE t.seq = n.last_seq)
            FROM lcm_compaction_node n
            WHERE n.session = ?
            ORDER BY n.first_seq
            """,
            agent.session,
        )
        assert node_rows
        assert {voice for voice, _, _, _ in node_rows} == {"memory"}
        assert node_rows[0][1] > 1
        assert all(
            first_owner == agent.session and last_owner == agent.session
            for _, _, first_owner, last_owner in node_rows
        )


def test_a_turns_picture_is_sent_the_same_in_the_next_turn() -> None:
    agent = Agent()
    with (
        Provider(agent, usage="proportional") as provider,
        Albedo(provider, protocol="responses", prepare=prepare) as app,
    ):
        agent.provider, agent.app = provider, app
        agent.session = app.session()
        agent.select("persistent-agent")
        for n in range(3):
            agent.turn(f"prompt {n} " + LONG)
            agent.await_formations(n + 1)
        assert agent.compact()["state"] == "compacted"
        agent.cells = [DRAW, "print('more')"]
        agent.turn("draw")
        drawn = agent.requests()[-1]["input"]
        assert "data:image/png" in json.dumps(drawn)
        agent.turn("again")
        again = [r for r in agent.requests() if FORM not in last_user(r)][-1]["input"]
        # The provider caches the prefix, so one changed byte costs the rest.
        assert again[: len(drawn)] == drawn
