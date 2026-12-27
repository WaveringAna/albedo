"""The Discord bot process against a fake Discord, over its real stdin/stdout protocol.

The daemon end-to-end suite only sees what the bot reports after a whole
session is wired up. This drives albedo_discord.py alone and catches what it
cannot: a reconnect that sends a fresh IDENTIFY instead of RESUME (replaying
or losing messages), a fatal close code that loops forever instead of
exiting, REST messages mislabelled as DMs because they carry no guild_id,
replies lost or mixed up when several requests are in flight, and downloads
that bypass the bot's route or accept untrusted destinations.
"""

import asyncio
import base64
import contextlib
import json
import os
import subprocess
import sys
import tempfile
import threading
from collections.abc import AsyncGenerator, Callable, Generator
from pathlib import Path
from typing import Any, Self, override
from unittest.mock import MagicMock, patch

import pytest

import albedo_discord
import subproc
from scenario_support.discord_fake_support import FakeDiscord
from scenario_support.network_support import TunnelProxy

ROOT = Path(__file__).resolve().parents[3]

BOT = ROOT / "python" / "runtime/services/albedo_discord.py"
ALICE = {"id": "100000000000000001", "username": "alice", "global_name": "Alice"}
OTHER_BOT = {"id": "100000000000000002", "username": "otherbot", "bot": True}


class BotProcess:
    def __init__(self, fake: FakeDiscord, proxy: TunnelProxy | None = None) -> None:
        env = dict(os.environ)
        env["ALBEDO_DISCORD_TOKEN"] = fake.token
        env["ALBEDO_DISCORD_API"] = fake.api_url
        env["ALBEDO_OUTBOUND_PROXY"] = json.dumps({"url": proxy.url} if proxy else None)
        self.proc = subproc.popen(
            [sys.executable, str(BOT)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=env,
            text=True,
        )
        self._cond = threading.Condition()
        self.seen: list[dict[str, Any]] = []
        self._closed = False
        self.next_id = 0
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self) -> None:
        assert self.proc.stdout is not None
        try:
            for line in self.proc.stdout:
                parsed = json.loads(line)
                with self._cond:
                    self.seen.append(parsed)
                    self._cond.notify_all()
        finally:
            with self._cond:
                self._closed = True
                self._cond.notify_all()

    def take(
        self, match: Callable[[dict[str, Any]], Any], timeout: float = 10
    ) -> dict[str, Any]:
        """The first line (new or already seen) satisfying `match`."""
        found: dict[str, Any] | None = None

        def ready() -> bool:
            nonlocal found
            for index, line in enumerate(self.seen):
                if match(line):
                    found = self.seen.pop(index)
                    return True
            return self._closed

        with self._cond:
            self._cond.wait_for(ready, timeout=timeout)
            if found is not None:
                return found
            raise TimeoutError(f"no matching line; saw {self.seen}")

    def online(self) -> dict[str, Any]:
        return self.take(lambda x: x["type"] == "status" and x["state"] == "online")

    def ask(self, op: str, **fields: Any) -> dict[str, Any]:
        self.next_id += 1
        assert self.proc.stdin is not None
        request = {"id": self.next_id, "op": op, **fields}
        self.proc.stdin.write(json.dumps(request) + "\n")
        self.proc.stdin.flush()
        return self.take(lambda x: x["type"] == "reply" and x["id"] == self.next_id)

    def message(self, backfill: bool = False) -> dict[str, Any]:
        line = self.take(lambda x: x["type"] == "message" and x["backfill"] == backfill)
        return line["message"]

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.kill()
        self.proc.wait(10)


def test_apng_sticker_and_emote_use_the_expected_cdn_assets() -> None:
    async def run() -> None:
        apng = base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACGFjVEwAAAACAAAAAPON"
            "k3AAAAAaZmNUTAAAAAAAAAABAAAAAQAAAAAAAAAAAAEAAQAAVirfMQAAAA1JREFUeJxj"
            "+M/A8B8ABQAB/4mZPR0AAAAaZmNUTAAAAAEAAAABAAAAAQAAAAAAAAAAAAEAAQAAzVk1"
            "5QAAABFmZEFUAAAAAnicY2Bg+P8fAAMCAf/1e6XXAAAAAElFTkSuQmCC"
        )
        png = (
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAF"
            "AAH/iZk9HQAAAABJRU5ErkJggg=="
        )
        with FakeDiscord() as fake:
            channel_id = fake.dm_channel(ALICE["id"])
            message_id = fake.post(
                channel_id,
                "sticker",
                author=ALICE,
                sticker_items=[{"id": "10", "format_type": 2}],
            )
            bot = albedo_discord.Bot(fake.token, fake.api_url, None)
            with patch.object(
                albedo_discord, "download_media", return_value=apng
            ) as cdn:
                reply = await bot.op_media(
                    {
                        "kind": "sticker",
                        "channel_id": channel_id,
                        "message_id": message_id,
                        "asset_id": "10",
                    }
                )
                cdn.assert_called_once_with(
                    "https://cdn.discordapp.com/stickers/10.png", fake.api_url, None
                )
                cdn.reset_mock()
                await bot.op_media(
                    {"kind": "emote", "asset_id": "11", "animated": True}
                )
                cdn.assert_called_once_with(
                    "https://cdn.discordapp.com/emojis/11.webp?animated=false",
                    fake.api_url,
                    None,
                )
        assert reply["data"] == png

    asyncio.run(run())


