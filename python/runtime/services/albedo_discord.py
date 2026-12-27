"""Discord bot process for one albedo session.

The daemon runs this as a child and speaks JSON lines over stdin and stdout:
requests with an integer "id" come in, "reply" lines go out, and "status",
"fatal" and "message" lines are pushed as they happen. The token arrives in
ALBEDO_DISCORD_TOKEN and the REST base in ALBEDO_DISCORD_API. Logs go to stderr.
"""

import asyncio
import base64
import http.client
import json
import mimetypes
import os
import random
import re
import sys
import time
import urllib.error
import urllib.parse
from collections.abc import Awaitable, Callable, Mapping
from contextvars import ContextVar
from pathlib import Path
from typing import Any, TypedDict

import albedo_proxy
import albedo_proxy_http
from albedo_ws import CLOSE_SECONDS, ConnectionClosed, SimpleWebSocketClient

DEFAULT_API = "https://discord.com/api/v10"
DISCORD_CDN = "https://cdn.discordapp.com"
DISCORD_MEDIA_HOSTS = {"cdn.discordapp.com", "media.discordapp.net"}
MAX_MEDIA_BYTES = 20 * 1024 * 1024
MEDIA_PAGE_BYTES = 5 * 1024 * 1024
# A page burst asks for one file in pieces; the download it already has is
# served for this long, and at most this many are held.
MEDIA_CACHE_SECONDS = 60.0
MEDIA_CACHE_FILES = 2
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
# discord has separate typing, message, and reaction intents for guilds and dms.
INTENTS = sum(1 << bit for bit in (0, 9, 10, 11, 12, 13, 14, 15))
MAX_CONTENT = 2000
THREAD_TYPES = (10, 11, 12)
LISTED_TYPES = (0, 2, 4, 5, 15)
# Message types people write: DEFAULT, REPLY, and slash/context-menu replies.
# Everything else is a system notice (pins, joins, boosts, thread created or
# started) and never reaches the session.
CONVERSATIONAL_MESSAGE_TYPES = (0, 19, 20, 23)
CATCH_UP_LIMIT = 50
CATCH_UP_MAX_PAGES = 20
# Channels whose last message from someone else is recent enough that typing
# there can still hold it: the daemon caps a hold 7 s after the message.
TYPING_CHANNELS = 256
TYPING_WINDOW = 7.0
BACKOFF_MIN, BACKOFF_MAX = 1.0, 60.0
# How long a new socket may take to send HELLO, and then READY or RESUMED.
HELLO_SECONDS = 30.0
READY_SECONDS = 60.0
# Discord acks every heartbeat, so a live socket that says nothing for this
# many heartbeat intervals, plus slack, is gone.
SILENT_BEATS = 2
SILENT_SLACK = 10.0
# An attempt that hears nothing from the gateway for this long is cancelled,
# whatever it waits on.
STALL_SECONDS = 300.0
# How often the helper tells the daemon its event loop still runs.
ALIVE_SECONDS = 15.0
AUTH_FAILED = "authentication failed: Discord rejected the bot token"
FATAL_CLOSES = frozendict(
    {
        4004: AUTH_FAILED,
        4010: "invalid shard sent to the gateway",
        4011: "sharding required",
        4012: "invalid gateway API version",
        4013: "invalid intents",
        4014: (
            "disallowed intents: enable the Message Content intent "
            "in the Discord developer portal"
        ),
    }
)
# Closes after which the session cannot be resumed: identify afresh.
FRESH_CLOSES = {4007, 4009}
ALLOWED_MENTIONS = frozendict({"parse": ("users",), "replied_user": True})


# The JSON error code for a message that does not exist.
UNKNOWN_MESSAGE = 10008

# IS_COMPONENTS_V2: a question card is built from components alone.
COMPONENTS_V2 = 1 << 15
# A card's text is the model's, and an edit must not ping anyone new.
NO_MENTIONS: frozendict[str, tuple[str, ...]] = frozendict({"parse": ()})
# Discord wants an interaction answered within three seconds. Past this the
# helper acknowledges the click itself, and the daemon's reply edits the card.
INTERACTION_ACK_SECONDS = 2.0
# How long a click the daemon never answered is remembered.
INTERACTION_FORGET_SECONDS = 900.0


def _dict(value: object) -> dict[str, object]:
    return value if isinstance(value, dict) else {}


def _list(value: object) -> list[object]:
    return value if isinstance(value, list) else []


def _str(value: object) -> str:
    return value if isinstance(value, str) else ""


def _opt_str(value: object) -> str | None:
    return value if isinstance(value, str) else None


def _str_list(value: object) -> list[str] | None:
    if not isinstance(value, list):
        return None
    return [item for item in value if isinstance(item, str)]


def _modal_text(components: list[object]) -> str:
    # A modal's fields come wrapped: a Label holds one `component`, and
    # the older Action Row a `components` list.
    stack = list(components)
    while stack:
        item = stack.pop()
        if not isinstance(item, dict):
            continue
        val = item.get("value")
        if isinstance(val, str):
            return val
        comp = item.get("component")
        if isinstance(comp, dict):
            stack.append(comp)
        stack.extend(_list(item.get("components")))
    return ""


def interaction_view(data: dict[str, object]) -> dict[str, object] | None:
    """A component click or modal submit as the daemon reads it; None for the
    other kinds, which this bot registers nothing for."""
    kind = data.get("type")
    if kind not in (3, 5):
        return None
    payload = _dict(data.get("data"))
    user = _dict(data.get("user") or _dict(data.get("member")).get("user"))
    text = _modal_text(_list(payload.get("components"))) if kind == 5 else ""
    return {
        "id": str(data["id"]),
        "token": str(data["token"]),
        "custom_id": str(payload.get("custom_id") or ""),
        "values": [str(value) for value in _list(payload.get("values"))],
        "text": text,
        "user_id": str(user.get("id") or ""),
    }


class SentMessages(TypedDict):
    ids: list[str]
    channel_id: str


class CatchUpResult(TypedDict):
    messages: int


class GatewayStalled(Exception):
    """The gateway stopped answering; the message says at which step."""


class RestError(Exception):
    def __init__(self, status: int, message: str, code: object = None) -> None:
        super().__init__(f"HTTP {status}: {message}")
        self.status = status
        self.code = code


def log(text: str) -> None:
    sys.stderr.write(text + "\n")
    sys.stderr.flush()


