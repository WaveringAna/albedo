import base64
import builtins
import os
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path

from albedo_api import Host, HostError, HostMedia, PythonApi, Record, Text, scoped_host
from albedo_plugins.questions import QuestionSet, wrap_set


@dataclass
class _State:
    host: Host | None = None
    active_media_cell: Callable[[], str] | None = None
    attach_host_media: Callable[[str, HostMedia, float | None], str] | None = None


_STATE = _State()


def _host() -> Host:
    if _STATE.host is None:
        raise RuntimeError("discord plugin not initialized")
    return _STATE.host


MAX_FILES = 10
MAX_FILE_BYTES = 10 * 1024 * 1024


async def _host_dict(method: str, args: dict[str, object]) -> dict[str, object]:
    reply = await _host()(method, args)
    if not isinstance(reply, dict):
        raise TypeError(f"expected dict from {method}, got {type(reply).__name__}")
    return reply


async def _host_records(method: str, args: dict[str, object]) -> builtins.list[Record]:
    raw = await _host()(method, args)
    if not isinstance(raw, list):
        raise TypeError(f"expected list from {method}, got {type(raw).__name__}")
    records: builtins.list[Record] = []
    for item in raw:
        if not isinstance(item, dict):
            raise TypeError(f"malformed {method} entry")
        records.append(Record(item))
    return records


def written(value: str | int | None) -> str | None:
    return None if value is None else str(value)


def attachments(
    files: str | os.PathLike[str] | Sequence[str | os.PathLike[str]] | None,
) -> builtins.list[str]:
    if files is None:
        return []
    items = [files] if isinstance(files, (str, os.PathLike)) else list(files)
    if len(items) > MAX_FILES:
        raise ValueError(f"Discord accepts at most {MAX_FILES} files per message")
    resolved: builtins.list[str] = []
    for item in items:
        path = Path(item).expanduser().resolve()
        if not path.exists():
            raise FileNotFoundError(str(item))
        if not path.is_file():
            raise IsADirectoryError(f"{item!s} is not a file")
        if path.stat().st_size > MAX_FILE_BYTES:
            raise ValueError(f"{path.name} exceeds Discord's 10 MiB limit")
        resolved.append(str(path))
    return resolved