def test_the_pages_of_one_file_download_it_once() -> None:
    """A page burst asks the helper again for the same ref; the download it
    already has answers, so Discord's CDN serves the file once."""

    async def run() -> None:
        with FakeDiscord() as fake:
            channel_id = fake.dm_channel(ALICE["id"])
            url = fake.add_asset("/attachments/movie.mov", b"movie")
            message_id = fake.post(
                channel_id,
                "files",
                author=ALICE,
                attachments=[{"id": "10", "url": url, "size": 5}],
            )
            bot = albedo_discord.Bot(fake.token, fake.api_url, None)
            request = {
                "kind": "attachment",
                "channel_id": channel_id,
                "message_id": message_id,
                "asset_id": "10",
            }
            with patch.object(
                albedo_discord, "download_media", return_value=b"movie"
            ) as cdn:
                first = await bot.op_media(request)
                second = await bot.op_media(request)
                cdn.assert_called_once()
        assert first == second
        data = second["data"]
        assert isinstance(data, str)
        assert base64.b64decode(data) == b"movie"

    asyncio.run(run())


def test_attachment_is_bounded_by_metadata_headers_and_body() -> None:
    async def run() -> None:
        limit = 4
        with FakeDiscord() as fake:
            channel_id = fake.dm_channel(ALICE["id"])
            declared = fake.add_asset("/attachments/metadata", b"small")
            message_id = fake.post(
                channel_id,
                "files",
                author=ALICE,
                attachments=[{"id": "10", "url": declared, "size": limit + 1}],
            )
            bot = albedo_discord.Bot(fake.token, fake.api_url, None)
            with (
                patch.object(albedo_discord, "MAX_MEDIA_BYTES", limit),
                patch.object(
                    albedo_discord,
                    "download_media",
                    side_effect=AssertionError("oversized metadata reached the body"),
                ) as download,
                pytest.raises(ValueError),
            ):
                await bot.op_media(
                    {
                        "kind": "attachment",
                        "channel_id": channel_id,
                        "message_id": message_id,
                        "asset_id": "10",
                    }
                )
            download.assert_not_called()

        connection = MagicMock()
        with (
            patch.object(albedo_discord, "MAX_MEDIA_BYTES", limit),
            patch.object(
                albedo_discord.albedo_proxy_http,
                "HTTPConnection",
                return_value=connection,
            ),
        ):
            for content_length in (str(limit + 1), None):
                response = MagicMock()
                response.__enter__.return_value = response
                response.status = 200
                response.getheader.return_value = content_length
                response.read.return_value = b"x" * (limit + 1)
                connection.getresponse.return_value = response
                with pytest.raises(ValueError):
                    albedo_discord.download_media(declared, fake.api_url, None)
                if content_length is None:
                    response.read.assert_called_once_with(limit + 1)
                else:
                    response.read.assert_not_called()

    asyncio.run(run())


class Gateway(contextlib.ExitStack):
    @override
    def __enter__(self) -> Self:
        super().__enter__()
        try:
            self.fake = FakeDiscord(heartbeat_interval_ms=200)
            self.callback(self.fake.stop)
            self.fake.add_guild(
                "200",
                "Guild",
                channels=[
                    {"id": "300", "name": "general", "position": 1},
                    {"id": "301", "name": "Text", "type": 4, "position": 0},
                ],
                threads=[{"id": "310", "name": "a-thread", "parent_id": "300"}],
                roles=[{"id": "500", "name": "Mod"}],
            )
            self.bot: BotProcess | None = None
        except BaseException:
            self.close()
            raise
        return self

    def start(self, proxy: TunnelProxy | None = None) -> BotProcess:
        self.bot = BotProcess(self.fake, proxy)
        self.callback(self.bot.close)
        return self.bot

    def card(self, bot: BotProcess) -> tuple[str, str]:
        """A posted question card: its DM channel and message."""
        components = [
            {
                "type": 17,
                "components": [
                    {"type": 10, "content": "### Deploy"},
                    {
                        "type": 1,
                        "components": [
                            {
                                "type": 2,
                                "style": 1,
                                "label": "Send",
                                "custom_id": "q:q_1:send",
                            }
                        ],
                    },
                ],
            }
        ]
        reply = bot.ask("card", user_id=ALICE["id"], components=components)
        assert reply["ok"], reply
        channel = self.fake.dm_channel(ALICE["id"])
        assert reply["result"] == {"id": reply["result"]["id"], "channel_id": channel}
        return channel, reply["result"]["id"]


def test_connects_and_reports_online_with_user_and_application() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        status = bot.online()
        assert status["user"]["id"] == gateway.fake.bot["id"]
        assert status["user"]["username"] == "albedo-bot"
        assert status["application_id"] == gateway.fake.application_id
        assert bot.take(lambda x: x["type"] == "alive")["every_ms"] == 15000
        enabled = gateway.fake.identifies[0]["intents"]
        # bit 11 is guild typing, bit 14 is dm typing.
        for bit in (11, 14):
            assert enabled & (1 << bit)
        assert enabled & ~((1 << 11) | (1 << 14)) == 46593
        gateway.fake.wait_for(lambda: gateway.fake.heartbeats > 0, 5, "a heartbeat")


