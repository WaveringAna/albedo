"""Stream one Chrome page into the web client over a 4-byte-framed stdio port.

The daemon starts this script for each viewer connection, with the browser's
CDP endpoint; see robot-docs/browser-view.md. The script is a small CDP client:
it attaches to a page target, starts a JPEG screencast, and maps the viewer's
mouse, keyboard, navigation, and resize commands onto `Input.*` and `Page.*`.
It never sends protocol traffic the client did not ask for.

    python albedo_browser_view.py ws://127.0.0.1:PORT/devtools/browser/...
    ALBEDO_BROWSER_VIEW_ENDPOINT=... python albedo_browser_view.py

Frames, `{packet, 4}` on both sides of stdio:

    out: 0x00 + UTF-8 JSON    a text frame for the client
         0x01 + bytes         a binary frame: 4-byte N, N bytes JSON, JPEG
         0x02 + UTF-8 detail  the browser is gone: the daemon drops its
                              registration, tells the client `closed`, and ends
    in:                       the client's text command, verbatim

Server-to-client text JSON: `ready`, `targets`, `error`, `closed`, `pong`.
Client-to-server text JSON: `ack`, `resize`, `target`, `mouse`, `key`, `text`,
`navigate`, `history`, `reload`, `ping`. Chrome sends its next screencast
frame only after an ack, so this helper acks each frame as it arrives rather
than after the client's round trip. Toward the client, one frame is in flight
until its `ack`; frames that arrive meanwhile replace each other, and the
newest goes out on the ack, so a slow viewer gets fewer frames, never old ones.
"""

import asyncio
import base64
import json
import os
import re
import struct
import sys
import urllib.parse
from collections.abc import Awaitable, Callable, Coroutine
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from albedo_ws import ConnectionClosed, SimpleWebSocketClient

FRAME_TEXT = 0
FRAME_BINARY = 1
FRAME_GONE = 2
MAX_FRAME = 16 * 1024 * 1024
MAX_CANVAS = 2560
MIN_CANVAS = 64
DEFAULT_MAX_WIDTH = 1280
DEFAULT_MAX_HEIGHT = 800
SCREENCAST_QUALITY = 70
CALL_TIMEOUT = 20
BUTTONS = ("none", "left", "middle", "right", "back", "forward")
HOST_NAME = re.compile(r"[A-Za-z0-9._\-]+")


class ConnectionLost(Exception):
    """The browser's connection ended while a command waited."""


class Out:
    """The daemon side of stdio: one framed packet at a time."""

    def __init__(self) -> None:
        self.lock = asyncio.Lock()

    async def text(self, value: dict[str, object]) -> None:
        await self.packet(FRAME_TEXT, json.dumps(value, separators=(",", ":")).encode())

    async def binary(self, payload: bytes) -> None:
        await self.packet(FRAME_BINARY, payload)

    async def packet(self, kind: int, payload: bytes) -> bool:
        frame = struct.pack("!IB", len(payload) + 1, kind) + payload
        async with self.lock:
            view = memoryview(frame)
            while view:
                try:
                    written = os.write(1, view)
                except OSError:
                    return False
                if written <= 0:
                    return False
                view = view[written:]
        return True


def number(value: object, fallback: float) -> float:
    """A finite number the client sent, or `fallback`."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return fallback
    result = float(value)
    if result != result or result in (float("inf"), float("-inf")):
        return fallback
    return result


def integer(value: object, fallback: int) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        return fallback
    return value


def canvas_size(size: object, dpr: object, fallback: int) -> int:
    """A screencast bound in device pixels: the viewer's CSS size at `dpr`."""
    if size is None:
        return fallback
    scaled = round(max(number(size, 1), 1) * max(number(dpr, 1), 0.01))
    return max(MIN_CANVAS, min(MAX_CANVAS, scaled))


