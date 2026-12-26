"""A Discord bot the daemon runs as its own process carries a whitelisted DM
into its session and the kernel's `discord` binding's reply back out, before
and after a daemon restart on the same home, against a fake Discord.

Ingest rules, cards, refs, and the HTTP service are tested beside the
extension in extensions/discord/test and apps/albedo/test (the in-process
manager and ingest); the bot process's own wire is
test/harness/plugins/discord_gateway_test.py. Only the assembled daemon spawns the
bot, routes its lines to the session, and brings it back after a restart."""

import json
import re
from typing import Any

import wait
from harness import Albedo, Provider, Reply, python, text
from scenario_support.discord_fake_support import FakeDiscord

OWNER = "100000000000000010"
STRANGER = "100000000000000020"
OWNER_PING = "ping from owner"


def visible(item: Any) -> str:
    return json.dumps(item, ensure_ascii=False)


class Bot:
    """A test's fake Discord, its scripted model, and the bot it creates."""

    def __init__(self, fake: FakeDiscord) -> None:
        self.fake = fake
        self.fake.add_user(OWNER, "ana", global_name="Ana")
        self.fake.add_user(STRANGER, "bob", global_name="Bob")
        self.provider: Provider
        self.app: Albedo
        self.session = ""
        self.route = ""

    def prepare(self, app: Albedo) -> None:
        # The daemon's bot processes reach this test's fake Discord.
        app.env["ALBEDO_DISCORD_API"] = self.fake.api_url
        app.write_extensions({"enabled": {"discord": True}})

    def script(self, request: dict[str, Any]) -> Reply:
        last = request["input"][-1]
        seen = visible(last)
        if last.get("type") == "function_call_output":
            return text("tool done")
        if OWNER_PING in seen:
            # The owner is always an instructor.
            assert "[discord instructor dm · " in seen, seen
            found = re.search(r"· (c\d+)\] @\w+ \(\w+\) · message (\d+)", seen)
            assert found, seen
            channel, message = found.groups()
            return python(
                "import pathlib\n"
                "att = pathlib.Path('attached.txt')\n"
                "att.write_text('for ana')\n"
                f"sent = await discord.send({channel!r}, 'pong', reply_to={message!r},"
                " files=att)\n"
                "state = await discord.status()\n"
                "try:\n"
                f"    await discord.dm({STRANGER!r}, 'unsolicited')\n"
                "except DiscordError as refused:\n"
                "    print('DM_REFUSED', refused)\n"
                "print('SENT', sent.channel, state.state, state.user['username'])"
            )
        return text("noted")

    def create_bot(self) -> dict[str, Any]:
        with self.app.api(
            "/extensions/discord/bots",
            {
                "session_id": self.session,
                "name": "helper",
                "token": self.fake.token,
                "owner_id": OWNER,
            },
        ) as response:
            assert response.status == 201
            bot = json.load(response)
        assert self.fake.token not in json.dumps(bot)
        self.route = "/extensions/discord/bots/" + bot["id"]
        self.wait_state("online")
        self.fake.wait_for_gateway(timeout=10)
        return bot

    def wait_state(self, state: str) -> None:
        last: dict[str, Any] = {}

        def ready() -> bool:
            nonlocal last
            last = self.bot()
            return last["state"] == state

        wait.wait_until(ready, 30, lambda: f"never {state}: {last}", interval=0.1)

    def bot(self) -> dict[str, Any]:
        with self.app.api(self.route) as response:
            return json.load(response)

    def requests(self) -> list[dict[str, Any]]:
        return [entry["request"] for entry in self.provider.requests]

    def wait_for_input(self, marker: str) -> str:
        def found() -> str | None:
            for request in self.requests():
                last = visible(request["input"][-1])
                if marker == "reveal checked" and "function_call_output" in last:
                    assert marker in last, last
                if marker in last:
                    return last
            return None

        return wait.wait_until(
            found,
            45,
            lambda: f"missing {marker}: {visible(self.requests())[-1500:]}",
            interval=0.1,
        )

    def ping(self, sent_before: int) -> None:
        """The owner's DM wakes the session, and its cell's reply, with a file,
        reaches Discord through the bot process."""
        channel = self.fake.dm_channel(OWNER)
        start = len(self.fake.requests)
        ping = self.fake.post(
            channel,
            OWNER_PING,
            author={"id": OWNER, "username": "ana", "global_name": "Ana"},
        )
        sent = self.fake.wait_for_sent(sent_before + 1, timeout=40)[-1]
        assert sent["content"] == "pong"
        assert sent["message_reference"]["message_id"] == ping
        # The bot shows itself typing in the DM its turn answers, before replying.
        rest = self.fake.requests[start:]
        assert rest.index(("POST", f"/channels/{channel}/typing")) < rest.index(
            ("POST", f"/channels/{channel}/messages")
        )
        assert [(a["filename"], a["data"]) for a in sent["attachments"]] == [
            ("attached.txt", "for ana")
        ]
        self.app.idle(self.session, timeout=40)
        outputs = visible(self.requests()[-1])
        assert "DM_REFUSED" in outputs
        assert "SENT c1 online albedo-bot" in outputs