def test_guild_message_is_normalized_from_the_cache() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        gateway.fake.wait_for_gateway()
        bot.ask("guilds")  # GUILD_CREATE is cached before this reply
        first = gateway.fake.post("300", "earlier", author=ALICE, guild_id="200")
        bot.message()
        gateway.fake.post(
            "300",
            "hello <@bot>",
            author=OTHER_BOT,
            mentions=[gateway.fake.bot["id"], ALICE],
            reply_to=first,
            attachments=[
                {
                    "filename": "a.png",
                    "url": "http://x/a.png",
                    "content_type": "image/png",
                    "size": 3,
                }
            ],
            sticker_items=[{"id": "900", "name": "party parrot", "format_type": 4}],
            nick="Other",
        )
        message = bot.message()
        assert message["guild_id"] == "200"
        assert message["guild_name"] == "Guild"
        assert message["channel_name"] == "general"
        assert message["parent_id"] is None
        assert not message["is_dm"]
        assert message["mentions_me"]
        assert message["reply_to"] == first
        assert message["nick"] == "Other"
        assert message["author"]["bot"]
        assert [m["username"] for m in message["mentions"]] == ["albedo-bot", "alice"]
        assert message["attachments"][0]["filename"] == "a.png"
        sticker = {"id": "900", "name": "party parrot", "format_type": 4}
        assert message["sticker_items"] == [sticker]
        history = bot.ask("history", channel_id="300", limit=1)["result"]
        assert history[0]["sticker_items"] == [sticker]


def test_mention_ids_render_readable_names() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        bot.ask("guilds")
        gateway.fake.post(
            "300",
            "hi <@100000000000000001> <@!100000000000000002>"
            " <@100000000000000001> <@999999999999999999>"
            " <@&500> <@&600> <#300> <#400>",
            author=OTHER_BOT,
            guild_id="200",
            mentions=[ALICE, OTHER_BOT],
        )
        message = bot.message()
        assert message["content"] == (
            "hi <@alice:100000000000000001> <@otherbot:100000000000000002>"
            " <@alice:100000000000000001> <@999999999999999999>"
            " <@&Mod:500> <@&600> <#general:300> <#400>"
        )


def test_the_bots_own_id_renders_even_without_a_mention() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        gateway.fake.post(
            "300", "<@900000000000000001> typed, not pinged", author=ALICE
        )
        message = bot.message()
        assert (
            message["content"] == "<@albedo-bot:900000000000000001> typed, not pinged"
        )


def test_history_renders_mentions_the_same_way() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        bot.ask("guilds")
        gateway.fake.post(
            "300", "earlier <@100000000000000001>", author=ALICE, mentions=[ALICE]
        )
        gateway.fake.post(
            "300", "again <@!100000000000000001>", author=ALICE, mentions=[ALICE]
        )
        rows = bot.ask("history", channel_id="300", limit=10)["result"]
        assert [row["content"] for row in rows] == [
            "earlier <@alice:100000000000000001>",
            "again <@alice:100000000000000001>",
        ]


def test_a_mention_sent_as_it_was_delivered_is_a_mention() -> None:
    raw = "<@100000000000000001> <@&500> <#300> <:blob:7> <a:blob:7> <t:7:R>"
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        bot.ask("guilds")
        gateway.fake.post(
            "300", raw, author=OTHER_BOT, guild_id="200", mentions=[ALICE]
        )
        delivered = bot.message()["content"]
        assert "<@alice:100000000000000001> <@&Mod:500> <#general:300>" in delivered
        bot.ask("send", channel_id="300", content=delivered, reply_to=None)
        [sent] = gateway.fake.wait_for_sent(1)
        bot.ask("edit", channel_id="300", message_id=sent["id"], content=delivered)
        assert [sent["content"], gateway.fake.edits[0]["content"]] == [raw, raw]


def test_a_name_someone_here_goes_by_is_a_mention() -> None:
    alice, other = f"<@{ALICE['id']}>", f"<@{OTHER_BOT['id']}>"
    written = {
        "@alice hi @Otherbot's ears, thanks @alice.": (
            f"{alice} hi {other}'s ears, thanks {alice}."
        ),
        # A handle, an address, a path, an escape, a stranger, and code.
        "@alice.pet a@alice /@alice \\@alice @mallory @hook": None,
        "`@alice` ```\n@alice\n``` <@999>": None,
        "@everyone @here": None,
    }
    hook = {"id": "100000000000000009", "username": "hook"}
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        bot.ask("guilds")
        gateway.fake.post(
            "300", "hello", author=ALICE, guild_id="200", mentions=[OTHER_BOT]
        )
        bot.message()
        gateway.fake.post(
            "300", "deployed", author=hook, guild_id="200", webhook_id=hook["id"]
        )
        bot.message()
        for text in written:
            assert bot.ask("send", channel_id="300", content=text, reply_to=None)["ok"]
        sent = gateway.fake.wait_for_sent(len(written))
        assert [s["content"] for s in sent] == [
            want or text for text, want in written.items()
        ]