class View:
    """One client's view of one browser: a CDP session and a screencast."""

    def __init__(self, ws: SimpleWebSocketClient, out: Out) -> None:
        self.ws = ws
        self.out = out
        self.next_id = 0
        self.pending: dict[int, asyncio.Future[dict[str, object]]] = {}
        self.closed = asyncio.Event()
        # Set when the browser itself went away, as against the viewer leaving.
        self.gone = False
        self.reported = False
        self.switching = asyncio.Lock()
        self.tasks: set[asyncio.Future[object]] = set()
        self.started = False
        self.pages: dict[str, dict[str, str]] = {}
        self.order: list[str] = []
        # Pages some CDP client (the agent's kernel, at first) is attached to.
        self.attached: set[str] = set()
        self.target: str | None = None
        self.session: str | None = None
        self.frame_seq = 0
        # The frame the client has not acked yet, and the newest one waiting
        # behind it.
        self.sent: int | None = None
        self.waiting: tuple[int, bytes] | None = None
        self.max_width = DEFAULT_MAX_WIDTH
        self.max_height = DEFAULT_MAX_HEIGHT

    # ---- talking to the browser -----------------------------------------

    async def send(
        self,
        method: str,
        params: dict[str, object] | None = None,
        session: str | None = None,
    ) -> dict[str, object]:
        """Send one CDP command and wait for its reply, or refuse once closed."""
        self.next_id += 1
        message_id = self.next_id
        future: asyncio.Future[dict[str, object]] = (
            asyncio.get_running_loop().create_future()
        )
        self.pending[message_id] = future
        message: dict[str, object] = {"id": message_id, "method": method}
        if params:
            message["params"] = params
        if session is not None:
            message["sessionId"] = session
        closed = asyncio.create_task(self.closed.wait())
        try:
            await self.ws.send(json.dumps(message))
            await asyncio.wait(
                {future, closed},
                timeout=CALL_TIMEOUT,
                return_when=asyncio.FIRST_COMPLETED,
            )
        except ConnectionClosed as exc:
            self.pending.pop(message_id, None)
            raise ConnectionLost(str(exc)) from exc
        finally:
            closed.cancel()
        if future.done():
            return future.result()
        self.pending.pop(message_id, None)
        future.cancel()
        raise ConnectionLost("the browser did not answer")

    async def call(
        self,
        method: str,
        params: dict[str, object] | None = None,
        session: str | None = None,
    ) -> dict[str, object] | None:
        """`send`, with a failed or refused command reported and swallowed."""
        try:
            reply = await self.send(method, params, session)
        except ConnectionLost:
            return None
        except Exception as exc:  # noqa: BLE001 -- closed socket or refused send is reported to viewer
            await self.error(f"{method} failed: {exc}")
            return None
        error = reply.get("error")
        if error:
            detail = error.get("message") if isinstance(error, dict) else error
            await self.error(f"{method}: {detail}")
            return None
        result = reply.get("result")
        return result if isinstance(result, dict) else {}

    async def error(self, detail: str) -> None:
        await self.out.text({"type": "error", "detail": detail})

    async def announce(self, kind: str = "targets") -> None:
        await self.out.text(
            {"type": kind, "targets": self.targets(), "active": self.target}
        )

    async def report_closed(self, detail: str) -> None:
        """Tell the daemon once that the view ended, and whether the browser
        itself went away (which the daemon must hear before the client can hang
        up, so it is a packet of its own rather than the exit status)."""
        if self.reported:
            return
        self.reported = True
        if self.gone:
            await self.out.packet(FRAME_GONE, detail.encode())
        else:
            await self.out.text({"type": "closed", "detail": detail})

    async def serve(self, incoming: Coroutine[object, object, None]) -> None:
        """Run this view until the browser closes, the client leaves, or it ends."""
        pump = asyncio.create_task(self.pump())
        reader = asyncio.create_task(incoming)
        ended = asyncio.create_task(self.closed.wait())
        try:
            await self.start()
            await asyncio.wait(
                {pump, reader, ended}, return_when=asyncio.FIRST_COMPLETED
            )
        finally:
            for task in (pump, reader, ended, *self.tasks):
                task.cancel()
            await self.report_closed("the browser view ended")
            await self.ws.close()

    # ---- the browser's events -------------------------------------------

    async def pump(self) -> None:
        """Read the browser until it closes; resolve replies, handle events."""
        detail = "the browser view ended"
        try:
            while True:
                raw = await self.ws.recv_message()
                await self.receive(raw)
        except ConnectionClosed as exc:
            detail = f"the browser closed: {exc}"
            self.gone = True
        except Exception as exc:  # noqa: BLE001 -- pump reports any browser transport failure before closing
            detail = f"the browser connection failed: {exc}"
            self.gone = True
        finally:
            # Release callers waiting on a reply before announcing, so nothing
            # waits for a reader this process has stopped being.
            self.closed.set()
            for future in self.pending.values():
                if not future.done():
                    future.cancel()
            self.pending.clear()
            await self.report_closed(detail)

    def _resolve_reply(self, message: dict[str, object]) -> None:
        msg_id = message["id"]
        pending = self.pending.pop(msg_id, None) if isinstance(msg_id, int) else None
        if pending is not None and not pending.done():
            pending.set_result(message)

    async def _dispatch_event(self, message: dict[str, object]) -> None:
        method = message.get("method")
        params = message.get("params")
        if not isinstance(params, dict):
            params = {}
        session = message.get("sessionId")
        if method == "Page.screencastFrame":
            if session == self.session:
                await self.frame(params)
        elif method == "Target.targetCreated":
            self.later(self.created(params))
        elif method == "Target.targetInfoChanged":
            self.later(self.changed(params))
        elif method == "Target.targetDestroyed":
            self.later(self.destroyed(params))

    async def receive(self, raw: str) -> None:
        try:
            message = json.loads(raw)
        except ValueError:
            return
        if not isinstance(message, dict):
            return
        if "id" in message:
            self._resolve_reply(message)
            return
        await self._dispatch_event(message)

    def later(self, work: Coroutine[object, object, object]) -> None:
        """Run a handler beside the reader: a handler that sends a command
        waits for a reply, and only the reader can deliver one."""
        task = asyncio.create_task(work)
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)

    async def frame(self, params: dict[str, object]) -> None:
        data = params.get("data")
        metadata = params.get("metadata")
        if not isinstance(data, str) or not isinstance(metadata, dict):
            return
        if self.target is None:
            return
        try:
            jpeg = base64.b64decode(data, validate=False)
        except ValueError, TypeError:
            return
        # Ack at once so Chrome keeps drawing; the reply comes through the
        # reader this runs on, so it is not awaited here.
        self.later(
            self.call(
                "Page.screencastFrameAck",
                {"sessionId": integer(params.get("sessionId"), 0)},
                session=self.session,
            )
        )
        self.frame_seq += 1
        seq = self.frame_seq
        head = json.dumps(
            {
                "seq": seq,
                "width": metadata.get("deviceWidth", 0),
                "height": metadata.get("deviceHeight", 0),
                "offsetTop": metadata.get("offsetTop", 0),
                "pageScaleFactor": metadata.get("pageScaleFactor", 1),
                "scrollX": metadata.get("scrollOffsetX", 0),
                "scrollY": metadata.get("scrollOffsetY", 0),
                "target": self.target,
            },
            separators=(",", ":"),
        ).encode()
        # The newest frame waits while one is in flight, and until `ready` is
        # out: Chrome can deliver a frame before `start` has announced.
        self.waiting = (seq, struct.pack("!I", len(head)) + head + jpeg)
        if self.started:
            await self.release()

    async def release(self) -> None:
        """Send the frame that waits, unless one is still in flight."""
        if self.sent is None and self.waiting is not None:
            (self.sent, packet), self.waiting = self.waiting, None
            await self.out.binary(packet)

    def best(self) -> str | None:
        """The page most worth showing first: one with an address and a
        controller attached (the agent's), latest first. The order discovery
        reports targets in is not creation order, and a fresh browser keeps an
        idle about:blank tab beside the agent's page."""
        if not self.order:
            return None

        def rank(item: tuple[int, str]) -> tuple[bool, bool, int]:
            index, target_id = item
            url = self.pages[target_id]["url"]
            return (url not in ("", "about:blank"), target_id in self.attached, index)

        return max(enumerate(self.order), key=rank)[1]

    def idle(self, target_id: str | None) -> bool:
        """Whether a shown page is blank, so a page the agent opens next
        should replace it in the view. Attachment cannot tell: this helper is
        attached to whatever it shows."""
        if target_id is None or target_id not in self.pages:
            return True
        return self.pages[target_id]["url"] in ("", "about:blank")

    def targets(self) -> list[dict[str, str]]:
        return [self.pages[target] for target in self.order if target in self.pages]

    def note(self, info: dict[str, object]) -> str | None:
        """Record one page target, answering its id, or None for another kind."""
        if info.get("type") != "page":
            return None
        target_id = info.get("targetId")
        if not isinstance(target_id, str) or not target_id:
            return None
        fresh = target_id not in self.pages
        if info.get("attached"):
            self.attached.add(target_id)
        else:
            self.attached.discard(target_id)
        url = info.get("url")
        title = info.get("title")
        self.pages[target_id] = {
            "id": target_id,
            "url": url if isinstance(url, str) else "",
            "title": title if isinstance(title, str) else "",
        }
        if fresh:
            self.order.append(target_id)
        return target_id

    async def created(self, params: dict[str, object]) -> None:
        info = params.get("targetInfo")
        if not isinstance(info, dict):
            return
        target_id = self.note(info)
        if target_id is None:
            return
        if not self.started:
            # The first announcement is `ready`, once the view is attached.
            return
        if self.target is None or self.idle(self.target):
            # Nothing worth watching: a page that appears becomes the view.
            await self.watch(target_id, activate=False)
            return
        await self.announce()

    async def changed(self, params: dict[str, object]) -> None:
        info = params.get("targetInfo")
        if not isinstance(info, dict):
            return
        target_id = info.get("targetId")
        if not isinstance(target_id, str) or target_id not in self.pages:
            return
        self.note(info)
        if self.started:
            await self.announce()

    async def destroyed(self, params: dict[str, object]) -> None:
        target_id = params.get("targetId")
        if not isinstance(target_id, str) or target_id not in self.pages:
            return
        self.pages.pop(target_id, None)
        self.order = [item for item in self.order if item != target_id]
        if not self.started:
            return
        if target_id == self.target:
            await self.watch(self.best(), activate=False)
            return
        await self.announce()

    # ---- attaching and the screencast ------------------------------------

    async def start(self) -> None:
        await self.call("Target.setDiscoverTargets", {"discover": True})
        # Discovery reports the targets that already exist; asking as well
        # seeds the list even on a browser that reports only new ones.
        reply = await self.call("Target.getTargets") or {}
        target_infos = reply.get("targetInfos")
        if isinstance(target_infos, list):
            for info in target_infos:
                if isinstance(info, dict):
                    self.note(info)
        newest = self.best()
        if newest is None:
            await self.announce("ready")
        else:
            await self.watch(newest, activate=False, kind="ready")
        # Only now may a target event announce itself or a frame go out: the
        # first message is always `ready`.
        self.started = True
        await self.release()

    async def watch(
        self,
        target_id: str | None,
        *,
        activate: bool = True,
        kind: str = "targets",
    ) -> None:
        """Stop the old screencast, attach to `target_id` if any, and announce.

        One switch at a time: target events and client commands both land here.
        """
        async with self.switching:
            await self.leave()
            if target_id is not None:
                if target_id not in self.pages:
                    await self.error("that page is gone")
                elif await self.attach_target(target_id) and activate:
                    await self.call("Target.activateTarget", {"targetId": target_id})
            await self.announce(kind)

    async def attach_target(self, target_id: str) -> bool:
        reply = await self.call(
            "Target.attachToTarget", {"targetId": target_id, "flatten": True}
        )
        if reply is None:
            return False
        session = reply.get("sessionId")
        if not isinstance(session, str) or not session:
            await self.error("this browser would not attach to the page")
            return False
        self.session = session
        self.target = target_id
        await self.call("Page.enable", session=session)
        await self.start_screencast()
        return True

    async def leave(self) -> None:
        """Stop the screencast and detach, keeping the page itself alive."""
        session = self.session
        self.session = None
        self.target = None
        self.sent = None
        self.waiting = None
        if session is None:
            return
        await self.call("Page.stopScreencast", session=session)
        await self.call("Target.detachFromTarget", {"sessionId": session})

    async def start_screencast(self) -> None:
        session = self.session
        if session is None:
            return
        self.sent = None
        self.waiting = None
        await self.call(
            "Page.startScreencast",
            {
                "format": "jpeg",
                "quality": SCREENCAST_QUALITY,
                "maxWidth": self.max_width,
                "maxHeight": self.max_height,
            },
            session=session,
        )

    # ---- the client's commands -------------------------------------------

    async def command(self, payload: bytes) -> None:
        try:
            message = json.loads(payload)
        except ValueError:
            return
        if not isinstance(message, dict):
            return
        kind = message.get("type")
        handler = self.handlers().get(kind) if isinstance(kind, str) else None
        if handler is None:
            await self.error("unsupported browser command")
            return
        await handler(message)

    def handlers(self) -> dict[str, Callable[[dict[str, object]], Awaitable[None]]]:
        return {
            "ack": self.on_ack,
            "resize": self.on_resize,
            "target": self.on_target,
            "mouse": self.on_mouse,
            "key": self.on_key,
            "text": self.on_text,
            "navigate": self.on_navigate,
            "history": self.on_history,
            "reload": self.on_reload,
            "ping": self.on_ping,
        }

    async def send_to_page(
        self, method: str, params: dict[str, object] | None = None
    ) -> None:
        """Send a command to the page in view, if there is one."""
        if self.session is not None:
            await self.call(method, params, session=self.session)

    async def on_ping(self, _message: dict[str, object]) -> None:
        await self.out.text({"type": "pong"})

    async def on_ack(self, message: dict[str, object]) -> None:
        if self.sent is None or integer(message.get("seq"), -1) != self.sent:
            return
        self.sent = None
        await self.release()

    async def on_resize(self, message: dict[str, object]) -> None:
        width = message.get("width")
        height = message.get("height")
        if width is None or height is None:
            return
        dpr = message.get("dpr", 1)
        self.max_width = canvas_size(width, dpr, self.max_width)
        self.max_height = canvas_size(height, dpr, self.max_height)
        async with self.switching:
            session = self.session
            if session is None:
                return
            await self.call("Page.stopScreencast", session=session)
            await self.start_screencast()

    async def on_target(self, message: dict[str, object]) -> None:
        target_id = message.get("id")
        if not isinstance(target_id, str) or not target_id:
            await self.error("a target needs an id")
            return
        await self.watch(target_id)

    async def on_mouse(self, message: dict[str, object]) -> None:
        if self.session is None:
            return
        events = {
            "move": "mouseMoved",
            "down": "mousePressed",
            "up": "mouseReleased",
            "wheel": "mouseWheel",
        }
        event_name = message.get("event")
        kind = events.get(event_name) if isinstance(event_name, str) else None
        if kind is None:
            await self.error("mouse event is move, down, up or wheel")
            return
        button = message.get("button")
        params: dict[str, object] = {
            "type": kind,
            "x": number(message.get("x"), 0),
            "y": number(message.get("y"), 0),
            "modifiers": integer(message.get("modifiers"), 0),
            "button": button if button in BUTTONS else "none",
            "buttons": integer(message.get("buttons"), 0),
            "clickCount": integer(message.get("clickCount"), 0),
        }
        if kind == "mouseWheel":
            params["deltaX"] = number(message.get("deltaX"), 0)
            params["deltaY"] = number(message.get("deltaY"), 0)
        await self.send_to_page("Input.dispatchMouseEvent", params)

    async def on_key(self, message: dict[str, object]) -> None:
        if self.session is None:
            return
        event = message.get("event")
        if event not in ("down", "up"):
            await self.error("key event is down or up")
            return
        text = message.get("text")
        text = text if isinstance(text, str) else ""
        key = message.get("key")
        code = message.get("code")
        params: dict[str, object] = {
            "modifiers": integer(message.get("modifiers"), 0),
            "key": key if isinstance(key, str) else "",
            "code": code if isinstance(code, str) else "",
        }
        key_code = message.get("keyCode")
        if isinstance(key_code, int) and not isinstance(key_code, bool):
            params["windowsVirtualKeyCode"] = key_code
            params["nativeVirtualKeyCode"] = key_code
        if event == "up":
            params["type"] = "keyUp"
        elif text:
            params["type"] = "keyDown"
            params["text"] = text
            params["unmodifiedText"] = text
        else:
            params["type"] = "rawKeyDown"
        await self.send_to_page("Input.dispatchKeyEvent", params)

    async def on_text(self, message: dict[str, object]) -> None:
        text = message.get("text")
        if isinstance(text, str) and text:
            await self.send_to_page("Input.insertText", {"text": text})

    async def on_navigate(self, message: dict[str, object]) -> None:
        url = navigate_url(message.get("url"))
        if url is None:
            await self.error("navigate takes an http(s) address or about:blank")
            return
        await self.send_to_page("Page.navigate", {"url": url})

    async def on_history(self, message: dict[str, object]) -> None:
        session = self.session
        delta = integer(message.get("delta"), 0)
        if delta not in (-1, 1):
            await self.error("history delta is -1 or 1")
            return
        if session is None:
            return
        reply = await self.call("Page.getNavigationHistory", session=session)
        if reply is None:
            return
        entries = reply.get("entries")
        if not isinstance(entries, list):
            return
        wanted = integer(reply.get("currentIndex"), 0) + delta
        if (
            wanted < 0
            or wanted >= len(entries)
            or not isinstance(entries[wanted], dict)
        ):
            return
        await self.call(
            "Page.navigateToHistoryEntry",
            {"entryId": entries[wanted].get("id")},
            session=session,
        )

    async def on_reload(self, _message: dict[str, object]) -> None:
        await self.send_to_page("Page.reload")


