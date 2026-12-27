"""The checklist extension, the worked example of docs/extensions.md, carried
to another daemon: the model's Python binding reaches its host route from a
live kernel, the transfer adapter renumbers the moved rows after the target's
own, and activation posts the moved session a note naming its open items.

The core move service carries the extension's state to a second daemon over
loopback SSH. The destination kernel exposes the moved rows and activation note
after the same transfer used by /cd. The ledger's rules are checked against a model
in
apps/albedo/test/albedo/assembly/composition/tools/checklist_ledger_test.gleam, the stop
hook in extensions/checklist/test/albedo_ext_checklist_test.gleam, and the
cleaner by the schema-wide deletion check in
apps/albedo/test/albedo/session/session_delete_tables_test.gleam."""

import ast
import json
import tempfile
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Daemon,
    Provider,
    Reply,
    operation_id,
    python,
    text,
)
from scenario_support._transfer_support import (
    Loopback,
    idle,
    loopback_ssh,
    settled_move,
    start_move,
)

REMINDER = "Before you finish, these checklist items are still open"
MOVED = "Its open checklist items came with it"


def answer(
    daemon: Daemon,
    method: str,
    path: str,
    body: Any = None,
    headers: dict[str, str] | None = None,
) -> dict[str, Any]:
    with daemon.api(path, body, method=method, headers=headers) as response:
        return json.load(response)


def outputs(history: dict[str, Any]) -> list[str]:
    """What each python cell of a session printed, oldest first."""
    return [
        json.loads(part["value"])["output"]
        for entry in history["items"]
        if entry["kind"] == "tool" and entry["tool"]["name"] == "python"
        for part in entry["content"]
        if part["kind"] == "json" and part["field"] == "result"
    ]


class Checklist:
    def __init__(self) -> None:
        self.app: Albedo
        self.provider: Provider
        self.loopback: Loopback
        # Marker in the user's words -> the cell the model answers with.
        self.cells = {}

    def __call__(self, request: dict[str, Any]) -> Reply:
        last = request["input"][-1]
        if last.get("type") == "function_call_output":
            return text("done")
        said = json.dumps(last.get("content", ""))
        if REMINDER in said:
            return text("the CI item stays open until the run is green")
        for marker, cell in self.cells.items():
            if marker in said:
                return python(cell)
        return text("ok")

    def session(self) -> str:
        session = self.app.session()
        self.app.patch_session(
            session, {"selection": {"extensions": {"checklist": True}}}
        )
        return session

    def say(self, session: str, words: str) -> None:
        self.app.prompt(session, words).close()
        self.app.idle(session)

    def said(self, session: str, words: str) -> str:
        """What the cell the model ran for `words` printed."""
        self.say(session, words)
        return outputs(self.app.history(session))[-1]

    def user_texts(self) -> list[str]:
        """Every user message the provider was sent, as JSON text."""
        return [
            json.dumps(item.get("content", ""))
            for entry in self.provider.requests
            for item in entry["request"]["input"]
            if item.get("role") == "user"
        ]

    # ---- the move ---------------------------------------------------------

    def target(self) -> Daemon:
        profile = self.app.profile
        url = self.provider.url

        def configure(daemon: Daemon) -> None:
            config = {
                "providers": {
                    profile: {
                        "extension": "openai",
                        "baseUrl": url,
                        "apiKey": "fixture-key",
                        "model": "fixture-model",
                        "protocol": "responses",
                    }
                },
                "active": profile,
            }
            (daemon.home / "config.json").write_text(json.dumps(config))

        return self.app.peer("checklist-target", prepare=configure)

    def target_session(self, target: Daemon, workspace: Path | str) -> str:
        session = operation_id()
        answer(
            target,
            "PUT",
            f"/sessions/{session}",
            {
                "kind": "new",
                "workspace": str(workspace),
                "provider_profile": self.app.profile,
            },
            {"If-None-Match": "*"},
        )
        route = f"/sessions/{session}/configuration"
        with target.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        answer(
            target,
            "PATCH",
            route,
            {"selection": {"extensions": {"checklist": True}}},
            {"If-Match": etag},
        )
        return session

    def history_on(self, target: Daemon, session: str) -> dict[str, Any]:
        return answer(target, "GET", f"/sessions/{session}/history")

    def say_on(self, target: Daemon, session: str, words: str) -> None:
        answer(
            target,
            "PUT",
            f"/sessions/{session}/inputs/{operation_id()}",
            {"kind": "message", "text": words},
        )
        idle(target, session, 30, f"session {session} did not settle on the target")

    def prepare(self, app: Albedo) -> None:
        """Puts the loopback ssh on the source daemon's PATH."""
        self.loopback = loopback_ssh(
            app, Path(tempfile.mkdtemp(prefix="host-", dir=app.root))
        )

    def destination(self, target: Daemon) -> Path:
        """A directory on host `vassago`, which runs `target`, to move to."""
        (self.loopback.hosts / "vassago").write_text(str(target.home))
        return Path(tempfile.mkdtemp(prefix="moved-", dir=self.loopback.remote_home))

    def move(self, session: str, destination: Path) -> None:
        """Moves `session` to `destination` on vassago; it is live there once
        the move waits at its checklist."""
        transfer = operation_id()
        start_move(self.app, session, transfer, f"vassago:{destination}")
        move = settled_move(self.app, transfer, 120)
        assert (move["state"], move["error"]) == ("checklist", None), move


def test_items_move_with_their_session() -> None:
    checklist = Checklist()
    with (
        Provider(checklist) as provider,
        Albedo(provider, protocol="responses", prepare=checklist.prepare) as app,
    ):
        checklist.app, checklist.provider = app, provider
        target = checklist.target()
        destination = checklist.destination(target)
        checklist.cells = {
            "travel": (
                "a = await checklist.add('pack the bags')\n"
                "b = await checklist.add('book the train')\n"
                "await checklist.check(b['id'])\n"
                "print(b['id'])"
            ),
            "after the move": (
                "print(sorted((i['id'], i['text'], i['done'])"
                " for i in await checklist.items()))"
            ),
        }
        session = checklist.session()
        top = int(checklist.said(session, "travel plans"))
        # The target's own session numbers its items past the moved ones, so
        # an import that kept the source's ids would collide with them.
        checklist.cells["neighbour"] = (
            f"for _ in range({top}):\n"
            "    await checklist.check((await checklist.add('filler'))['id'])\n"
            "print((await checklist.add('the target keeps this'))['id'])"
        )
        neighbour = checklist.target_session(target, destination)
        checklist.say_on(target, neighbour, "neighbour items")
        kept = int(outputs(checklist.history_on(target, neighbour))[-1])
        assert kept > top
        checklist.move(session, destination)

        checklist.say_on(target, session, "list after the move")
        moved = ast.literal_eval(outputs(checklist.history_on(target, session))[-1])
        assert [(text, done) for _, text, done in moved] == [
            ("pack the bags", False),
            ("book the train", True),
        ]
        assert all(row[0] > kept for row in moved), moved
        # The note activation posted rode with the moved session's next turn,
        # naming only the open item.
        notes = {said for said in checklist.user_texts() if MOVED in said}
        assert len(notes) == 1, notes
        note = notes.pop()
        assert "pack the bags" in note
        assert "book the train" not in note