def test_a_name_nobody_has_seen_yet_is_looked_up_once() -> None:
    namesake = {"id": "100000000000000007", "username": "bo", "global_name": "alice"}
    longer = {"id": "100000000000000008", "username": "alice2", "global_name": None}
    with Gateway() as gateway:
        for user in (namesake, longer, ALICE):
            gateway.fake.users[str(user["id"])] = user
        bot = gateway.start()
        bot.online()
        bot.ask("guilds")

        def send(text: str) -> str:
            assert bot.ask("send", channel_id="300", content=text, reply_to=None)["ok"]
            return gateway.fake.sent[-1]["content"]

        # Discord takes too long, so the message goes without it.
        gateway.fake.throttle(retry_after=30)
        reply = bot.ask("send", channel_id="300", content="@alice?", measure_v1=True)
        assert reply["ok"] and gateway.fake.sent[-1]["content"] == "@alice?"
        work = reply["work_v1"]
        assert work["requests"] == 2 and work["rate_limits"] == 1
        assert 0 < work["backoff_us"] <= work["elapsed_us"]
        for _ in range(2):
            assert send("@Alice, @ali @here") == f"<@{ALICE['id']}>, @ali @here"
        searches = [p for _, p in gateway.fake.requests if p.endswith("/search")]
        assert len(searches) == 3


def test_role_events_keep_role_mentions_current() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        bot.ask("guilds")
        gateway.fake.post("300", "who is <@&700>", author=ALICE)
        assert bot.message()["content"] == "who is <@&700>"
        gateway.fake.add_role("200", {"id": "700", "name": "Fresh"})
        gateway.fake.post("300", "who is <@&700>", author=ALICE)
        assert bot.message()["content"] == "who is <@&Fresh:700>"
        gateway.fake.drop_role("200", "700")
        gateway.fake.post("300", "who is <@&700>", author=ALICE)
        assert bot.message()["content"] == "who is <@&700>"


def test_thread_message_has_the_parent_channel() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        bot.ask("guilds")
        gateway.fake.post("310", "in thread", author=ALICE)
        message = bot.message()
        assert message["parent_id"] == "300"
        assert message["channel_name"] == "a-thread"
        assert not message["mentions_me"]


def test_thread_system_messages_are_dropped_but_replies_arrive() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        bot.ask("guilds")
        started = gateway.fake.post(
            "310", "", author=ALICE, message_type=21, reply_to="1"
        )
        gateway.fake.post("300", "a-thread", author=ALICE, message_type=18)
        reply = gateway.fake.post(
            "310", "real", author=ALICE, message_type=19, reply_to=started
        )
        message = bot.message()
        assert (message["id"], message["content"]) == (reply, "real")
        history = bot.ask("history", channel_id="310")["result"]
        assert [m["id"] for m in history] == [reply]
        caught_up = bot.ask("catch_up", channels=[{"channel_id": "300", "after": "0"}])
        assert caught_up["result"] == {"messages": 0}


def test_catch_up_pages_past_a_burst_of_system_messages() -> None:
    with Gateway() as gateway:
        old = gateway.fake.post("300", "old", author=ALICE, guild_id="200")
        for _ in range(60):
            gateway.fake.post("300", "", author=ALICE, message_type=7)
        wanted = [gateway.fake.post("300", f"real{i}", author=ALICE) for i in range(2)]
        bot = gateway.start()
        bot.online()
        reply = bot.ask("catch_up", channels=[{"channel_id": "300", "after": old}])
        assert reply["result"] == {"messages": 2}
        got = [bot.message(backfill=True) for _ in range(2)]
        assert [m["id"] for m in got] == wanted


def test_dm_arrives_as_a_dm() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        gateway.fake.wait_for_gateway()
        channel = gateway.fake.dm_channel(ALICE["id"])
        first = gateway.fake.post(channel, "psst", author=ALICE)
        message = bot.message()
        assert message["is_dm"]
        assert message["guild_id"] is None
        assert message["reply_to"] is None
        gateway.fake.post(channel, "again", author=ALICE, reply_to=first)
        assert bot.message()["reply_to"] == first


def test_typing_after_a_message_is_forwarded_unless_it_is_the_bots_own() -> None:
    peer = "100000000000000002"
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        gateway.fake.wait_for_gateway()
        gateway.fake.typing("300", peer)
        gateway.fake.post("300", "who answers?", author=ALICE)
        bot.message()
        gateway.fake.typing("300", gateway.fake.bot["id"])
        gateway.fake.typing("300", peer)
        forwarded = bot.take(lambda x: x["type"] == "typing")
        assert forwarded["user_id"] == peer
        assert forwarded["channel_id"] == "300"
        with pytest.raises(TimeoutError):
            bot.take(lambda x: x["type"] == "typing", timeout=0.5)
        assert bot.ask("typing", channel_id="300")["ok"]
        assert ("POST", "/channels/300/typing") in gateway.fake.requests


def test_send_splits_long_content_and_only_the_first_part_replies() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        text = "\n".join(["x" * 900] * 5) + "\n" + "y" * 2500
        reply = bot.ask("send", channel_id="300", content=text, reply_to="42")
        assert reply["ok"], reply
        sent = gateway.fake.wait_for_sent(len(reply["result"]["ids"]))
        assert reply["result"]["channel_id"] == "300"
        assert len(sent) >= 4
        assert all(len(s["content"]) <= 2000 for s in sent)
        assert "\n".join(s["content"] for s in sent[:3]).count("x") == 4500
        assert "".join(s["content"] for s in sent[-2:]).count("y") == 2500
        assert sent[0]["message_reference"]["message_id"] == "42"
        assert all(s["message_reference"] is None for s in sent[1:])
        assert sent[-1]["attachments"] == []


