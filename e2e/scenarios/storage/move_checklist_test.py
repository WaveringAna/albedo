"""The disarm checklist that ends a move to another daemon.

Once the target is live a move waits at `checklist` with every binding the
source would still act on: schedules, heartbeats, webhooks and the discord
bot. Finish disarms them and marks the session moved. The bindings come from
the installed extensions of two assembled daemons, which only this scenario
has; the source reaches the target over the loopback ssh move_test.py
describes. What finish tells the target, and a finish retried after the target
was out of reach, are checked in process by
apps/albedo/test/albedo/records/transfer/move_finish_test.gleam.
"""

import json
import tempfile
from contextlib import ExitStack
from pathlib import Path
from types import TracebackType
from typing import Any, Self

from harness import (
    OFFLINE,
    Albedo,
    Daemon,
    Provider,
    operation_id,
    text,
)
from scenario_support._transfer_support import (
    finish_move,
    loopback_ssh,
    settled_move,
    start_move,
)
from scenario_support.discord_fake_support import FakeDiscord

OWNER = "100000000000000010"
GUILD = "200000000000000001"
CHANNEL = "300000000000000001"


def extensions(home: Path) -> None:
    """The target's extensions.json: webhooks and discord on, offline otherwise."""
    (home / "extensions.json").write_text(
        json.dumps({**OFFLINE, "enabled": {"webhooks": True, "discord": True}})
    )


class Checklist:
    remote_home: Path
    hosts: Path

    def __enter__(self) -> Self:
        self.stack = ExitStack()
        try:
            # The daemons' bots reach this test's own fake Discord.
            self.fake = FakeDiscord()
            self.stack.callback(self.fake.stop)
            self.fake.add_user(OWNER, "ana", global_name="Ana")
            self.fake.add_guild(
                GUILD, "Lab", channels=[{"id": CHANNEL, "name": "general"}]
            )

            def prepare(app: Albedo) -> None:
                loopback = loopback_ssh(
                    app, Path(tempfile.mkdtemp(prefix="host-", dir=app.root))
                )
                self.remote_home = loopback.remote_home
                self.hosts = loopback.hosts
                app.env["ALBEDO_DISCORD_API"] = self.fake.api_url
                app.write_extensions({"enabled": {"webhooks": True, "discord": True}})

            self.provider = self.stack.enter_context(
                Provider(lambda _request: text("done"))
            )
            self.app = self.stack.enter_context(
                Albedo(self.provider, protocol="responses", prepare=prepare)
            )

            def target_prepare(daemon: Daemon) -> None:
                daemon.env["ALBEDO_DISCORD_API"] = self.fake.api_url
                extensions(daemon.home)

            self.target = self.app.peer("checklist-target", target_prepare)
            # The target runs the source's profile, so the sessions can move there.
            (self.app.home / "config.json").copy(
                self.target.home / "config.json", preserve_metadata=True
            )
            (self.hosts / "vassago").write_text(str(self.target.home))
            self.destination = Path(
                tempfile.mkdtemp(prefix="dest-", dir=self.remote_home)
            )
            self.where = f"vassago:{self.destination}"
            self.session = self.app.session()
            self.app.prompt(self.session, "hello").close()
            self.app.idle(self.session)
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.stack.__exit__(exc_type, exc, tb)

    def schedule(
        self, kind: str, prompt: str, delay: int, every: int | None = None
    ) -> None:
        job: dict[str, Any] = {
            "session_id": self.session,
            "kind": kind,
            "prompt": prompt,
            "delay_seconds": delay,
        }
        if every is not None:
            job["every_seconds"] = every
        with self.app.api("/extensions/schedule/jobs", job) as response:
            assert response.status == 201

    def jobs(self) -> list[dict[str, Any]]:
        with self.app.api(
            f"/extensions/schedule/jobs?session_id={self.session}"
        ) as response:
            return json.load(response)["items"]

    def hook(self) -> tuple[str, str]:
        with self.app.api(
            "/extensions/webhooks/hooks",
            {"name": "deploys", "session_id": self.session},
        ) as response:
            created = json.load(response)
        return created["resource"]["value"]["id"], created["secret"]

    def bot(self) -> str:
        with self.app.api(
            "/extensions/discord/bots",
            {
                "session_id": self.session,
                "name": "helper",
                "token": self.fake.token,
                "owner_id": OWNER,
            },
        ) as response:
            bot = json.load(response)
        route = "/extensions/discord/bots/" + bot["id"]
        self.app.api(
            f"{route}/channels/{CHANNEL}",
            {
                "delivery": "turn",
                "mentions_only": False,
                "guild_id": GUILD,
                "guild_name": "Lab",
                "channel_name": "general",
            },
            method="PUT",
        ).close()
        return route

    def to_checklist(self) -> tuple[str, dict[str, Any]]:
        transfer = operation_id()
        start_move(self.app, self.session, transfer, self.where)
        move = settled_move(self.app, transfer, 90)
        assert move["state"] == "checklist", move
        return transfer, move

    def finish(self, transfer: str) -> dict[str, Any]:
        return finish_move(self.app, transfer)

    def representation(self) -> dict[str, Any]:
        with self.app.api(f"/sessions/{self.session}?tail=0") as response:
            return json.load(response)


def test_the_checklist_lists_every_binding_and_finish_disarms_them() -> None:
    with Checklist() as checklist:
        checklist.schedule("recurring", "summarise the deploys", 3600, 3600)
        checklist.schedule("heartbeat", "check the queue", 600, 600)
        hook, _secret = checklist.hook()
        bot = checklist.bot()
        transfer, move = checklist.to_checklist()

        bindings = {binding["kind"]: binding for binding in move["bindings"]}
        assert set(bindings) == {"schedule", "heartbeat", "webhook", "discord"}
        assert "summarise the deploys" in bindings["schedule"]["detail"]
        assert "every 1h" in bindings["schedule"]["detail"]
        assert "check the queue" in bindings["heartbeat"]["detail"]
        assert "every 10m" in bindings["heartbeat"]["detail"]
        path = f"/extensions/webhooks/hooks/{hook}/deliveries"
        webhook = bindings["webhook"]
        assert webhook["label"] == "deploys"
        assert (
            webhook["old_url"]
            == f"http://127.0.0.1:{checklist.app.connection['webhook_port']}{path}"
        )
        assert (
            webhook["new_url"]
            == f"http://127.0.0.1:{checklist.target.connection['webhook_port']}{path}"
        )
        assert bindings["discord"]["label"] == "helper"
        assert "general" in bindings["discord"]["detail"]
        assert {b["status"] for b in move["bindings"]} == {"pending"}

        # The source is still live, and labelled as moving.
        shown = checklist.representation()
        assert shown["moved"] is None
        assert shown["move_pending"] == {"transfer_id": transfer, "host": "vassago"}
        with checklist.app.api("/sessions") as response:
            [listed] = [
                s for s in json.load(response)["items"] if s["id"] == checklist.session
            ]
        assert listed["move_pending"] == shown["move_pending"]

        finished = checklist.finish(transfer)
        assert finished["state"] == "active", finished
        assert finished["error"] is None
        assert {b["status"] for b in finished["bindings"]} == {"disarmed"}
        assert checklist.jobs() == []
        with checklist.app.api(bot) as response:
            assert not json.load(response)["enabled"]
        shown = checklist.representation()
        assert shown["move_pending"] is None
        assert shown["moved"]["transfer_id"] == transfer
        # A repeat answers the finished move.
        assert checklist.finish(transfer)["state"] == "active"