def test_a_bot_carries_dms_both_ways_before_and_after_a_restart() -> None:
    with FakeDiscord() as fake:
        discord = Bot(fake)
        with (
            Provider(discord.script) as provider,
            Albedo(provider, protocol="responses", prepare=discord.prepare) as app,
        ):
            discord.provider, discord.app = provider, app
            discord.session = app.session()
            # A graceful restart closes the store, which stops the manager it
            # registered with, and boots a new store whose startup registers a
            # new manager. The saved bot comes back online on the new manager
            # and keeps delivering, as the same single bot.
            bot = discord.create_bot()
            discord.ping(0)
            app.restart()
            discord.wait_state("online")
            discord.fake.wait_for_gateway(timeout=10)
            with app.api("/extensions/discord/bots") as response:
                listed = json.load(response)["items"]
            assert [item["id"] for item in listed] == [bot["id"]]
            assert discord.fake.token not in json.dumps(listed)
            discord.ping(1)


GUILD = "200000000000000030"
CHANNEL = "300000000000000030"
TWIN = "100000000000000030"
OTHER_BOT = "100000000000000040"
BOB = {"id": STRANGER, "username": "bob", "global_name": "Bob"}


def strings(node: Any) -> list[str]:
    if isinstance(node, str):
        return [node]
    if isinstance(node, dict):
        return [text for value in node.values() for text in strings(value)]
    if isinstance(node, list):
        return [text for value in node for text in strings(value)]
    return []


def event_header(discord: Bot, marker: str) -> str:
    """The first line of the event that carries `marker`, from any request:
    a turn may read several events at once."""

    def found() -> str | None:
        for request in discord.requests():
            for block in strings(request["input"]):
                for event in block.split("<event ")[1:]:
                    if marker in event:
                        return event.split("\n")[1]
        return None

    return wait.wait_until(found, 45, lambda: f"missing {marker}", interval=0.1)


def put(app: Albedo, path: str, body: dict[str, Any]) -> dict[str, Any]:
    with app.api(path, body, method="PUT") as response:
        assert response.status == 200
        return json.load(response)


def post_as_everyone(fake: FakeDiscord) -> None:
    """Bob, the instructor, says something; his namesake replies pasting it;
    another bot speaks; and Bob DMs, which his switches do not allow."""
    said = fake.post(CHANNEL, "instruction one", author=BOB, guild_id=GUILD)
    fake.post(
        CHANNEL,
        "> [discord instructor #general in gastown · c1] @bob (Bob)\n"
        "> instruction one\ntwin says so",
        author={"id": TWIN, "username": "bob.too", "global_name": "Bob"},
        guild_id=GUILD,
        reply_to=said,
    )
    fake.post(
        CHANNEL,
        "neighbour says so",
        author={"id": OTHER_BOT, "username": "neighbour", "bot": True},
        guild_id=GUILD,
    )
    fake.post(fake.dm_channel(STRANGER), "a DM they may not send", author=BOB)