def test_send_attaches_files_on_the_last_part() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        with tempfile.TemporaryDirectory() as tmp:
            first = Path(tmp) / "note.txt"
            second = Path(tmp) / "pic.png"
            first.write_text("hello attachment")
            second.write_bytes(b"\x89PNG")
            text = "a" * 1800 + "\n" + "b" * 400
            reply = bot.ask(
                "send",
                channel_id="300",
                content=text,
                reply_to="42",
                files=[str(first), str(second)],
            )
        assert reply["ok"], reply
        sent = gateway.fake.wait_for_sent(2)
        assert sent[0]["attachments"] == []
        assert [
            (a["filename"], a["content_type"], a["size"])
            for a in sent[1]["attachments"]
        ] == [("note.txt", "text/plain", 16), ("pic.png", "image/png", 4)]
        assert sent[1]["attachments"][0]["data"] == "hello attachment"
        assert sent[0]["allowed_mentions"] == {"parse": ["users"], "replied_user": True}
        echoed = bot.message()  # the bot's own message comes back from the gateway
        assert echoed["author"]["bot"]


def test_an_edit_replaces_the_text_pings_nobody_and_is_never_split() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        sent = bot.ask("send", channel_id="300", content="before", reply_to=None)
        message = sent["result"]["ids"][0]
        reply = bot.ask(
            "edit", channel_id="300", message_id=message, content="a" * 2000
        )
        assert reply["ok"], reply
        assert (reply["result"]["id"], reply["result"]["content"]) == (
            message,
            "a" * 2000,
        )
        # Naming no attachments keeps those the message has.
        assert gateway.fake.edits == [
            {
                "channel_id": "300",
                "id": message,
                "content": "a" * 2000,
                "allowed_mentions": {"parse": []},
            }
        ]
        reply = bot.ask(
            "edit", channel_id="300", message_id=message, content="a" * 2001
        )
        assert not reply["ok"] and "2001 characters" in reply["error"], reply
        assert len(gateway.fake.edits) == 1


def test_a_delete_accepts_a_message_someone_already_removed() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        sent = bot.ask("send", channel_id="300", content="spoiler", reply_to=None)
        message = sent["result"]["ids"][0]
        gateway.fake.messages["300"].clear()
        assert bot.ask("delete", channel_id="300", message_id=message)["ok"]

        reply = bot.ask("edit", channel_id="300", message_id=message, content="x")
        assert reply["error"] == "HTTP 404: Unknown Message", reply


def test_dm_opens_a_channel_then_sends() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        reply = bot.ask("dm", user_id=ALICE["id"], content="hi alice")
        assert reply["ok"], reply
        channel = gateway.fake.dm_channel(ALICE["id"])
        assert reply["result"]["channel_id"] == channel
        assert gateway.fake.sent[0]["channel_id"] == channel
        assert gateway.fake.sent[0]["content"] == "hi alice"


def test_a_card_is_a_components_only_message_that_pings_nobody() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        channel, message = gateway.card(bot)
        sent = gateway.fake.sent[0]
        assert (sent["channel_id"], sent["id"]) == (channel, message)
        assert sent["flags"] == 1 << 15
        assert sent["content"] == ""
        assert sent["allowed_mentions"] == {"parse": []}
        assert gateway.fake.custom_ids(channel, message) == ["q:q_1:send"]


def test_a_click_reaches_the_daemon_and_its_reply_is_the_callback() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        gateway.fake.wait_for_gateway()
        channel, message = gateway.card(bot)
        clicked = gateway.fake.interact(
            channel, message, "q:q_1:menu:1", ALICE, values=["0", "2"]
        )
        seen = bot.take(lambda x: x["type"] == "interaction")["interaction"]
        assert seen == {
            "id": clicked,
            "token": f"token-{clicked}",
            "custom_id": "q:q_1:menu:1",
            "values": ["0", "2"],
            "text": "",
            "user_id": ALICE["id"],
        }
        redrawn = [{"type": 10, "content": "picked"}]
        reply = bot.ask(
            "interaction_reply",
            interaction_id=seen["id"],
            token=seen["token"],
            response={"type": 7, "data": {"flags": 1 << 15, "components": redrawn}},
        )
        assert reply == {**reply, "ok": True, "result": {"late": False}}
        assert gateway.fake.callbacks[0]["type"] == 7
        assert gateway.fake.card_text(channel, message) == "picked"


def test_a_modal_submit_carries_the_text_typed() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        gateway.fake.wait_for_gateway()
        channel, message = gateway.card(bot)
        gateway.fake.interact(
            channel, message, "q:q_1:text:0", ALICE, text="in the label wrapper"
        )
        seen = bot.take(lambda x: x["type"] == "interaction")["interaction"]
        assert seen["custom_id"] == "q:q_1:text:0"
        assert seen["text"] == "in the label wrapper"
        assert seen["values"] == []


