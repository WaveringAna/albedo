"""Drive ordered Photon replay and commands on the daemon-owned helper port."""

import asyncio
import io
import json
import os
import stat
import sys
from collections.abc import AsyncIterator, Awaitable, Mapping
from contextlib import aclosing
from dataclasses import dataclass
from pathlib import Path

from photon.content import Incoming, dump, event_frame, format_message, incoming
from photon.spectrum import connect
from photon.wire import Client, Message, RpcError, field

TAPBACKS = frozendict(
    {"❤": 0, "❤️": 0, "👍": 1, "👎": 2, "😂": 3, "‼": 4, "‼️": 4, "❓": 5}
)
EMOJI = frozenset(Path(__file__).with_name("rgi-emoji.txt").read_text().splitlines())
MAX_ATTACHMENT_BYTES = 25 * 1024 * 1024
UPLOAD_TIMEOUT_SECONDS = 120.0
SEND_ATTACHMENT_TIMEOUT_SECONDS = 30.0
SEND_OPS = frozenset({"send", "reply", "react", "send_attachment", "reply_attachment"})


def sequence(value: object) -> bool:
    return type(value) is int and 0 <= value < 2**53


def _build_react_payload(chat: str, c: Mapping[str, object]) -> bytes | None:
    emoji = c["emoji"]
    if not isinstance(emoji, str) or (emoji not in TAPBACKS and emoji not in EMOJI):
        return None
    guid = str(c["guid"])
    kind = TAPBACKS.get(emoji, 6)
    reaction = field(1, kind) + (field(2, emoji) if kind == 6 else b"")
    return (
        field(1, field(1, chat) + field(2, guid))
        + field(2, reaction)
        + field(3, 1)
        + field(100, "albedo-photon-tapback-" + guid)
    )


def _build_text_payload(chat: str, c: Mapping[str, object]) -> bytes:
    text, spans = format_message(str(c["text"]))
    payload = (
        field(1, chat) + field(2, text) + spans + field(100, str(c["idempotencyKey"]))
    )
    if c["op"] == "reply" and c.get("thread") is True:
        payload += field(3, field(1, str(c["guid"])))
    return payload


def build_upload_attachment_payload(filename: str, data: bytes) -> bytes:
    """Encode UploadAttachmentRequest (tag 1: file_name, tag 2: data)."""
    return field(1, filename) + field(2, data)


def build_send_attachment_payload(
    chat: str,
    attachment_guid: str,
    filename: str,
    *,
    idempotency_key: str,
    reply_to_guid: str | None = None,
    is_audio_message: bool = False,
) -> bytes:
    """Encode SendAttachmentMessageRequest referencing an uploaded attachment GUID."""
    attachment = field(2, attachment_guid) + field(3, filename)
    payload = field(1, chat) + field(2, attachment)
    if reply_to_guid:
        payload += field(3, field(1, reply_to_guid))
    if is_audio_message:
        payload += field(5, 1)
    return payload + field(100, idempotency_key)


def _read_attachment_file(path: str) -> bytes:
    descriptor = os.open(path, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0))
    with os.fdopen(descriptor, "rb") as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("not a regular file")
        if info.st_size <= 0 or info.st_size > MAX_ATTACHMENT_BYTES:
            raise ValueError("invalid attachment size")
        data = handle.read(MAX_ATTACHMENT_BYTES + 1)
    if not data or len(data) > MAX_ATTACHMENT_BYTES:
        raise ValueError("invalid attachment size")
    return data


async def _upload_attachment(
    client: Client, filename: str, data: bytes
) -> tuple[str | None, str | None]:
    try:
        uploaded = await client.unary(
            "AttachmentService/UploadAttachment",
            build_upload_attachment_payload(filename, data),
            seconds=UPLOAD_TIMEOUT_SECONDS,
        )
        attachment_guid = uploaded.nested(1).text(1)
        if not attachment_guid:
            raise ValueError("missing attachment guid")
    except RpcError as exc:
        return None, exc.code
    except TimeoutError:
        return None, "timeout"
    except Exception:  # noqa: BLE001 -- upload precedes any message send.
        return None, "transportError"
    return attachment_guid, None


async def _send_attachment(
    client: Client, chat: str, c: Mapping[str, object]
) -> dict[str, object]:
    filename = str(c["filename"])
    try:
        data = await asyncio.to_thread(_read_attachment_file, str(c["path"]))
    except OSError, ValueError:
        return {"ok": True, "result": {"upload_failed": "could not read staged file"}}
    attachment_guid, upload_error = await _upload_attachment(client, filename, data)
    if upload_error is not None or attachment_guid is None:
        return {"ok": True, "result": {"upload_failed": upload_error or "uploadFailed"}}
    reply_to = (
        str(c["guid"])
        if c["op"] == "reply_attachment" and c.get("thread") is True
        else None
    )
    payload = build_send_attachment_payload(
        chat,
        attachment_guid,
        filename,
        idempotency_key=str(c["idempotencyKey"]),
        reply_to_guid=reply_to,
        is_audio_message=c.get("isAudioMessage") is True,
    )
    sent = client.unary(
        "MessageService/SendAttachmentMessage",
        payload,
        seconds=SEND_ATTACHMENT_TIMEOUT_SECONDS,
    )
    return await _deliver(sent, refusable=True)