class Discord:
    async def send(
        self,
        channel: str,
        text: str = "",
        reply_to: str | int | None = None,
        files: str | os.PathLike[str] | Sequence[str | os.PathLike[str]] | None = None,
    ) -> Record:
        """Post in a channel by handle ("c3") or name, optionally replying to a
        message number or attaching files (a path or list of up to 10 paths,
        each at most 10 MiB). Text past 2000 characters is split; returns
        Record(messages, channel): the numbers posted and the handle."""
        paths = attachments(files)
        if not text and not paths:
            raise ValueError("send needs text or files")
        value = await _host_dict(
            "discord.send",
            {
                "channel": channel,
                "text": text,
                "reply_to": written(reply_to),
                "files": paths,
            },
        )
        return Record(value)

    async def dm(
        self,
        user: str,
        text: str = "",
        files: str | os.PathLike[str] | Sequence[str | os.PathLike[str]] | None = None,
    ) -> Record:
        """DM the bot's owner or an allowed person, optionally attaching files;
        returns Record(messages, channel)."""
        paths = attachments(files)
        if not text and not paths:
            raise ValueError("dm needs text or files")
        return Record(
            await _host_dict("discord.dm", {"user": user, "text": text, "files": paths})
        )

    async def ask(
        self,
        questions: Sequence[Mapping[str, object]],
        *,
        blocking: bool = True,
        title: str | None = None,
    ) -> QuestionSet:
        """Ask the bot's owner 1-8 structured questions as a card in their DM.

        Takes the same `questions`, `blocking` and `title` as `ask`, waits the
        same way, and wakes the session with the same `<answers>`. The set
        also shows in albedo's own clients, and whichever answers first
        settles it. Raises DiscordError if the card cannot be posted, and then
        no set is left open.
        """
        if isinstance(questions, (str, bytes)) or not isinstance(questions, Sequence):
            raise TypeError(
                "discord.ask(questions, ...): questions must be a sequence of dicts"
            )
        payload: dict[str, object] = {
            "questions": [dict(question) for question in questions],
            "blocking": bool(blocking),
        }
        if title is not None:
            payload["title"] = title
        return wrap_set(await _host_dict("discord.ask", payload))

    async def history(
        self, channel: str, limit: int = 20, before: str | int | None = None
    ) -> builtins.list[Record]:
        """Recent messages, oldest first: Record(number, author, username, bot,
        content, timestamp, reply_to, attachments, sticker_items, emotes).
        Use their media refs with `show_media`. `before` is a message number,
        and a deleted message's still works."""
        return await _host_records(
            "discord.history",
            {"channel": channel, "limit": limit, "before": written(before)},
        )

    async def reveal(self, channel: str, message: str | int) -> Record:
        """Read one message with spoilers visible, without changing later history."""
        return Record(
            await _host_dict(
                "discord.reveal", {"channel": channel, "message": written(message)}
            )
        )

    async def show_media(self, ref: str, *, fps: float | None = None) -> Text:
        """Attach one Discord media ref to the running cell's result, without
        downloading it into Python. Use a ref from a Discord event or history,
        not a URL. fps is for videos and only on models that take it.

        A saved nested cell keeps the attachment on its own result, not its
        caller's. If this cell is full, show the ref again in another cell.
        """
        if _STATE.active_media_cell is None or _STATE.attach_host_media is None:
            raise RuntimeError("this kernel does not support discord media previews")
        cell_id = _STATE.active_media_cell()
        raw = await _host()("discord.show_media", {"cell_id": cell_id, "ref": ref})
        match raw:
            case {
                "receipt": str() as receipt,
                "mime_type": str() as mime_type,
                "width": int() as width,
                "height": int() as height,
                "bytes": int() as size,
            } if not (
                isinstance(width, bool)
                or isinstance(height, bool)
                or isinstance(size, bool)
            ):
                media: HostMedia = {
                    "receipt": receipt,
                    "mime_type": mime_type,
                    "width": width,
                    "height": height,
                    "bytes": size,
                }
            case _:
                raise TypeError(f"invalid host media from discord.show_media: {raw!r}")
        return Text(_STATE.attach_host_media(cell_id, media, fps))

    async def fetch_media(self, ref: str) -> bytes:
        """The bytes of one Discord media ref: an attachment, sticker, or custom
        emoji, at most 20 MiB. Use a ref from a Discord event or history, not a
        URL. Write them before handing them to a tool.

        The host carries a few MiB per reply, so a larger file takes several
        calls.
        """
        pages: builtins.list[bytes] = []
        offset = 0
        while True:
            page = await _host_dict(
                "discord.fetch_media", {"ref": ref, "offset": offset}
            )
            data = page.get("data")
            if not isinstance(data, str):
                raise DiscordError("discord", "the host sent no media bytes")
            pages.append(base64.b64decode(data, validate=True))
            next_offset = page.get("next_offset")
            if next_offset is None:
                return b"".join(pages)
            if not isinstance(next_offset, int):
                raise DiscordError("discord", "the host sent an invalid media offset")
            offset = next_offset

    async def react(self, channel: str, message: str | int, emoji: str) -> None:
        """React to a message number with a unicode emoji, or name:id for a
        custom one."""
        await _host()(
            "discord.react",
            {"channel": channel, "message": str(message), "emoji": emoji},
        )

    async def edit(self, channel: str, message: str | int, text: str) -> None:
        """Replace the text of a message this bot sent, by number.

        At most 2000 characters, since an edit cannot be split. Mentions in
        the new text ping nobody. Attachments stay; to drop one, delete the
        message and send again. Question cards cannot be edited."""
        if not text:
            raise ValueError("edit needs text; use delete to remove a message")
        await _host()(
            "discord.edit",
            {"channel": channel, "message": str(message), "text": text},
        )

    async def delete(self, channel: str, message: str | int) -> None:
        """Delete a message this bot sent, by number, with its attachments. Its
        number then names no message. Deleting a question card leaves its
        question set open."""
        await _host()("discord.delete", {"channel": channel, "message": str(message)})

    async def channels(self) -> builtins.list[Record]:
        """Channels the bot sees: handle, name, guild, delivery, mentions_only."""
        return await _host_records("discord.channels", {})

    async def status(self) -> Record:
        """The bot's name, state, detail, user, owner and invite_url."""
        return Record(await _host_dict("discord.status", {}))


class DiscordError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = scoped_host(api.host, DiscordError)
    _STATE.active_media_cell = api.active_media_cell
    _STATE.attach_host_media = api.attach_host_media
    return {"discord": Discord(), "DiscordError": DiscordError}