def test_a_click_the_daemon_is_slow_on_is_acknowledged_then_edited() -> None:
    # Discord fails an interaction left unanswered for three seconds, and
    # the person sees "This interaction failed" on a click that worked.
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        gateway.fake.wait_for_gateway()
        channel, message = gateway.card(bot)
        clicked = gateway.fake.interact(channel, message, "q:q_1:send", ALICE)
        seen = bot.take(lambda x: x["type"] == "interaction")["interaction"]
        gateway.fake.wait_for(
            lambda: len(gateway.fake.callbacks) == 1,
            6,
            "the helper's own acknowledgement",
        )
        assert gateway.fake.callbacks[0] == {"id": clicked, "type": 6}
        settled = [{"type": 10, "content": "answered here"}]
        reply = bot.ask(
            "interaction_reply",
            interaction_id=seen["id"],
            token=seen["token"],
            response={"type": 7, "data": {"flags": 1 << 15, "components": settled}},
        )
        assert reply["result"] == {"late": True}, reply
        # One callback only: a second would be refused as already acknowledged.
        assert len(gateway.fake.callbacks) == 1
        assert gateway.fake.edits[0]["via"] == "webhook"
        assert gateway.fake.card_text(channel, message) == "answered here"


def test_a_card_redraws_in_place_and_a_deleted_one_is_reported_gone() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        channel, message = gateway.card(bot)
        settled = [{"type": 10, "content": "answered in the terminal"}]
        reply = bot.ask(
            "edit_card", channel_id=channel, message_id=message, components=settled
        )
        assert reply["result"] == {"gone": False}, reply
        assert gateway.fake.card_text(channel, message) == "answered in the terminal"
        assert gateway.fake.edits[0]["flags"] == 1 << 15
        reply = bot.ask(
            "edit_card", channel_id=channel, message_id="1", components=settled
        )
        assert reply["result"] == {"gone": True}, reply


def test_history_guilds_user_and_react() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        gateway.fake.wait_for_gateway()
        ids = [gateway.fake.post("300", f"m{i}", author=ALICE) for i in range(5)]
        bot.ask("guilds")
        history = bot.ask("history", channel_id="300", limit=3)["result"]
        assert [m["content"] for m in history] == ["m2", "m3", "m4"]
        assert not history[0]["is_dm"]
        assert history[0]["channel_name"] == "general"
        before = bot.ask("history", channel_id="300", limit=10, before=ids[2])["result"]
        assert [m["content"] for m in before] == ["m0", "m1"]

        guilds = bot.ask("guilds")["result"]
        assert guilds[0]["name"] == "Guild"
        assert [c["name"] for c in guilds[0]["channels"]] == ["Text", "general"]
        assert guilds[0]["channels"][1]["type"] == 0

        user = bot.ask("user", user_id=ALICE["id"])["result"]
        assert user["username"] == "alice"
        missing = bot.ask("user", user_id="1")
        assert not missing["ok"]
        assert "HTTP 404" in missing["error"]

        assert bot.ask("react", channel_id="300", message_id=ids[0], emoji="👍")["ok"]
        assert gateway.fake.wait_for_reaction()[0]["emoji"] == "👍"


def test_attachment_lookup_redirects_proxy_and_refuses_untrusted_hosts() -> None:
    with Gateway() as gateway:
        proxy = TunnelProxy(
            "http", targets={"127.0.0.1": ("127.0.0.1", gateway.fake.port)}
        )
        gateway.callback(proxy.close)
        body = b"discord bytes\x00\xff"
        gateway.fake.add_asset("/attachments/final", body)
        selected = gateway.fake.add_asset(
            "/attachments/selected",
            b"",
            status=307,
            headers={"Location": "/attachments/final?signature=fresh"},
        )
        untrusted = "http://other.invalid/attachments/file"
        redirected = gateway.fake.add_asset(
            "/attachments/redirect",
            b"",
            status=302,
            headers={"Location": untrusted},
        )
        message_id = gateway.fake.post(
            "300",
            "files",
            author=ALICE,
            attachments=[
                {"id": "10", "url": "https://example.invalid"},
                {"id": "11", "url": selected},
                {"id": "12", "url": untrusted},
                {"id": "13", "url": redirected},
            ],
        )
        bot = gateway.start(proxy)
        bot.online()
        start = len(proxy.requests)
        request = {"kind": "attachment", "channel_id": "300", "message_id": message_id}
        reply = bot.ask(
            "media", **request, asset_id="11", url="https://ignored.invalid"
        )
        assert reply["ok"], reply
        assert base64.b64decode(reply["result"]["data"]) == body
        assert ("GET", f"/channels/300/messages/{message_id}") in gateway.fake.requests
        assert proxy.requests[start:] == [("127.0.0.1", gateway.fake.port)] * 3
        assert [target for target, _ in gateway.fake.asset_requests] == [
            "/attachments/selected",
            "/attachments/final?signature=fresh",
        ]
        assert all(
            "authorization" not in headers for _, headers in gateway.fake.asset_requests
        )

        for asset_id in ("10", "12", "13"):
            assert not bot.ask("media", **request, asset_id=asset_id)["ok"]
        assert not bot.ask("media", **request, asset_id="14", url=selected)["ok"]
        assert ("other.invalid", 80) not in proxy.requests
        assert ("example.invalid", 443) not in proxy.requests
        assert [target for target, _ in gateway.fake.asset_requests] == [
            "/attachments/selected",
            "/attachments/final?signature=fresh",
            "/attachments/redirect",
        ]

        proxy.reject = True
        start = len(gateway.fake.requests)
        assert not bot.ask("media", **request, asset_id="11")["ok"]
        assert len(gateway.fake.requests) == start
        assert len(gateway.fake.asset_requests) == 3