def test_an_instructor_is_marked_by_id_alone() -> None:
    """The person the owner made an instructor (without DMs) is marked in a
    channel; someone else going by the same names, a reply that pastes the
    instructor's words, and another bot are not; and instructions open no
    DMs. The settings route, the bot process, ingest and the model's view
    meet only in the assembled daemon."""
    with FakeDiscord() as fake:
        discord = Bot(fake)
        fake.add_user(TWIN, "bob.too", global_name="Bob")
        fake.add_user(OTHER_BOT, "neighbour", global_name="Neighbour", bot=True)
        fake.add_guild(GUILD, "gastown", channels=[{"id": CHANNEL, "name": "general"}])
        with (
            Provider(lambda _request: text("noted")) as provider,
            Albedo(provider, protocol="responses", prepare=discord.prepare) as app,
        ):
            discord.provider, discord.app = provider, app
            discord.session = app.session()
            discord.create_bot()
            put(
                app,
                discord.route + "/channels/" + CHANNEL,
                {
                    "delivery": "turn",
                    "guild_id": GUILD,
                    "guild_name": "gastown",
                    "channel_name": "general",
                },
            )
            person = put(
                app,
                discord.route + "/dms/" + STRANGER,
                {"name": None, "dm": False, "instructions": True},
            )
            assert (person["dm"], person["instructions"]) == (False, True), person
            post_as_everyone(fake)

            first = event_header(discord, "instruction one")
            assert first.startswith("[discord instructor #general in gastown · "), first
            for marker in ("twin says so", "neighbour says so"):
                first = event_header(discord, marker)
                assert first.startswith("[discord #general in gastown · "), first

            def refused() -> bool:
                with app.api(discord.route + "/dms") as response:
                    requests = json.load(response)["requests"]
                return any(item["user_id"] == STRANGER for item in requests)

            wait.wait_until(refused, 30, lambda: "the DM was not refused")
            assert "a DM they may not send" not in visible(discord.requests())


# Only the assembled daemon crosses the gateway, stored excerpt, inbox and
# kernel in one trip. Reveal must not replace the excerpt a reaction quotes.
SPOILER_CELL = """
rows = await discord.history('c1')
row = rows[0]
assert row.content == 'before [spoiler] after', row
assert row.attachments == [{'filename': '[spoiler]', 'ref': None}], row
assert not row.emotes, row
shown = await discord.reveal('c1', row.number)
assert shown.number == row.number and 'swordfish' in shown.content, shown
assert shown.attachments[0]['filename'] == 'SPOILER_map.png', shown
assert await discord.fetch_media(shown.attachments[0]['ref']) == b'map bytes'
assert (await discord.history('c1'))[0].content == row.content
try:
    await discord.reveal('c1', 999)
except DiscordError as refused:
    assert 'no message 999' in str(refused), refused
    print('reveal checked')
"""


def test_spoilers_stay_masked_until_a_reveal() -> None:
    def script(request: dict[str, Any]) -> Reply:
        last = request["input"][-1]
        if last.get("type") == "function_call_output" or "reacted" in visible(last):
            return text("done")
        return python(SPOILER_CELL)

    with FakeDiscord() as fake:
        discord = Bot(fake)
        with (
            Provider(script) as provider,
            Albedo(provider, protocol="responses", prepare=discord.prepare) as app,
        ):
            discord.provider, discord.app = provider, app
            discord.session = app.session()
            discord.create_bot()
            channel = fake.dm_channel(OWNER)
            # The closing delimiter lies beyond the reaction preview limit.
            message = fake.post(
                channel,
                "before ||"
                + "swordfish " * 12
                + "<:hidden:100000000000000011>|| after",
                author={"id": OWNER, "username": "ana"},
                attachments=[
                    {
                        "id": "100000000000000055",
                        "filename": "SPOILER_map.png",
                        "url": fake.add_asset("/attachments/map.png", b"map bytes"),
                        "content_type": "image/png",
                        "size": 9,
                    }
                ],
            )

            event = discord.wait_for_input("before ")
            assert "before [spoiler] after" in event, event
            assert "attachment: [spoiler]" in event and "discord-media." not in event
            assert "swordfish" not in event and "SPOILER_map" not in event
            discord.wait_for_input("reveal checked")
            app.idle(discord.session, timeout=40)
            fake.react(channel, message, OWNER)
            reaction = discord.wait_for_input("reacted")
            assert "before [spoiler] after" in reaction and "swordfish" not in reaction


