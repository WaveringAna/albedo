"""One daemon uses another's models through its proxy.

The wire, the chain rule and the proxy's own replay are checked in process
(extensions/albedo_proxy/test, apps/albedo/test/albedo/assembly/composition/
albedo_proxy_test.gleam, model_loop/kept_thread_test.gleam and
session/kept_conversation_test.gleam). Only two real daemons show what they
save together: that a long session sends a little per turn, across restarts of
either side, and that it recovers when the far side forgets. A relay between
them records and measures every request, and holds bodies to a limit as
`albedo proxy --max-request-bytes` does.
"""

import base64
import http.client
import http.server
import json
import random
import sqlite3
import struct
import threading
import zlib
from collections.abc import Generator
from compression import zstd
from contextlib import closing, contextmanager
from dataclasses import dataclass
from typing import Any, override

from harness import DEFAULT_EXTENSIONS, Albedo, Daemon, Provider, operation_id, text

FAR_MODEL = "far/fixture-model"


@dataclass
class Sent:
    """One model request the near daemon sent: its size as sent, and its body."""

    size: int
    body: dict[str, Any]

    @property
    def chained(self) -> bool:
        return self.body.get("previous_response_id") is not None


class Relay:
    """Passes requests to the far daemon's proxy routes under its own token."""

    def __init__(self) -> None:
        self.far: Daemon | None = None
        self.limit: int | None = None
        self.sent: list[Sent] = []
        relay = self

        class Handler(http.server.BaseHTTPRequestHandler):
            @override
            def log_message(self, format: str, *args: Any) -> None:
                pass

            def do_GET(self) -> None:
                relay.forward(self, None)

            def do_POST(self) -> None:
                relay.forward(
                    self, self.rfile.read(int(self.headers["Content-Length"]))
                )

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def forward(
        self, handler: http.server.BaseHTTPRequestHandler, raw: bytes | None
    ) -> None:
        body = raw
        if raw is not None:
            coded = handler.headers.get("Content-Encoding") == "zstd"
            body = zstd.decompress(raw) if coded else raw
            self.sent.append(Sent(len(raw), json.loads(body)))
        if body is not None and self.limit is not None and len(body) > self.limit:
            refusal = {
                "type": "error",
                "error": {
                    "type": "request_too_large",
                    "message": f"request body exceeds {self.limit} bytes",
                },
            }
            self.answer(handler, 413, "application/json", json.dumps(refusal).encode())
            return
        if self.far is None or self.far.connection is None:
            self.answer(handler, 502, "text/plain", b"no far daemon")
            return
        host, port = self.far.base.removeprefix("http://").split(":")
        connection = http.client.HTTPConnection(host, int(port), timeout=60)
        try:
            connection.request(
                handler.command,
                "/extensions/proxy" + handler.path,
                body,
                {
                    "Authorization": "Bearer " + self.far.connection["token"],
                    "Content-Type": "application/json",
                },
            )
            response = connection.getresponse()
            content_type = response.headers.get("Content-Type", "text/plain")
            self.answer(handler, response.status, content_type, response.read())
        finally:
            connection.close()

    @staticmethod
    def answer(
        handler: http.server.BaseHTTPRequestHandler,
        status: int,
        content_type: str,
        body: bytes,
    ) -> None:
        handler.send_response(status)
        handler.send_header("Content-Type", content_type)
        handler.send_header("Content-Length", str(len(body)))
        handler.end_headers()
        handler.wfile.write(body)

    def turns(self) -> list[Sent]:
        """The requests that asked the far daemon to keep the conversation."""
        return [sent for sent in self.sent if sent.body.get("store")]


def noise_png(seed: int, edge: int = 320) -> str:
    """A picture that does not compress, about 300 kB, as base64."""
    pixels = random.Random(seed)
    rows = b"".join(b"\x00" + pixels.randbytes(edge * 3) for _ in range(edge))

    def chunk(kind: bytes, data: bytes) -> bytes:
        checked = kind + data
        return (
            struct.pack(">I", len(data))
            + checked
            + struct.pack(">I", zlib.crc32(checked))
        )

    header = struct.pack(">IIBBBBB", edge, edge, 8, 2, 0, 0, 0)
    return base64.b64encode(
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", header)
        + chunk(b"IDAT", zlib.compress(rows, 1))
        + chunk(b"IEND", b"")
    ).decode()