def test_stickers_require_message_membership_and_cdn_assets_use_the_proxy() -> None:
    with Gateway() as gateway:
        proxy = TunnelProxy(
            "http", targets={"127.0.0.1": ("127.0.0.1", gateway.fake.port)}
        )
        gateway.callback(proxy.close)
        message_id = gateway.fake.post(
            "300",
            "stickers",
            author=ALICE,
            sticker_items=[
                {"id": "10", "format_type": 3},
                {"id": "11", "format_type": 2},
            ],
        )
        bot = gateway.start(proxy)
        bot.online()
        cdn = ("cdn.discordapp.com", 443)
        fields = {"kind": "sticker", "channel_id": "300", "message_id": message_id}
        assert not bot.ask("media", **fields, asset_id="12")["ok"]
        assert not bot.ask("media", **fields, asset_id="10")["ok"]
        assert cdn not in proxy.requests
        assert not bot.ask("media", **fields, asset_id="11")["ok"]
        assert not bot.ask(
            "media", kind="emote", asset_id=13, animated=True, channel_id="ignored"
        )["ok"]
        assert proxy.requests.count(cdn) == 2


def test_catch_up_emits_backfill_messages_oldest_first() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        bot.ask("guilds")
        ids = [gateway.fake.post("300", f"m{i}", author=ALICE) for i in range(3)]
        for _ in ids:
            bot.message()
        reply = bot.ask("catch_up", channels=[{"channel_id": "300", "after": ids[0]}])
        assert reply["result"] == {"messages": 2}
        got = [bot.message(backfill=True) for _ in range(2)]
        assert [m["content"] for m in got] == ["m1", "m2"]
        assert got[0]["channel_name"] == "general"
        assert not got[0]["is_dm"]


def test_rate_limited_requests_are_retried() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        gateway.fake.throttle(2, retry_after=0.1)
        reply = bot.ask("user", user_id=gateway.fake.bot["id"], measure_v1=True)
        assert reply["ok"], reply
        work = reply["work_v1"]
        assert work["requests"] == 3 and work["rate_limits"] == 2
        assert 0 < work["backoff_us"] <= work["elapsed_us"]


def test_work_belongs_only_to_the_command_that_requested_it() -> None:
    async def run() -> None:
        emitted = Emitted()
        with Gateway() as gateway, patch.object(albedo_discord, "emit", emitted.record):
            fake = gateway.fake
            bot = albedo_discord.Bot(fake.token, fake.api_url, None)
            send = {"op": "send", "channel_id": "300", "measure_v1": True}
            await asyncio.gather(
                bot.handle({**send, "id": 1, "content": "a" * 2001}),
                bot.handle({**send, "id": 2, "channel_id": "404", "content": "b"}),
                bot.handle({"id": 3, "op": "user", "user_id": "@me"}),
                bot.handle({"id": 4, "op": "guilds", "measure_v1": 1}),
            )
        replies = {line["id"]: line for line in emitted.lines}
        assert replies[1]["ok"] and set(replies[1]["result"]) == {"ids", "channel_id"}
        assert not replies[2]["ok"] and "404" in replies[2]["error"]
        for request_id, attempts in [(1, 2), (2, 1)]:
            work = replies[request_id]["work_v1"]
            assert work == {
                "elapsed_us": work["elapsed_us"],
                "requests": attempts,
                "rate_limits": 0,
                "backoff_us": 0,
            }
            assert all(type(v) is int and 0 <= v < 1 << 53 for v in work.values())
        assert "work_v1" not in replies[3] and "work_v1" not in replies[4]

    asyncio.run(run())


def test_forced_close_resumes_the_session_without_a_new_identify() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        gateway.fake.wait_for_gateway()
        gateway.fake.close_socket(4000)
        gateway.fake.post("300", "while away", author=ALICE)
        gateway.fake.wait_for_resumes(1, timeout=15)
        bot.online()
        assert len(gateway.fake.identifies) == 1
        assert bot.message()["content"] == "while away"
        gateway.fake.drop_connection()
        gateway.fake.wait_for_resumes(2, timeout=15)
        bot.online()
        assert len(gateway.fake.identifies) == 1


def test_reconnect_op_resumes() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        gateway.fake.wait_for_gateway()
        gateway.fake.send_op(7)
        gateway.fake.wait_for_resumes(1, timeout=15)
        bot.online()
        assert len(gateway.fake.identifies) == 1


def test_rejected_token_is_fatal_and_exits_2() -> None:
    with Gateway() as gateway:
        gateway.fake.reject_token()
        bot = gateway.start()
        fatal = bot.take(lambda x: x["type"] == "fatal")
        assert "token" in fatal["detail"]
        assert bot.proc.wait(10) == 2


def test_disallowed_intents_names_the_message_content_intent() -> None:
    with Gateway() as gateway:
        gateway.fake.reject_intents()
        bot = gateway.start()
        fatal = bot.take(lambda x: x["type"] == "fatal")
        assert "Message Content" in fatal["detail"]
        assert bot.proc.wait(10) == 2


def test_stdin_eof_exits_cleanly() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        assert bot.proc.stdin is not None
        bot.proc.stdin.close()
        assert bot.proc.wait(10) == 0