async def _deliver(sent: Awaitable[Message], *, refusable: bool) -> dict[str, object]:
    """The outcome of one send: only a receipt or a refusal is certain."""
    try:
        guid = (await sent).nested(1).text(1)
        if not guid:
            raise ValueError("missing receipt")
    except RpcError as exc:
        if refusable and exc.refused():
            return {"ok": True, "result": {"refused": exc.code}}
    except Exception:  # noqa: BLE001, S110 -- transport failures may follow delivery.
        pass
    else:
        return {"ok": True, "result": guid}
    return {"ok": False, "error": "Photon delivery is uncertain; check Messages"}


async def send(client: Client, chat: str, c: Mapping[str, object]) -> dict[str, object]:
    op = c["op"]
    if op in {"send_attachment", "reply_attachment"}:
        return await _send_attachment(client, chat, c)
    if op != "react":
        payload = _build_text_payload(chat, c)
        return await _deliver(
            client.unary("MessageService/SendTextMessage", payload), refusable=True
        )
    payload = _build_react_payload(chat, c)
    if payload is None:
        return {"ok": False, "error": "Tapback needs a single emoji"}
    return await _deliver(
        client.unary("MessageService/SetReaction", payload), refusable=False
    )


async def _next_replay_event(events: AsyncIterator[Message]) -> Message:
    async with asyncio.timeout(15):
        event = await anext(events)
        while 99 in event.fields:
            event = await anext(events)
    return event


def _created_ns(msg: Message) -> int:
    stamp = msg.nested(10)
    return stamp.number(1) * 1_000_000_000 + stamp.number(2)


@dataclass
class PendingLink:
    sequence: int
    message: Incoming
    created_ns: int

    def matches(self, msg: Message) -> bool:
        # Apple's raw reply_to_guid can also point to an unrelated earlier row.
        return (
            self.created_ns > 0
            and 0 <= _created_ns(msg) - self.created_ns <= 1_000_000_000
            and msg.text(73) == self.message["guid"]
            and not msg.text(74)
        )

    def combine(self, msg: Message, caption: Incoming) -> Incoming | None:
        if not self.matches(msg):
            return None
        return Incoming(
            guid=caption["guid"],
            text=self.message["text"] + "\n" + caption["text"],
            images=caption["images"],
        )


def _validate_send_command(c: Mapping[str, object]) -> None:
    op = c["op"]
    if op in {"react", "reply", "reply_attachment"} and not c.get("guid"):
        raise ValueError("missing message target")
    if op in {"send", "reply"}:
        text = c.get("text")
        if not c.get("idempotencyKey") or not isinstance(text, str) or not text.strip():
            raise ValueError("invalid send")
    elif op in {"send_attachment", "reply_attachment"}:
        path = c.get("path")
        filename = c.get("filename")
        if (
            not c.get("idempotencyKey")
            or not isinstance(path, str)
            or not path.strip()
            or not isinstance(filename, str)
            or not filename.strip()
        ):
            raise ValueError("invalid attachment send")