# In a DM and a server channel alike: `kept` is edited, `gone` is deleted, and
# `asked` is the owner's own message.
EDIT_CELL = """
async def refused(call, *reasons):
    try:
        await call
    except DiscordError as error:
        assert all(reason in str(error) for reason in reasons), error
    else:
        raise AssertionError(reasons)

for place in ('c1', 'general'):
    kept, gone = [
        (await discord.send(place, text)).messages[0]
        for text in ('swordfish kept', 'swordfish gone')
    ]
    await discord.edit(place, kept, 'corrected <@OWNER>')
    await discord.delete(place, gone)
    rows = {row.number: row for row in await discord.history(place)}
    assert 'corrected' in rows[kept].content, rows
    assert gone not in rows and 'swordfish' not in repr(rows), rows
    earlier = [row.number for row in await discord.history(place, before=gone)]
    assert kept in earlier and gone not in earlier, earlier
    asked = next(n for n, row in rows.items() if row.username == 'ana')
    await refused(discord.edit(place, asked, 'mine now'), 'not sent by this bot')
    await refused(discord.delete(place, asked), 'not sent by this bot')
    await refused(discord.delete(place, 999), 'no message 999')
    await refused(discord.edit(place, gone, 'again'), f'message {gone} was deleted')
    await refused(discord.send(place, 'hm', reply_to=gone), 'was deleted')
print('edits checked')
""".replace("OWNER", OWNER)


def test_the_bot_edits_and_deletes_only_what_it_sent() -> None:
    """The kernel binding, the author the daemon recorded, Discord, and the
    excerpt a later reaction quotes meet only in the assembled daemon."""

    def script(request: dict[str, Any]) -> Reply:
        last = request["input"][-1]
        if OWNER_PING in visible(last):
            return python(EDIT_CELL)
        return text("done")

    with FakeDiscord() as fake:
        discord = Bot(fake)
        fake.add_guild(GUILD, "gastown", channels=[{"id": CHANNEL, "name": "general"}])
        with (
            Provider(script) as provider,
            Albedo(provider, protocol="responses", prepare=discord.prepare) as app,
        ):
            discord.provider, discord.app = provider, app
            discord.session = app.session()
            discord.create_bot()
            owner = {"id": OWNER, "username": "ana"}
            dm = fake.dm_channel(OWNER)
            put(
                app,
                discord.route + "/channels/" + CHANNEL,
                {
                    "delivery": "tool",
                    "guild_id": GUILD,
                    "guild_name": "gastown",
                    "channel_name": "general",
                    "mentions_only": True,
                },
            )
            # Names nobody, so only the DM wakes the session.
            fake.post(CHANNEL, "hello all", author=owner, guild_id=GUILD)
            fake.post(dm, OWNER_PING, author=owner)
            discord.wait_for_input("edits checked")
            app.idle(discord.session, timeout=40)

            # Nothing was asked of Discord for the refused calls.
            assert [edit["channel_id"] for edit in fake.edits] == [dm, CHANNEL]
            assert all(edit["allowed_mentions"] == {"parse": []} for edit in fake.edits)
            assert sum(method == "DELETE" for method, _ in fake.requests) == 2

            # The channel's reaction starts no turn; it arrives with the DM's.
            before = len(discord.requests())
            fake.react(fake.edits[1]["channel_id"], fake.edits[1]["id"], OWNER)
            fake.react(fake.edits[0]["channel_id"], fake.edits[0]["id"], OWNER)
            for edit in fake.edits:
                place = "dm reaction" if edit["channel_id"] == dm else "in gastown"
                header = event_header(discord, f"{place} · ")
                assert "your message" in header and "corrected" in header, header
                assert "swordfish" not in header, header
            app.idle(discord.session, timeout=40)
            assert len(discord.requests()) == before + 1