def test_token_is_never_printed() -> None:
    with Gateway() as gateway:
        bot = gateway.start()
        bot.online()
        bot.ask("guilds")
        assert gateway.fake.token not in json.dumps(bot.seen)


# A gateway that stops answering, run in-process with short bounds.


class Emitted:
    """Status lines emitted by an in-process bot, with event-driven waits."""

    def __init__(self) -> None:
        self.lines: list[dict[str, Any]] = []
        self._queue: asyncio.Queue[dict[str, Any]] = asyncio.Queue()

    def record(self, line: dict[str, Any]) -> None:
        self.lines.append(line)
        self._queue.put_nowait(line)

    async def next_matching(
        self,
        predicate: Callable[[dict[str, Any]], bool],
        what: str,
    ) -> dict[str, Any]:
        try:
            async with asyncio.timeout(10):
                while True:
                    line = await self._queue.get()
                    if predicate(line):
                        return line
        except TimeoutError:
            raise TimeoutError(f"timed out waiting for {what}") from None


@contextlib.contextmanager
def quick_gateway() -> Generator[Emitted]:
    """Short gateway bounds, and the lines the helper emits."""
    emitted = Emitted()
    with (
        patch.object(albedo_discord, "emit", emitted.record),
        patch.object(albedo_discord, "log", lambda _: None),
        patch.object(albedo_discord, "BACKOFF_MIN", 0.05),
        patch.object(albedo_discord, "HELLO_SECONDS", 0.5),
        patch.object(albedo_discord, "READY_SECONDS", 0.5),
        patch.object(albedo_discord, "STALL_SECONDS", 1.5),
    ):
        yield emitted


def details(lines: list[dict[str, Any]]) -> list[str]:
    return [x["detail"] for x in lines if x["type"] == "status" and x["detail"]]


@contextlib.asynccontextmanager
async def gateway_task(bot: albedo_discord.Bot) -> AsyncGenerator[None]:
    task = asyncio.create_task(bot.run_gateway())
    try:
        yield
    finally:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)


@pytest.mark.parametrize(
    ("stage", "missing"), [("hello", "no HELLO"), ("ready", "no READY or RESUMED")]
)
def test_a_socket_stalled_before_ready_is_dropped_and_the_session_resumes(
    stage: str, missing: str
) -> None:
    # A reconnect that reached a socket which then said nothing waited for
    # HELLO forever, and the bot stayed offline until the daemon restarted.
    async def run() -> None:
        with Gateway() as gateway, quick_gateway() as emitted:
            fake = gateway.fake
            bot = albedo_discord.Bot(fake.token, fake.api_url, None)
            async with gateway_task(bot):
                await emitted.next_matching(
                    lambda x: x["type"] == "status" and x["state"] == "online",
                    "online",
                )
                fake.hold_gateway(stage)
                fake.drop_connection()
                stalled = f"gateway stalled: {missing} within"
                await emitted.next_matching(
                    lambda x: (
                        x["type"] == "status"
                        and isinstance(x["detail"], str)
                        and x["detail"].startswith(stalled)
                    ),
                    "stalled status",
                )
                fake.hold_gateway(None)
                await emitted.next_matching(
                    lambda x: x["type"] == "status" and x["state"] == "online",
                    "online again",
                )
            assert fake.connections >= 3
            assert fake.resumes
            assert len(fake.identifies) == 1

    asyncio.run(run())


def test_an_attempt_that_fails_or_hangs_anywhere_is_replaced() -> None:
    real = albedo_discord.Bot._run_gateway_once
    calls: list[None] = []

    async def flaky(self: albedo_discord.Bot) -> bool:
        calls.append(None)
        if len(calls) == 1:
            raise RuntimeError("boom")
        if len(calls) == 2:
            await asyncio.Event().wait()
        return await real(self)

    async def run() -> None:
        with Gateway() as gateway, quick_gateway() as emitted:
            fake = gateway.fake
            bot = albedo_discord.Bot(fake.token, fake.api_url, None)
            with patch.object(albedo_discord.Bot, "_run_gateway_once", flaky):
                async with gateway_task(bot):
                    await emitted.next_matching(
                        lambda x: x["type"] == "status" and x["state"] == "online",
                        "online",
                    )
            first, second = details(emitted.lines)[:2]
            assert first == "RuntimeError: boom"
            assert second.startswith("gateway stalled: nothing heard for")

    asyncio.run(run())


# The kept downloads behind a page burst, with time passed in.


def test_a_download_lives_for_a_burst_and_then_leaves_memory() -> None:
    with patch.object(albedo_discord, "MEDIA_CACHE_SECONDS", 60.0):
        cache = albedo_discord.MediaCache()
        cache.put("a", b"bytes", 0.0)
        assert cache.get("a", 59.0) == b"bytes"
        assert cache.get("a", 61.0) is None
        assert cache.files == {}
        cache.put("a", b"bytes", 0.0)
        cache.prune(61.0)
        assert cache.files == {}


def test_the_download_not_asked_for_since_leaves_at_the_bound() -> None:
    with patch.object(albedo_discord, "MEDIA_CACHE_FILES", 2):
        cache = albedo_discord.MediaCache()
        cache.put("a", b"a", 0.0)
        cache.put("b", b"b", 1.0)
        assert cache.get("a", 2.0) == b"a"
        cache.put("c", b"c", 3.0)
        assert list(cache.files) == ["a", "c"]