class Session:
    def __init__(self, client: Client, chat: str, limits: dict[str, int]) -> None:
        self.client = client
        self.chat = chat
        self.limits = limits
        self.link: PendingLink | None = None
        self.waiting: int | None = None
        self.ack = asyncio.Event()
        self.actions: asyncio.Queue[dict[str, object] | None] = asyncio.Queue()
        self.sends: asyncio.Queue[Mapping[str, object] | None] = asyncio.Queue()

    async def publish(self, cursor: int, msg: Incoming | None) -> None:
        self.waiting = cursor
        self.ack.clear()
        print(event_frame(cursor, msg, self.limits), flush=True)
        await asyncio.wait_for(self.ack.wait(), 300)
        self.waiting = None

    async def _receive(self, seq: int, event: Message, recipient: str) -> None:
        change = event.nested(10)
        msg = change.nested(10).nested(1)
        text = await incoming(self.client, change, msg, self.chat, recipient)
        if self.link is not None:
            if text is None:
                return  # Keep the durable checkpoint before the pending link.
            link = self.link
            self.link = None
            if (combined := link.combine(msg, text)) is not None:
                await self.publish(seq, combined)
                return
            await self.publish(link.sequence, link.message)
        if (
            text is not None
            and not text["images"]
            and msg.nested(2).text(5) == "com.apple.messages.URLBalloonProvider"
        ):
            self.link = PendingLink(seq, text, _created_ns(msg))
        else:
            await self.publish(seq, text)

    async def _finish_catch_up(
        self,
        event: Message,
        cursor: int | None,
        previous: int | None,
        prior_link: PendingLink | None,
    ) -> int:
        head = event.nested(20).number(1)
        if not sequence(head) or head < (previous or 0):
            raise ValueError("invalid replay head")
        if self.link is not None:
            if self.link is prior_link:
                await self.publish(head, self.link.message)
                self.link = None
        elif cursor is None or previous != head:
            await self.publish(head, None)
        return head

    async def _catch_up_once(self, recipient: str, cursor: int | None) -> int:
        prior_link = self.link
        previous = cursor
        request = b"" if cursor is None else field(1, cursor)
        async with aclosing(
            self.client.stream("EventService/CatchUpEvents", request)
        ) as events:
            while True:
                event = await _next_replay_event(events)
                if 20 in event.fields:
                    return await self._finish_catch_up(
                        event, cursor, previous, prior_link
                    )
                seq = event.number(1, -1)
                if not sequence(seq) or (previous is not None and seq <= previous):
                    raise ValueError("invalid replay order")
                previous = seq
                if cursor is not None:
                    await self._receive(seq, event, recipient)

    async def replay(
        self, recipient: str, cursor: int | None, assigned: str | None
    ) -> None:
        ready = False
        while True:
            cursor = await self._catch_up_once(recipient, cursor)
            if not ready:
                print(dump({"type": "ready", "line": assigned}), flush=True)
                ready = True
            await asyncio.sleep(2)

    async def act(self) -> None:
        while (command := await self.actions.get()) is not None:
            name = command["action"]
            method = "MarkChatRead" if name == "read" else "SetTyping"
            payload = field(1, self.chat)
            if name == "typing":
                payload += field(2, int(command.get("on") is True))
            try:
                await self.client.unary("ChatService/" + method, payload)
            except Exception:  # noqa: BLE001 -- actions are best effort.
                print("Photon chat action failed:", name, file=sys.stderr)

    async def _handle_send(self, c: Mapping[str, object]) -> None:
        print(
            dump(
                {
                    "type": "reply",
                    "id": c["id"],
                    **await send(self.client, self.chat, c),
                }
            ),
            flush=True,
        )

    async def process_sends(self) -> None:
        while (command := await self.sends.get()) is not None:
            await self._handle_send(command)

    async def commands(self, reader: asyncio.StreamReader) -> None:
        while line := await reader.readline():
            c = json.loads(line)
            op = c["op"]
            if op == "ack" and c["sequence"] == self.waiting:
                self.ack.set()
            elif op == "action" and c["action"] in ("read", "typing"):
                self.actions.put_nowait(c)
            elif op in SEND_OPS and sequence(c["id"]):
                _validate_send_command(c)
                self.sends.put_nowait(c)
            else:
                raise ValueError("invalid daemon command")

    async def serve(
        self,
        recipient: str,
        cursor: int | None,
        assigned: str | None,
        reader: asyncio.StreamReader,
    ) -> None:
        actions = asyncio.create_task(self.act())
        tasks = [
            asyncio.create_task(self.replay(recipient, cursor, assigned)),
            asyncio.create_task(self.commands(reader)),
            asyncio.create_task(self.process_sends()),
        ]
        try:
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            self.actions.put_nowait(None)
            await actions


def _read_start_frame() -> tuple[int | None, dict[str, int]] | None:
    # Read the start line before attaching the pipe so an empty smoke-test
    # stdin (which may be /dev/null) also exits cleanly.
    with io.FileIO(sys.stdin.fileno(), closefd=False) as stdin:
        first = stdin.readline()
    if not first:
        return None
    start = json.loads(first)
    cursor = start["sequence"]
    limits = start["limits"]
    if (
        start["op"] != "start"
        or (cursor is not None and not sequence(cursor))
        or any(
            not sequence(limits[k]) or not limits[k] for k in ("frame", "text", "guid")
        )
    ):
        raise ValueError("invalid start frame")
    return cursor, limits


async def _ensure_chat(client: Client, chat: str, recipient: str) -> str:
    if chat:
        return chat
    created = (
        await client.unary("ChatService/CreateChat", field(1, recipient) + field(2, 1))
    ).nested(1)
    chat = created.text(1)
    if not chat or created.number(5) or created.number(6) != 1:
        raise ValueError("recipient needs a direct iMessage chat")
    return chat


async def run() -> None:
    frame = _read_start_frame()
    if frame is None:
        return
    cursor, limits = frame
    recipient = os.environ["PHOTON_RECIPIENT"]
    client, chat, assigned = await connect(recipient)
    chat = await _ensure_chat(client, chat, recipient)
    reader = asyncio.StreamReader(limit=limits["frame"])
    transport, _ = await asyncio.get_running_loop().connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer
    )
    session = Session(client, chat, limits)
    try:
        await session.serve(recipient, cursor, assigned, reader)
    finally:
        transport.close()