def emit(line: dict[str, object]) -> None:
    """Write one JSON line. The event loop is single-threaded, so lines never
    interleave."""
    sys.stdout.write(json.dumps(line, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def split_content(text: str, limit: int = MAX_CONTENT) -> list[str]:
    """Pieces of at most `limit` characters, cut on line boundaries where possible."""
    if len(text) <= limit:
        return [text]
    parts: list[str] = []
    current = ""
    for line in text.split("\n"):
        candidate = f"{current}\n{line}" if current else line
        if len(candidate) <= limit:
            current = candidate
            continue
        if current:
            parts.append(current)
        remainder = line
        while len(remainder) > limit:
            parts.append(remainder[:limit])
            remainder = remainder[limit:]
        current = remainder
    if current:
        parts.append(current)
    return parts


MEMORY_REPLY = "**Honcho recall**\n"
# A message goes out with names left as text rather than wait longer than this.
FIND_PEOPLE_TIMEOUT = 5
RECALL_COMMAND = re.compile(r"^(?:<@!?(\d+)>\s*)?!recall(?:\s|$)")
MENTION_RE = re.compile(r"<(@!?|@&|#)(\d+)>")
# Code, which is left as written, a mention with a name in it, or a bare @name.
WRITTEN_MENTION_RE = re.compile(
    r"```.*?```|`[^`\n]*`"
    r"|<(@[!&]?|#)[^<>\n]+:(\d+)>"
    r"|(?<![\w.<@/\\])@([\w.-]{2,32})",
    re.DOTALL,
)


def recall_address(content: str) -> str | None:
    """An empty address means a command without a bot mention."""
    match = RECALL_COMMAND.match(content.lstrip())
    return (match.group(1) or "") if match else None


def is_conversational(raw: dict[str, object]) -> bool:
    if raw.get("type", 0) not in CONVERSATIONAL_MESSAGE_TYPES:
        return False
    author = _dict(raw.get("author"))
    if not author.get("bot") or not raw.get("message_reference"):
        return True
    # The label survives deletion of the source and works across bot installs.
    if _str(raw.get("content")).startswith(MEMORY_REPLY):
        return False
    referenced = _dict(raw.get("referenced_message"))
    return recall_address(_str(referenced.get("content"))) not in (
        "",
        author.get("id"),
    )


def card(req: dict[str, object]) -> dict[str, object]:
    """A question card's message body: components alone, pinging nobody."""
    return {
        "flags": COMPONENTS_V2,
        "components": req["components"],
        "allowed_mentions": NO_MENTIONS,
    }


def user_view(user: dict[str, object]) -> dict[str, object]:
    return {
        "id": str(user.get("id")),
        "username": user.get("username"),
        "global_name": user.get("global_name"),
        "bot": bool(user.get("bot")),
    }


def multipart_body(
    boundary: str, payload: dict[str, object], files: list[str]
) -> bytes:
    body = dict(payload)
    body["attachments"] = [
        {"id": index, "filename": Path(path).name} for index, path in enumerate(files)
    ]
    sep = f"--{boundary}\r\n".encode()
    chunks = [
        sep,
        (
            b'Content-Disposition: form-data; name="payload_json"\r\n'
            b"Content-Type: application/json\r\n\r\n"
        ),
        json.dumps(body).encode(),
        b"\r\n",
    ]
    for index, path in enumerate(files):
        name = Path(path).name.replace('"', "_")
        mime = mimetypes.guess_type(name)[0] or "application/octet-stream"
        with Path(path).open("rb") as handle:
            content = handle.read()
        chunks.extend(
            [
                sep,
                (
                    f'Content-Disposition: form-data; name="files[{index}]"; '
                    f'filename="{name}"\r\n'
                    f"Content-Type: {mime}\r\n\r\n"
                ).encode(),
                content,
                b"\r\n",
            ]
        )
    chunks.append(f"--{boundary}--\r\n".encode())
    return b"".join(chunks)


def media_id(value: object) -> str:
    if type(value) is int:
        value = str(value)
    if (
        not isinstance(value, str)
        or not 1 <= len(value) <= 20
        or not value.isascii()
        or not value.isdecimal()
    ):
        raise ValueError("not a usable discord media id")
    return value


def static_png(data: bytes) -> bytes:
    """An APNG's default PNG image, which may be separate from the animation."""
    if not data.startswith(PNG_SIGNATURE):
        raise ValueError("couldn't read the discord sticker as a complete png")
    image = bytearray(PNG_SIGNATURE)
    offset = len(PNG_SIGNATURE)
    while offset + 12 <= len(data):
        length = int.from_bytes(data[offset : offset + 4], "big")
        end = offset + 12 + length
        if end > len(data):
            break
        kind = data[offset + 4 : offset + 8]
        if kind not in (b"acTL", b"fcTL", b"fdAT"):
            image.extend(memoryview(data)[offset:end])
        if kind == b"IEND":
            return image.take_bytes()
        offset = end
    raise ValueError("couldn't read the discord sticker as a complete png")


def media_url(url: str, api: str) -> urllib.parse.SplitResult:
    if any(ord(char) <= 32 or char == "\\" for char in url):
        raise ValueError("that download points outside discord's media hosts")
    target = urllib.parse.urlsplit(url)
    if target.username is None and target.password is None and not target.fragment:
        if (
            target.scheme == "https"
            and target.hostname in DISCORD_MEDIA_HOSTS
            and target.port in (None, 443)
        ):
            return target
        # only the fake rest server may serve attachments over loopback http.
        origin = urllib.parse.urlsplit(api)
        if (
            target.scheme == origin.scheme == "http"
            and origin.hostname == "127.0.0.1"
            and target.netloc == origin.netloc
            and target.path.startswith("/attachments/")
        ):
            return target
    raise ValueError("that download points outside discord's media hosts")


def _read_media_response(response: http.client.HTTPResponse, url: str) -> bytes | str:
    if response.status in (301, 302, 303, 307, 308):
        location = response.getheader("Location")
        if not location:
            raise ValueError("discord redirected the download without a destination")
        return urllib.parse.urljoin(url, location)
    if response.status != 200:
        raise RestError(response.status, "discord didn't serve the media")
    header = response.getheader("Content-Length")
    length = int(header) if header is not None else None
    if length is not None and length > MAX_MEDIA_BYTES:
        raise ValueError("that discord file is bigger than 20 MiB")
    data = response.read(MAX_MEDIA_BYTES + 1)
    if len(data) > MAX_MEDIA_BYTES:
        raise ValueError("that discord file is bigger than 20 MiB")
    if length is not None and len(data) != length:
        raise ValueError("the discord download ended before the whole file arrived")
    return data


def download_media(url: str, api: str, proxy: albedo_proxy.Route | None) -> bytes:
    for _ in range(6):
        target = media_url(url, api)
        transport = (
            albedo_proxy_http.HTTPSConnection
            if target.scheme == "https"
            else albedo_proxy_http.HTTPConnection
        )
        path = urllib.parse.urlunsplit(("", "", target.path or "/", target.query, ""))
        connection = transport(target.netloc.lower(), timeout=10, route=proxy)
        try:
            connection.request("GET", path)
            with connection.getresponse() as response:
                result = _read_media_response(response, url)
                if isinstance(result, bytes):
                    return result
                url = result
        finally:
            connection.close()
    raise ValueError("discord redirected the download too many times")


class CommandWork:
    """One command's local work, never its arguments or result."""

    def __init__(self) -> None:
        self.started_ns = time.monotonic_ns()
        self.requests = 0
        self.rate_limits = 0
        self.backoff_ns = 0

    def snapshot(self) -> dict[str, int]:
        limit = (1 << 53) - 1
        return {
            "elapsed_us": min((time.monotonic_ns() - self.started_ns) // 1000, limit),
            "requests": min(self.requests, limit),
            "rate_limits": min(self.rate_limits, limit),
            "backoff_us": min(self.backoff_ns // 1000, limit),
        }


# Each stdin command runs in its own task. to_thread carries its context into
# the REST worker without attributing gateway traffic or other commands to it.
_command_work: ContextVar[CommandWork | None] = ContextVar("command_work", default=None)


def _reply(request_id: object, *, ok: bool, **fields: object) -> None:
    if work := _command_work.get():
        fields["work_v1"] = work.snapshot()
    emit({"type": "reply", "id": request_id, "ok": ok, **fields})


class Rest:
    def __init__(self, base: str, token: str, proxy: albedo_proxy.Route | None) -> None:
        if urllib.parse.urlsplit(base).scheme not in {"http", "https"}:
            raise ValueError(f"unsupported Discord API scheme: {base!r}")
        self.proxy = proxy
        self.base = base.rstrip("/")
        self.token = token

    def _once(
        self,
        method: str,
        path: str,
        body: dict[str, object] | None,
        files: list[str] | None = None,
    ) -> tuple[int, object, dict[str, str]]:
        if files:
            boundary = f"albedo-{random.getrandbits(96):024x}"
            content_type = f"multipart/form-data; boundary={boundary}"
            data = multipart_body(boundary, body or {}, files)
        else:
            content_type = "application/json"
            data = None if body is None else json.dumps(body).encode()
        request = albedo_proxy_http.http_request(
            self.base + path, data=data, method=method
        )
        request.add_unredirected_header("Authorization", f"Bot {self.token}")
        request.add_header("User-Agent", "DiscordBot (albedo, 1)")
        if data is not None:
            request.add_header("Content-Type", content_type)
        if work := _command_work.get():
            work.requests += 1
        try:
            with albedo_proxy_http.urlopen(request, self.proxy, timeout=30) as response:
                status, raw, headers = (
                    response.status,
                    response.read(),
                    response.headers,
                )
        except urllib.error.HTTPError as error:
            with error:
                status, raw, headers = error.code, error.read(), error.headers
        try:
            parsed = json.loads(raw) if raw else None
        except ValueError:
            parsed = {"message": raw.decode("utf-8", errors="replace")[:200]}
        return status, parsed, dict(headers.items())

    @staticmethod
    def _retry_delay(parsed: object, headers: dict[str, str]) -> float:
        wait = 1.0
        if isinstance(parsed, dict) and "retry_after" in parsed:
            wait = float(parsed["retry_after"])
        elif "Retry-After" in headers:
            wait = float(headers["Retry-After"])
        return min(max(wait, 0.0), 60.0)

    async def _backoff(self, parsed: object, headers: dict[str, str]) -> None:
        work = _command_work.get()
        if work is None:
            await asyncio.sleep(self._retry_delay(parsed, headers))
            return
        work.rate_limits += 1
        delay = self._retry_delay(parsed, headers)
        start = time.monotonic_ns()
        try:
            await asyncio.sleep(delay)
        finally:
            # A mention lookup can time out mid-sleep and still send the text.
            work.backoff_ns += time.monotonic_ns() - start

    @staticmethod
    def _error_message(parsed: object) -> str:
        message = parsed.get("message") if isinstance(parsed, dict) else None
        return message if isinstance(message, str) and message else "request failed"

    async def call(
        self,
        method: str,
        path: str,
        body: dict[str, object] | None = None,
        files: list[str] | None = None,
    ) -> Any:  # noqa: ANN401
        for _ in range(6):
            status, parsed, headers = await asyncio.to_thread(
                self._once, method, path, body, files
            )
            if status == 429:
                await self._backoff(parsed, headers)
                continue
            if status >= 400:
                code = parsed.get("code") if isinstance(parsed, dict) else None
                raise RestError(status, self._error_message(parsed), code)
            return parsed
        raise RestError(429, "rate limited")


class Cache:
    """Guild names, roles, channels (threads included), and who has written there."""

    def __init__(self) -> None:
        self.guilds: dict[str, dict[str, object]] = {}
        # Role names by role id, by guild.
        self.roles: dict[str, dict[str, object]] = {}
        self.channels: dict[str, dict[str, object]] = {}
        # User ids by lowercase username, by guild or DM channel. An empty id is
        # a name Discord found nobody for.
        self.people: dict[str, dict[str, str]] = {}

    def put_channel(self, guild_id: str | None, channel: dict[str, object]) -> None:
        channel_id = str(channel["id"])
        self.channels[channel_id] = {
            "id": channel_id,
            "name": channel.get("name"),
            "type": channel.get("type"),
            "parent_id": channel.get("parent_id"),
            "position": channel.get("position", 0),
            "guild_id": guild_id or _opt_str(channel.get("guild_id")),
        }

    def put_people(self, place: str, users: list[dict[str, object]]) -> None:
        names = self.people.setdefault(place, {})
        for user in users:
            if name := _str(user.get("username")):
                names[name.lower()] = str(user["id"])

    def drop_channel(self, channel_id: str) -> None:
        self.channels.pop(channel_id, None)

    def guild_create(self, guild: dict[str, object]) -> None:
        gid = str(guild["id"])
        self.roles[gid] = {
            str(r["id"]): r.get("name")
            for r in _list(guild.get("roles"))
            if isinstance(r, dict)
        }
        self.guilds[gid] = {"id": gid, "name": guild.get("name")}
        for channel in _list(guild.get("channels")):
            if isinstance(channel, dict):
                self.put_channel(gid, channel)
        for thread in _list(guild.get("threads")):
            if isinstance(thread, dict):
                self.put_channel(gid, thread)

    def put_role(self, guild_id: str, role: dict[str, object]) -> None:
        if guild_id in self.roles:
            self.roles[guild_id][str(role["id"])] = role.get("name")

    def drop_role(self, guild_id: str, role_id: str) -> None:
        self.roles.get(guild_id, {}).pop(role_id, None)

    def guild_delete(self, guild_id: str) -> None:
        self.guilds.pop(guild_id, None)
        self.roles.pop(guild_id, None)
        self.people.pop(guild_id, None)
        for cid in [c for c, v in self.channels.items() if v["guild_id"] == guild_id]:
            del self.channels[cid]

    def guild_view(self) -> list[dict[str, object]]:
        result: list[dict[str, object]] = []
        for gid, guild in self.guilds.items():
            listed = [
                {key: c[key] for key in ("id", "name", "type", "parent_id", "position")}
                for c in self.channels.values()
                if c["guild_id"] == gid and c["type"] in LISTED_TYPES
            ]
            listed.sort(
                key=lambda c: (
                    c["position"] if isinstance(c["position"], int) else 0,
                    int(str(c["id"])),
                )
            )
            result.append({"id": gid, "name": guild["name"], "channels": listed})
        return result


class MediaCache:
    """Downloads kept for the requests a page burst makes.

    Keyed by the url the bot derived from an authorized media request, and the
    daemon resolves and checks the ref on every request, so a kept download
    never reaches a session it was not fetched for. A file past its minute is
    dropped on the next use, and `prune` runs on the heartbeat, so the helper
    holds at most `MEDIA_CACHE_FILES` downloads of `MAX_MEDIA_BYTES` each.
    """

    def __init__(self) -> None:
        self.files: dict[str, tuple[float, bytes]] = {}

    def get(self, url: str, now: float) -> bytes | None:
        entry = self.files.pop(url, None)
        if entry is None:
            return None
        taken, data = entry
        if now - taken > MEDIA_CACHE_SECONDS:
            return None
        self.files[url] = entry
        return data

    def put(self, url: str, data: bytes, now: float) -> None:
        self.files.pop(url, None)
        self.files[url] = (now, data)
        while len(self.files) > MEDIA_CACHE_FILES:
            del self.files[next(iter(self.files))]

    def prune(self, now: float) -> None:
        for url, (taken, _) in list(self.files.items()):
            if now - taken > MEDIA_CACHE_SECONDS:
                del self.files[url]


class Bot:
    def __init__(self, token: str, api: str, proxy: albedo_proxy.Route | None) -> None:
        self.proxy = proxy
        self.rest = Rest(api, token, proxy)
        self.token = token
        self.cache = Cache()
        self.media = MediaCache()
        self.user: dict[str, object] | None = None
        self.application_id: str | None = None
        self.session_id: str | None = None
        self.resume_url: str | None = None
        self.seq: int | None = None
        self.state = "connecting"
        self.fatal = False
        # When the gateway was last heard from, for the attempt watchdog.
        self.progress = time.monotonic()
        self.dm_channels: set[str] = set()
        self.people: dict[str, dict[str, object]] = {}
        self.heard: dict[str, float] = {}
        # Clicks the daemon has yet to answer: None while it may still answer
        # in time, then the helper's own acknowledgement.
        self.interactions: dict[str, asyncio.Task[object] | None] = {}

    # -- status ---------------------------------------------------------

    def status(self, state: str, detail: str | None = None) -> None:
        self.state = state
        user = None
        if self.user:
            user = {
                "id": str(self.user["id"]),
                "username": self.user.get("username"),
                "global_name": self.user.get("global_name"),
            }
        emit(
            {
                "type": "status",
                "state": state,
                "detail": detail,
                "user": user,
                "application_id": self.application_id,
            }
        )

    def die(self, detail: str) -> None:
        self.fatal = True
        emit({"type": "fatal", "detail": detail})

    # -- gateway --------------------------------------------------------

    async def gateway_url(self) -> str:
        info = await self.rest.call("GET", "/gateway/bot")
        return str(info["url"])

    async def _run_gateway_once(self) -> bool:
        base = self.resume_url if self.session_id else None
        if base is None:
            base = await self.gateway_url()
        ws = await SimpleWebSocketClient.connect(
            f"{base.rstrip('/')}/?v=10&encoding=json", proxy=self.proxy
        )
        return await self.session(ws)

    def _handle_gateway_close(self, closed: ConnectionClosed) -> str:
        detail = f"gateway closed ({closed.code}) {closed.reason}".strip()
        if closed.code in FATAL_CLOSES:
            self.die(FATAL_CLOSES[closed.code])
        elif closed.code in FRESH_CLOSES:
            self.session_id = None
            self.seq = None
        return detail

    async def _run_gateway_attempt(self) -> tuple[bool, str | None]:
        try:
            return await self._run_gateway_once(), None
        except ConnectionClosed as closed:
            return False, self._handle_gateway_close(closed)
        except RestError as error:
            if error.status == 401:
                self.die(AUTH_FAILED)
            return False, str(error)
        except GatewayStalled as stalled:
            return False, f"gateway stalled: {stalled}"
        except Exception as error:  # noqa: BLE001 -- one bad attempt must not end the reconnect loop
            return False, f"{type(error).__name__}: {error}"

    async def _watched_attempt(self) -> tuple[bool, str | None]:
        """One attempt, cancelled once the gateway has said nothing for
        STALL_SECONDS: every wait in it has its own bound, and this catches
        one that does not."""
        self.progress = time.monotonic()
        attempt = asyncio.create_task(self._run_gateway_attempt())
        while True:
            done, _ = await asyncio.wait({attempt}, timeout=STALL_SECONDS / 10)
            if done:
                return attempt.result()
            idle = time.monotonic() - self.progress
            if idle >= STALL_SECONDS:
                attempt.cancel()
                await asyncio.wait({attempt}, timeout=CLOSE_SECONDS)
                return False, f"gateway stalled: nothing heard for {idle:.3g}s"

    async def run_gateway(self) -> None:
        backoff = BACKOFF_MIN
        first = True
        while not self.fatal:
            self.status("connecting" if first else "reconnecting", None)
            first = False
            reached, detail = await self._watched_attempt()
            if reached:
                backoff = BACKOFF_MIN
            if self.fatal:
                return
            if detail:
                log(detail)
            self.status("reconnecting", detail)
            await asyncio.sleep(backoff)
            backoff = min(backoff * 2, BACKOFF_MAX)

    async def session(self, ws: SimpleWebSocketClient) -> bool:
        """Run one socket until it should be replaced; True once it reached
        READY/RESUMED."""
        beat: asyncio.Task[None] | None = None
        try:
            hello = await self._receive(ws, HELLO_SECONDS, "no HELLO")
            interval = hello["d"]["heartbeat_interval"] / 1000
            acked = {"value": True}
            beat = asyncio.create_task(self.heartbeat(ws, interval, acked))
            await self.handshake(ws)
            return await self._listen(ws, interval, acked)
        finally:
            if beat is not None:
                beat.cancel()
                await asyncio.gather(beat, return_exceptions=True)
            await ws.close()

    async def _listen(
        self, ws: SimpleWebSocketClient, interval: float, acked: dict[str, bool]
    ) -> bool:
        """Handle payloads until the socket should be replaced; True once it
        reached READY/RESUMED."""
        reached = False
        ready_by = time.monotonic() + READY_SECONDS
        silent = SILENT_BEATS * interval + SILENT_SLACK
        while True:
            if reached:
                payload = await self._receive(ws, silent, "no message")
            else:
                left = min(silent, ready_by - time.monotonic())
                payload = await self._receive(ws, left, "no READY or RESUMED")
            op = payload.get("op")
            if payload.get("s") is not None:
                self.seq = payload["s"]
            if op == 0:
                reached = await self.dispatch(payload["t"], payload["d"]) or reached
            elif op == 1:
                await ws.send(json.dumps({"op": 1, "d": self.seq}))
            elif op == 11:
                acked["value"] = True
            elif op in (7, 9):
                await self._leave(ws, payload)
                return reached

    async def _leave(
        self, ws: SimpleWebSocketClient, payload: dict[str, object]
    ) -> None:
        """Close a socket Discord asked to replace: op 7 to reconnect, op 9 for
        an invalid session, which a false `d` says cannot be resumed."""
        if payload.get("op") == 7:
            await ws.close(4000, "reconnect requested")
            return
        if not payload.get("d"):
            self.session_id = None
            self.seq = None
        await asyncio.sleep(random.uniform(1, 5))
        await ws.close(4000, "invalid session")

    async def _receive(
        self, ws: SimpleWebSocketClient, seconds: float, missing: str
    ) -> Any:  # noqa: ANN401  # a gateway payload, as json.loads gives it
        """The next gateway payload, or GatewayStalled naming `missing`
        when none arrives within `seconds`."""
        try:
            async with asyncio.timeout(max(seconds, 0)):
                raw = await ws.recv_message()
        except TimeoutError:
            raise GatewayStalled(f"{missing} within {seconds:.3g}s") from None
        self.progress = time.monotonic()
        return json.loads(raw)

    async def handshake(self, ws: SimpleWebSocketClient) -> None:
        if self.session_id and self.seq is not None:
            body = {
                "op": 6,
                "d": {
                    "token": self.token,
                    "session_id": self.session_id,
                    "seq": self.seq,
                },
            }
        else:
            body = {
                "op": 2,
                "d": {
                    "token": self.token,
                    "intents": INTENTS,
                    "properties": {
                        "os": sys.platform,
                        "browser": "albedo",
                        "device": "albedo",
                    },
                },
            }
        await ws.send(json.dumps(body))

    async def heartbeat(
        self, ws: SimpleWebSocketClient, interval: float, acked: dict[str, bool]
    ) -> None:
        await asyncio.sleep(interval * random.random())
        while True:
            if not acked["value"]:
                await ws.close(4000, "heartbeat not acknowledged")
                return
            acked["value"] = False
            try:
                await ws.send(json.dumps({"op": 1, "d": self.seq}))
            except ConnectionClosed, OSError:
                return
            # The helper's only steady clock: expired downloads leave memory.
            self.media.prune(time.monotonic())
            await asyncio.sleep(interval)

    def _dispatch_channel_cache(self, name: str, data: dict[str, object]) -> bool:
        cache = self.cache
        if name in (
            "CHANNEL_CREATE",
            "CHANNEL_UPDATE",
            "THREAD_CREATE",
            "THREAD_UPDATE",
        ):
            if data.get("guild_id"):
                cache.put_channel(str(data["guild_id"]), data)
            elif data.get("type") == 1:
                self.dm_channels.add(str(data["id"]))
        elif name in ("CHANNEL_DELETE", "THREAD_DELETE"):
            cache.drop_channel(str(data["id"]))
        elif name == "THREAD_LIST_SYNC":
            for thread in _list(data.get("threads")):
                if isinstance(thread, dict):
                    cache.put_channel(str(data["guild_id"]), thread)
        else:
            return False
        return True

    def _dispatch_role_cache(self, name: str, data: dict[str, object]) -> bool:
        if name in ("GUILD_ROLE_CREATE", "GUILD_ROLE_UPDATE"):
            role = data.get("role")
            if data.get("guild_id") and isinstance(role, dict):
                self.cache.put_role(str(data["guild_id"]), role)
            return True
        if name == "GUILD_ROLE_DELETE":
            if data.get("guild_id") and data.get("role_id"):
                self.cache.drop_role(str(data["guild_id"]), str(data["role_id"]))
            return True
        return False

    def _dispatch_cache(self, name: str, data: dict[str, object]) -> bool:
        cache = self.cache
        if name == "GUILD_CREATE":
            cache.guild_create(data)
        elif name == "GUILD_UPDATE":
            if str(data["id"]) in cache.guilds:
                cache.guilds[str(data["id"])]["name"] = data.get("name")
        elif name == "GUILD_DELETE":
            if not data.get("unavailable"):
                cache.guild_delete(str(data["id"]))
        elif self._dispatch_role_cache(name, data):
            return True
        else:
            return self._dispatch_channel_cache(name, data)
        return True

    def _own(self, user_id: str) -> bool:
        return self.user is not None and user_id == str(self.user["id"])

    def _dispatch_message(self, data: dict[str, object]) -> None:
        if not self.gateway_message(data):
            return
        message = self.normalize(data)
        if not self._own(str(_dict(message["author"])["id"])):
            channel_id = str(message["channel_id"])
            self.heard.pop(channel_id, None)
            self.heard[channel_id] = time.monotonic()
            if len(self.heard) > TYPING_CHANNELS:
                del self.heard[next(iter(self.heard))]
        emit({"type": "message", "backfill": False, "message": message})

    def _dispatch_typing(self, data: dict[str, object]) -> None:
        channel_id, user_id = str(data["channel_id"]), str(data["user_id"])
        heard = self.heard.get(channel_id)
        if (
            heard is not None
            and time.monotonic() - heard <= TYPING_WINDOW
            and not self._own(user_id)
        ):
            emit(
                {
                    "type": "typing",
                    "channel_id": channel_id,
                    "user_id": user_id,
                }
            )

    async def dispatch(self, name: str, data: dict[str, object]) -> bool:
        """Handle one event; True when it marks the session as live."""
        if name == "READY":
            self.user = _dict(data["user"])
            self.session_id = _opt_str(data["session_id"])
            self.resume_url = _opt_str(data.get("resume_gateway_url"))
            self.application_id = _opt_str(_dict(data.get("application")).get("id"))
            self.status("online", None)
            return True
        if name == "RESUMED":
            self.status("online", None)
            return True
        if self._dispatch_cache(name, data):
            return False
        if name == "MESSAGE_CREATE":
            self._dispatch_message(data)
        elif name == "TYPING_START":
            self._dispatch_typing(data)
        elif name == "MESSAGE_REACTION_ADD":
            await self.reaction(data)
        elif name == "INTERACTION_CREATE":
            view = interaction_view(data)
            if view is not None:
                self.interaction(view)
        return False

    def interaction(self, view: dict[str, object]) -> None:
        """Hand a click to the daemon, and acknowledge it here if the daemon's
        reply has not come by the time Discord would call it failed."""
        interaction_id = str(view["id"])
        loop = asyncio.get_running_loop()

        def late() -> None:
            if interaction_id not in self.interactions:
                return
            if self.interactions[interaction_id] is not None:
                return
            task = loop.create_task(
                self.rest.call(
                    "POST",
                    f"/interactions/{interaction_id}/{view['token']}/callback",
                    {"type": 6},
                )
            )
            # A failed acknowledgement is read by the reply that follows it.
            task.add_done_callback(lambda done: done.cancelled() or done.exception())
            self.interactions[interaction_id] = task

        self.interactions[interaction_id] = None
        loop.call_later(INTERACTION_ACK_SECONDS, late)
        loop.call_later(
            INTERACTION_FORGET_SECONDS, self.interactions.pop, interaction_id, None
        )
        emit({"type": "interaction", "interaction": view})

    async def reactor(
        self, user_id: str, member: dict[str, object]
    ) -> dict[str, object]:
        """Who reacted: a server event says, a DM event does not, so ask once."""
        user = member.get("user")
        if isinstance(user, dict) and user:
            return user
        if user_id not in self.people:
            try:
                self.people[user_id] = _dict(
                    await asyncio.wait_for(
                        self.rest.call("GET", f"/users/{user_id}"), 5
                    )
                )
            except (RestError, OSError, TimeoutError) as error:
                log(f"reactor {user_id}: {error}")
                return {}
        return self.people[user_id]

    async def reaction(self, data: dict[str, object]) -> None:
        user_id = str(data["user_id"])
        if self.user and user_id == str(self.user["id"]):
            return
        member = _dict(data.get("member"))
        author: dict[str, object] = {
            "username": user_id,
            **await self.reactor(user_id, member),
            "id": user_id,
        }
        channel_id = str(data["channel_id"])
        channel = self.cache.channels.get(channel_id) or {}
        guild_id = data.get("guild_id")
        guild = self.cache.guilds.get(str(guild_id)) or {}
        emoji = _dict(data["emoji"])
        symbol = emoji.get("name") or "unknown emoji"
        if emoji.get("id"):
            prefix = "a" if emoji.get("animated") else ""
            symbol = f"<{prefix}:{symbol}:{emoji['id']}>"
        emit(
            {
                "type": "reaction",
                "reaction": {
                    "id": f"{self.session_id}:{self.seq}",
                    "message_id": str(data["message_id"]),
                    "channel_id": channel_id,
                    "guild_id": str(guild_id) if guild_id else None,
                    "guild_name": guild.get("name"),
                    "channel_name": channel.get("name"),
                    "parent_id": channel.get("parent_id")
                    if channel.get("type") in THREAD_TYPES
                    else None,
                    "author": user_view(author),
                    "nick": member.get("nick"),
                    "emoji": symbol,
                    "message_author_id": data.get("message_author_id"),
                },
            }
        )

    # -- messages -------------------------------------------------------

    @staticmethod
    def _normalize_attachments(raw: dict[str, object]) -> list[dict[str, object]]:
        return [
            {
                "id": str(a["id"]) if a.get("id") is not None else None,
                "filename": a.get("filename"),
                "url": a.get("url"),
                "content_type": a.get("content_type"),
                "size": a.get("size"),
            }
            for a in _list(raw.get("attachments"))
            if isinstance(a, dict)
        ]

    @staticmethod
    def _normalize_stickers(raw: dict[str, object]) -> list[dict[str, object]]:
        return [
            {
                "id": str(item["id"]),
                "name": item.get("name") or "",
                "format_type": item.get("format_type") or 0,
            }
            for item in _list(raw.get("sticker_items"))
            if isinstance(item, dict)
        ]

    def normalize(self, raw: dict[str, object]) -> dict[str, object]:
        channel_id = str(raw["channel_id"])
        cached = self.cache.channels.get(channel_id)
        guild_id_raw = raw.get("guild_id") or (cached["guild_id"] if cached else None)
        guild_id = str(guild_id_raw) if guild_id_raw else None
        guild = self.cache.guilds.get(guild_id) if guild_id else None
        parent_id = None
        if cached and cached["type"] in THREAD_TYPES and cached["parent_id"]:
            parent_id = str(cached["parent_id"])
        author = _dict(raw.get("author"))
        raw_mentions = [m for m in _list(raw.get("mentions")) if isinstance(m, dict)]
        mentions = [
            {
                "id": str(m["id"]),
                "username": m.get("username"),
                "bot": bool(m.get("bot")),
            }
            for m in raw_mentions
        ]
        users = {
            str(m["id"]): str(m["username"]) for m in raw_mentions if m.get("username")
        }
        # A webhook picks its own name, so it could pass for someone here.
        seen = raw_mentions if raw.get("webhook_id") else [author, *raw_mentions]
        self.cache.put_people(guild_id or channel_id, seen)
        if self.user and self.user.get("username"):
            users.setdefault(str(self.user["id"]), str(self.user["username"]))
        me = str(self.user["id"]) if self.user else None
        reference = _dict(raw.get("message_reference"))
        reply_to = reference.get("message_id")
        return {
            "id": str(raw["id"]),
            "channel_id": channel_id,
            "guild_id": guild_id,
            "guild_name": guild["name"] if guild else None,
            "channel_name": cached["name"] if cached else None,
            "parent_id": parent_id,
            "is_dm": guild_id is None,
            "content": self.format_mentions(_str(raw.get("content")), users, guild_id),
            "timestamp": raw.get("timestamp"),
            "author": user_view(author),
            "nick": _dict(raw.get("member")).get("nick"),
            "mentions": mentions,
            "mentions_me": me is not None and any(m["id"] == me for m in mentions),
            "reply_to": str(reply_to) if reply_to else None,
            "attachments": self._normalize_attachments(raw),
            "sticker_items": self._normalize_stickers(raw),
        }

    def format_mentions(
        self, content: str, users: dict[str, str], guild_id: str | None
    ) -> str:
        """Readable names beside mention ids for the model to read back."""
        if "<@" not in content and "<#" not in content:
            return content
        roles = self.cache.roles.get(guild_id, {}) if guild_id else {}

        def render(match: re.Match[str]) -> str:
            kind, snowflake = match.groups()
            if kind == "#":
                name: object = (self.cache.channels.get(snowflake) or {}).get("name")
            elif kind == "@&":
                name = roles.get(snowflake)
            else:
                name = users.get(snowflake)
            if not name:
                return match.group(0)
            marker = "#" if kind == "#" else ("@&" if kind == "@&" else "@")
            return f"<{marker}{name}:{snowflake}>"

        return MENTION_RE.sub(render, content)

    async def find_person(self, guild_id: str, name: str) -> None:
        # The search matches nicknames and the start of a name too.
        query = urllib.parse.urlencode({"query": name, "limit": 100})
        members = await self.rest.call(
            "GET", f"/guilds/{guild_id}/members/search?{query}"
        )
        users = [_dict(member.get("user")) for member in members]
        found = [u for u in users if _str(u.get("username")).lower() == name]
        self.cache.people.setdefault(guild_id, {}).setdefault(name, "")
        self.cache.put_people(guild_id, found)

    async def find_people(self, guild_id: str, content: str) -> None:
        """Ask Discord once about each @name that nobody seen so far goes by."""
        written = {
            m[3].rstrip(".-").lower()
            for m in WRITTEN_MENTION_RE.finditer(content)
            if m[3]
        }
        seen = self.cache.people.get(guild_id, {})
        try:
            async with asyncio.timeout(FIND_PEOPLE_TIMEOUT):
                for name in sorted(written - seen.keys() - {"", "everyone", "here"}):
                    await self.find_person(guild_id, name)
        except (OSError, RestError) as error:
            log(f"could not look up the people a message names: {error!r}")

    async def write_mentions(self, content: str, channel_id: str) -> str:
        """The mentions the model wrote, as Discord reads them.

        It writes the form `format_mentions` shows it, or the @username that
        heads a message. A name nobody here goes by stays text.
        """
        channel = self.cache.channels.get(channel_id) or {}
        if guild_id := channel.get("guild_id"):
            await self.find_people(str(guild_id), content)
        people = self.cache.people.get(str(guild_id or channel_id), {})

        def render(match: re.Match[str]) -> str:
            kind, snowflake, name = match.groups()
            if kind:
                return f"<{kind}{snowflake}>"
            if name:
                for known in (name, name.rstrip(".-")):
                    if user_id := people.get(known.lower()):
                        return f"<@{user_id}>{name[len(known) :]}"
            return match.group(0)

        return WRITTEN_MENTION_RE.sub(render, content)

    async def know_channel(self, channel_id: str) -> None:
        """REST messages carry no guild_id, so look an unseen channel up once."""
        if channel_id in self.cache.channels or channel_id in self.dm_channels:
            return
        info = await self.rest.call("GET", f"/channels/{channel_id}")
        if info.get("guild_id"):
            self.cache.put_channel(str(info["guild_id"]), info)
        else:
            self.dm_channels.add(channel_id)

    async def fetch_raw(
        self, channel_id: str, query: dict[str, object]
    ) -> list[dict[str, object]]:
        """One page of messages, oldest first, system messages included."""
        await self.know_channel(channel_id)
        qs = urllib.parse.urlencode({k: v for k, v in query.items() if v is not None})
        raw = await self.rest.call("GET", f"/channels/{channel_id}/messages?{qs}")
        raw.sort(key=lambda m: int(m["id"]))
        return raw

    async def fetch_messages(
        self, channel_id: str, query: dict[str, object]
    ) -> list[dict[str, object]]:
        raw = await self.fetch_raw(channel_id, query)
        return [
            self.normalize(m)
            for m in raw
            if is_conversational(m) and recall_address(_str(m.get("content"))) is None
        ]

    def gateway_message(self, message: dict[str, object]) -> bool:
        target = recall_address(_str(message.get("content")))
        return is_conversational(message) and (
            not target or (self.user is not None and target == self.user["id"])
        )

    async def fetch_after(
        self, channel_id: str, cursor: str
    ) -> list[dict[str, object]]:
        """Up to CATCH_UP_LIMIT conversational messages newer than `cursor`.

        System messages do not move the daemon's cursor, so a page made only of
        them (a burst of joins) is skipped by paging on from its last raw id.
        At CATCH_UP_MAX_PAGES the scan stops; what lies beyond is left for a
        later catch_up, which restarts from the same cursor and so only gets
        past the burst once a conversational message has moved it.
        """
        found: list[dict[str, object]] = []
        for _ in range(CATCH_UP_MAX_PAGES):
            raw = await self.fetch_raw(
                channel_id, {"after": cursor, "limit": CATCH_UP_LIMIT}
            )
            if not raw:
                break
            found += [self.normalize(m) for m in raw if self.gateway_message(m)]
            cursor = str(raw[-1]["id"])
            if len(found) >= CATCH_UP_LIMIT:
                break
        return found[:CATCH_UP_LIMIT]

    async def media_bytes(self, url: str, *, apng: bool = False) -> bytes:
        """`url` downloaded (and flattened if APNG), or the copy a page burst made."""
        key = f"static:{url}" if apng else url
        now = time.monotonic()
        held = self.media.get(key, now)
        if held is not None:
            return held
        data = await asyncio.to_thread(
            download_media, url, self.rest.base, self.rest.proxy
        )
        if apng:
            data = static_png(data)
        self.media.put(key, data, now)
        return data

    # -- operations -----------------------------------------------------

    async def post_parts(
        self,
        channel_id: str,
        content: str,
        reply_to: str | None,
        files: list[str] | None = None,
        *,
        require_reply: bool = False,
    ) -> SentMessages:
        ids: list[str] = []
        prefix = MEMORY_REPLY if require_reply else ""
        # A recalled answer quotes people. It should not ping them again.
        if not require_reply:
            content = await self.write_mentions(content, channel_id)
        parts = split_content(content, MAX_CONTENT - len(prefix))
        for index, part in enumerate(parts):
            attached = files if files and index == len(parts) - 1 else None
            body: dict[str, object] = {
                "content": prefix + part,
                "allowed_mentions": ALLOWED_MENTIONS,
            }
            if reply_to and (index == 0 or require_reply):
                body["message_reference"] = {
                    "message_id": reply_to,
                    "fail_if_not_exists": require_reply,
                }
            sent = await self.rest.call(
                "POST", f"/channels/{channel_id}/messages", body, attached
            )
            ids.append(str(sent["id"]))
        return {"ids": ids, "channel_id": channel_id}

    async def op_send(self, req: dict[str, object]) -> SentMessages:
        return await self.post_parts(
            str(req["channel_id"]),
            str(req["content"]),
            _opt_str(req.get("reply_to")),
            _str_list(req.get("files")),
            require_reply=req.get("require_reply") is True,
        )

    async def dm_channel(self, user_id: object) -> str:
        """The bot's DM channel with a person, opened if it was not."""
        channel = await self.rest.call(
            "POST", "/users/@me/channels", {"recipient_id": str(user_id)}
        )
        channel_id = str(channel["id"])
        self.dm_channels.add(channel_id)
        return channel_id

    async def op_dm(self, req: dict[str, object]) -> SentMessages:
        channel_id = await self.dm_channel(req["user_id"])
        return await self.post_parts(
            channel_id, str(req["content"]), None, _str_list(req.get("files"))
        )

    async def op_edit(self, req: dict[str, object]) -> dict[str, object]:
        """Replace a message's text; Discord keeps the attachments a PATCH does
        not name."""
        content = await self.write_mentions(str(req["content"]), str(req["channel_id"]))
        if len(content) > MAX_CONTENT:
            raise ValueError(
                f"an edit cannot be split: {len(content)} characters is over "
                f"Discord's {MAX_CONTENT}"
            )
        raw = await self.rest.call(
            "PATCH",
            f"/channels/{req['channel_id']}/messages/{req['message_id']}",
            {"content": content, "allowed_mentions": NO_MENTIONS},
        )
        return self.normalize(raw)

    async def op_delete(self, req: dict[str, object]) -> None:
        """Delete a message. One already gone counts as deleted, so the daemon
        drops the text it kept."""
        try:
            await self.rest.call(
                "DELETE", f"/channels/{req['channel_id']}/messages/{req['message_id']}"
            )
        except RestError as error:
            if error.code != UNKNOWN_MESSAGE:
                raise

    async def op_card(self, req: dict[str, object]) -> dict[str, str]:
        """Post a question card to a person's DM."""
        channel_id = await self.dm_channel(req["user_id"])
        path = f"/channels/{channel_id}/messages"
        sent = await self.rest.call("POST", path, card(req))
        return {"id": str(sent["id"]), "channel_id": channel_id}

    async def op_edit_card(self, req: dict[str, object]) -> dict[str, bool]:
        """Redraw a card. A message that is gone, or a DM the bot can no longer
        reach, answers `gone` so the daemon stops trying."""
        path = f"/channels/{req['channel_id']}/messages/{req['message_id']}"
        try:
            await self.rest.call("PATCH", path, card(req))
        except RestError as error:
            if error.status in (403, 404):
                return {"gone": True}
            raise
        return {"gone": False}

    async def op_interaction_reply(self, req: dict[str, object]) -> dict[str, bool]:
        """Answer a click. One the helper already acknowledged gets its card
        edited instead, and a modal that came too late is dropped."""
        interaction_id, token = str(req["interaction_id"]), str(req["token"])
        response = _dict(req["response"])
        acknowledged = self.interactions.pop(interaction_id, None)
        if acknowledged is None:
            await self.rest.call(
                "POST", f"/interactions/{interaction_id}/{token}/callback", response
            )
            return {"late": False}
        await asyncio.wait([acknowledged])
        if response.get("type") == 7 and self.application_id:
            await self.rest.call(
                "PATCH",
                f"/webhooks/{self.application_id}/{token}/messages/@original",
                _dict(response.get("data")),
            )
        return {"late": True}

    async def op_reveal(self, req: dict[str, object]) -> dict[str, object]:
        channel = media_id(req["channel_id"])
        message = media_id(req["message_id"])
        raw = await self.rest.call("GET", f"/channels/{channel}/messages/{message}")
        if not is_conversational(raw) or recall_address(_str(raw.get("content"))):
            raise ValueError("message unavailable")
        return self.normalize(raw)

    async def op_history(self, req: dict[str, object]) -> list[dict[str, object]]:
        raw_limit = req.get("limit")
        limit = max(
            1,
            min(
                int(raw_limit) if isinstance(raw_limit, (int, str)) else 20,
                100,
            ),
        )
        return await self.fetch_messages(
            str(req["channel_id"]), {"limit": limit, "before": req.get("before")}
        )

    @staticmethod
    def _parse_media_slice(req: Mapping[str, object]) -> tuple[int, int]:
        raw_offset = req.get("offset")
        offset = 0 if raw_offset is None else raw_offset
        if type(offset) is not int or offset < 0:
            raise ValueError("offset must be nonnegative")
        raw_max = req.get("max_bytes")
        max_bytes = MEDIA_PAGE_BYTES if raw_max is None else raw_max
        if type(max_bytes) is not int or max_bytes <= 0:
            raise ValueError("max_bytes must be positive")
        return offset, max_bytes

    async def _resolve_message_media(
        self, req: Mapping[str, object], kind: str, asset_id: str
    ) -> tuple[str, bool]:
        channel_id = media_id(req.get("channel_id"))
        message_id = media_id(req.get("message_id"))
        message = await self.rest.call(
            "GET", f"/channels/{channel_id}/messages/{message_id}"
        )
        field = "attachments" if kind == "attachment" else "sticker_items"
        asset = next(
            (a for a in message.get(field) or [] if str(a.get("id")) == asset_id),
            None,
        )
        if asset is None:
            raise ValueError(f"that {kind} is no longer on the discord message")
        if kind == "attachment":
            size = asset.get("size")
            if isinstance(size, int) and size > MAX_MEDIA_BYTES:
                raise ValueError("that discord file is bigger than 20 MiB")
            url = asset.get("url")
            if not isinstance(url, str):
                raise ValueError(
                    "discord did not send a download url for that attachment"
                )
            return url, False
        format_type = asset.get("format_type")
        if format_type not in (1, 2):
            raise ValueError("albedo can only preview png and apng stickers")
        return f"{DISCORD_CDN}/stickers/{asset_id}.png", format_type == 2

    async def _resolve_media_url(
        self, req: Mapping[str, object], kind: object, asset_id: str
    ) -> tuple[str, bool]:
        if kind == "emote":
            animated = req.get("animated", False)
            if not isinstance(animated, bool):
                raise ValueError(
                    "the discord emote animation flag must be true or false"
                )
            url = f"{DISCORD_CDN}/emojis/{asset_id}.webp"
            if animated:
                url += "?animated=false"
            return url, False
        if kind in ("attachment", "sticker"):
            assert isinstance(kind, str)
            return await self._resolve_message_media(req, kind, asset_id)
        raise ValueError(
            "can only show discord attachments, stickers, and custom emotes"
        )

    async def op_media(self, req: Mapping[str, object]) -> dict[str, object]:
        offset, max_bytes = self._parse_media_slice(req)
        asset_id = media_id(req.get("asset_id"))
        url, apng = await self._resolve_media_url(req, req.get("kind"), asset_id)
        data = await self.media_bytes(url, apng=apng)
        if offset > 0 and offset > len(data):
            raise ValueError("offset is past the end of that discord file")
        chunk = data[offset : offset + max_bytes]
        end = offset + len(chunk)
        next_offset = end if end < len(data) else None
        return {
            "data": base64.b64encode(chunk).decode("ascii"),
            "next_offset": next_offset,
        }

    async def op_react(self, req: dict[str, object]) -> None:
        emoji = urllib.parse.quote(str(req["emoji"]), safe="")
        await self.rest.call(
            "PUT",
            f"/channels/{req['channel_id']}/messages/{req['message_id']}/reactions/{emoji}/@me",
        )

    async def op_typing(self, req: dict[str, object]) -> None:
        await self.rest.call("POST", f"/channels/{req['channel_id']}/typing")

    async def op_guilds(self, _req: dict[str, object]) -> list[dict[str, object]]:
        return self.cache.guild_view()

    async def op_user(self, req: dict[str, object]) -> dict[str, object]:
        return user_view(await self.rest.call("GET", f"/users/{req['user_id']}"))

    async def op_catch_up(self, req: dict[str, object]) -> CatchUpResult:
        count = 0
        for entry in _list(req.get("channels")):
            if not isinstance(entry, dict):
                continue
            try:
                messages = await self.fetch_after(
                    str(entry["channel_id"]), str(entry["after"])
                )
            except RestError as error:
                log(f"catch_up {entry.get('channel_id')}: {error}")
                continue
            for message in messages:
                emit({"type": "message", "backfill": True, "message": message})
                count += 1
        return {"messages": count}

    async def handle(self, req: dict[str, object]) -> None:
        handlers: dict[str, Callable[[dict[str, object]], Awaitable[object]]] = {
            "send": self.op_send,
            "dm": self.op_dm,
            "edit": self.op_edit,
            "delete": self.op_delete,
            "card": self.op_card,
            "edit_card": self.op_edit_card,
            "interaction_reply": self.op_interaction_reply,
            "history": self.op_history,
            "reveal": self.op_reveal,
            "media": self.op_media,
            "react": self.op_react,
            "typing": self.op_typing,
            "guilds": self.op_guilds,
            "user": self.op_user,
            "catch_up": self.op_catch_up,
        }
        request_id = req.get("id")
        work = CommandWork() if req.get("measure_v1") is True else None
        with _command_work.set(work):
            try:
                handler = handlers.get(str(req.get("op")))
                if handler is None:
                    raise ValueError(f"unknown op: {req.get('op')}")
                result = await handler(req)
                _reply(request_id, ok=True, result=result)
            except Exception as error:  # noqa: BLE001 -- every command failure becomes an error reply
                _reply(request_id, ok=False, error=str(error))


async def read_commands(bot: Bot, tasks: set[asyncio.Task[None]]) -> None:
    """Run one task per stdin line; return at EOF."""
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=16 * 1024 * 1024)
    transport, _ = await loop.connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(reader), sys.stdin
    )
    try:
        while True:
            try:
                line = await reader.readline()
            except ValueError:
                log("dropped an oversized command line")
                continue
            if not line:
                return
            try:
                req = json.loads(line)
            except ValueError:
                log("ignored a line that is not JSON")
                continue
            if isinstance(req, dict):
                task = asyncio.create_task(bot.handle(req))
                tasks.add(task)
                task.add_done_callback(tasks.discard)
    finally:
        transport.close()


async def alive() -> None:
    """Tell the daemon every ALIVE_SECONDS that the event loop still runs,
    so it can restart a helper that stopped."""
    while True:
        emit({"type": "alive", "every_ms": int(ALIVE_SECONDS * 1000)})
        await asyncio.sleep(ALIVE_SECONDS)


async def main_async() -> int:
    token = os.environ.get("ALBEDO_DISCORD_TOKEN", "")
    if not token:
        emit({"type": "fatal", "detail": "ALBEDO_DISCORD_TOKEN is not set"})
        return 2
    api = os.environ.get("ALBEDO_DISCORD_API") or DEFAULT_API
    try:
        proxy = albedo_proxy.from_env(os.environ.get("ALBEDO_OUTBOUND_PROXY"))
    except ValueError as error:
        emit({"type": "fatal", "detail": str(error)})
        return 2
    bot = Bot(token, api, proxy)
    tasks: set[asyncio.Task[None]] = set()
    gateway = asyncio.create_task(bot.run_gateway())
    stdin = asyncio.create_task(read_commands(bot, tasks))
    beacon = asyncio.create_task(alive())
    try:
        await asyncio.wait({gateway, stdin}, return_when=asyncio.FIRST_COMPLETED)
        return 2 if bot.fatal else 0
    finally:
        pending = (gateway, stdin, beacon, *tasks)
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)


def main() -> int:
    try:
        return asyncio.run(main_async())
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    sys.exit(main())