@contextmanager
def linked() -> Generator[tuple[Albedo, Relay, Daemon, Provider]]:
    """A near daemon whose only provider is a far daemon's proxy."""
    relay = Relay()
    upstream = Provider(lambda request: text("noted"))
    far_config = {
        "providers": {
            "far": {
                "extension": "openai",
                "baseUrl": upstream.url,
                "apiKey": "fixture-key",
                "model": "fixture-model",
                "protocol": "responses",
            }
        },
        "active": "far",
    }

    def prepare_far(far: Daemon) -> None:
        (far.home / "config.json").write_text(json.dumps(far_config))
        (far.home / "extensions.json").write_text(json.dumps(DEFAULT_EXTENSIONS))

    near = {
        "albedo": {
            "extension": "albedo-proxy",
            "baseUrl": relay.url,
            "apiKey": "relay-key",
            "model": FAR_MODEL,
            "protocol": "responses",
        }
    }
    try:
        with upstream, Albedo(providers=near) as app:
            relay.far = app.peer("far", prepare_far)
            yield app, relay, relay.far, upstream
    finally:
        relay.server.shutdown()
        relay.server.server_close()


def say(app: Albedo, session: str, words: str, *pictures: str) -> None:
    images = [{"mime_type": "image/png", "data": data} for data in pictures]
    app.api(
        f"/sessions/{session}/inputs/{operation_id()}",
        {"kind": "message", "text": words, **({"images": images} if images else {})},
        method="PUT",
    ).close()
    app.idle(session)


def forget(far: Daemon) -> None:
    """Drops every response the far daemon kept, as an expiry would."""

    def drop() -> None:
        with closing(sqlite3.connect(far.home / "albedo.sqlite")) as db, db:
            db.execute("DELETE FROM proxy_responses")

    far.restart(prepare=drop)


def test_a_session_sends_only_what_is_new() -> None:
    with linked() as (app, relay, far, upstream):
        session = app.session()
        say(app, session, "remember " + random.Random(1).randbytes(100_000).hex())
        opening = relay.turns()[-1]
        assert not opening.chained

        picture = noise_png(1)
        say(app, session, "look", picture)
        say(app, session, "and?")
        shown, after = relay.turns()[-2:]
        assert shown.chained and shown.size > len(picture)
        assert after.chained and after.size < opening.size / 10

        # Either side restarts, and the chain goes on.
        app.restart()
        say(app, session, "still there?")
        far.restart()
        say(app, session, "and now?")
        assert all(sent.chained for sent in relay.turns()[-2:])
        assert max(sent.size for sent in relay.turns()[-2:]) < opening.size / 10

        # The model still reads all of it.
        read = json.dumps(upstream.requests[-1]["request"])
        assert "remember" in read and picture in read and "and now?" in read

        # Nothing but the session's own turns is kept.
        others = [sent for sent in relay.sent if not sent.body.get("store")]
        assert not any(sent.chained for sent in others)


def test_a_fold_and_a_forgotten_chain_start_over_once() -> None:
    with linked() as (app, relay, far, upstream):
        session = app.session()
        for number in range(4):
            say(app, session, f"message {number}")
        app.compact(session)
        say(app, session, "after the fold")
        say(app, session, "and on")
        assert [sent.chained for sent in relay.turns()[-2:]] == [False, True]

        forget(far)
        before, answered = len(relay.turns()), len(upstream.requests)
        say(app, session, "who am i")
        # The refused continuation, the whole history, and one model call.
        assert [sent.chained for sent in relay.turns()[before:]] == [True, False]
        assert len(upstream.requests) == answered + 1
        assert "after the fold" in json.dumps(upstream.requests[-1]["request"])
        say(app, session, "good")
        assert relay.turns()[-1].chained


def test_a_forgotten_history_over_the_limit_names_shake() -> None:
    """Each message fits, but the history they grew into does not, which a
    chain hides until it has to be sent whole."""
    with linked() as (app, relay, far, upstream):
        relay.limit = 1_000_000
        session = app.session()
        for number in range(6):
            say(app, session, f"picture {number}", noise_png(number))
        assert all(sent.chained for sent in relay.turns()[1:])
        assert "/shake" not in json.dumps(app.history(session))

        forget(far)
        before, answered = len(relay.sent), len(upstream.requests)
        say(app, session, "what did you see")
        assert "/shake" in json.dumps(app.history(session))
        assert len(upstream.requests) == answered
        # The continuation, the whole history and a summary: nothing repeats.
        assert len(relay.sent) - before <= 4

        app.api(f"/sessions/{session}/media/shake", {"media": "all"}).close()
        say(app, session, "carry on")
        assert len(upstream.requests) == answered + 1
        say(app, session, "good")
        assert relay.turns()[-1].chained