def _extract_url_text(value: object) -> str | None:
    if not isinstance(value, str):
        return None
    text = value.strip()
    if (
        not text
        or len(text) > 8192
        or any(character in text for character in " \t\r\n\x00")
    ):
        return None
    return text


def _is_valid_http_url(parts: urllib.parse.SplitResult) -> bool:
    if parts.scheme not in ("http", "https") or "@" in parts.netloc:
        return False
    host = parts.hostname or ""
    if not host or (not HOST_NAME.fullmatch(host) and not parts.netloc.startswith("[")):
        return False
    try:
        port = parts.port
    except ValueError:
        return False
    return port is None or 0 < port < 65536


def navigate_url(value: object) -> str | None:
    """An http(s) address, a bare host made https, or about:blank."""
    text = _extract_url_text(value)
    if text is None or text == "about:blank":
        return text
    url = text if "://" in text else "https://" + text
    try:
        parts = urllib.parse.urlsplit(url)
    except ValueError:
        return None
    return url if _is_valid_http_url(parts) else None


async def commands(view: View) -> None:
    """Forward the client's framed commands from stdin until it ends."""
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=MAX_FRAME)
    protocol = asyncio.StreamReaderProtocol(reader)
    try:
        pipe = os.fdopen(0, "rb", buffering=0)
        await loop.connect_read_pipe(lambda: protocol, pipe)
    except OSError, ValueError:
        return
    while True:
        try:
            header = await reader.readexactly(4)
        except asyncio.IncompleteReadError, ConnectionResetError:
            return
        (length,) = struct.unpack("!I", header)
        if length == 0 or length > MAX_FRAME:
            return
        try:
            payload = await reader.readexactly(length)
        except asyncio.IncompleteReadError, ConnectionResetError:
            return
        await view.command(payload)


def endpoint_from(arguments: list[str]) -> str:
    if len(arguments) > 1 and arguments[1].strip():
        return arguments[1].strip()
    return os.environ.get("ALBEDO_BROWSER_VIEW_ENDPOINT", "").strip()


async def run(arguments: list[str]) -> int:
    out = Out()
    endpoint = endpoint_from(arguments)
    if not endpoint:
        await out.text({"type": "closed", "detail": "no browser endpoint given"})
        return 0
    try:
        ws = await SimpleWebSocketClient.connect(
            endpoint, timeout=10, max_message_bytes=MAX_FRAME
        )
    except Exception as exc:  # noqa: BLE001 -- report any browser connect failure as FRAME_GONE
        await out.packet(FRAME_GONE, f"could not reach the browser: {exc}".encode())
        return 0
    view = View(ws, out)
    await view.serve(commands(view))
    return 0


def main() -> int:
    try:
        return asyncio.run(run(sys.argv))
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    sys.exit(main())
