"""A reader that stops reading cannot hold up publication or other readers.

The bounded queues and wake rule behind this are checked exactly in
apps/albedo/test/albedo/observation/bus_queues_test.gleam. What only the
assembled daemon shows is the socket: a client whose event socket follows a
session and the session list, then stops reading while a long answer streams,
must not block the session's turn or another socket's responsive list follow,
and a reconnect from the stalled cursor resets onto durable history rather
than replaying a gap.
"""

import json
import threading
from contextlib import ExitStack
from typing import Any

from harness import Albedo, Provider, Reply, latest_user, text
from scenario_support._ws_support import EventSocket

# Numbered, because a reply that repeats itself is cut off.
LONG_ANSWER = "".join(f"session pressure {n} " for n in range(200000))
SHORT_ANSWER = "model completed under pressure"


def script(request: dict[str, Any]) -> Reply:
    if "long" in latest_user(request):
        return text(LONG_ANSWER, delay=0.002)
    return text(SHORT_ANSWER)


def test_stalled_readers_block_neither_the_turn_nor_a_responsive_reader() -> None:
    reply = Provider(script)
    reply.chunk_size = 4096
    with reply as provider, Albedo(provider) as app, ExitStack() as cleanup:
        loud, quiet = app.session(), app.session()
        before = app.stream_page(loud)
        # Read only the first batch of each follow, then leave all later
        # socket data unread.
        stalled = cleanup.enter_context(EventSocket(app, receive_buffer=1024))
        stalled.follow_session("loud", loud)
        stalled.batch("loud")
        stalled.follow_sessions("list")
        stalled.batch("list")
        ready = threading.Event()
        completed = threading.Event()

        def consume() -> None:
            with EventSocket(app) as events:
                events.follow_sessions("list")
                while (batch := events.next_batch("list")) is not None:
                    ready.set()
                    for event in batch["events"]:
                        if (
                            event["type"] == "activity"
                            and event["data"]["session_id"] == quiet
                            and any(
                                row["text"] == SHORT_ANSWER
                                for row in event["data"]["activity"]["lines"]
                            )
                        ):
                            completed.set()
                            return

        threading.Thread(target=consume, daemon=True).start()
        assert ready.wait(5), "responsive feed never subscribed"
        app.prompt(loud, "a long durable prompt under pressure").close()
        app.prompt(quiet, "short").close()
        app.idle(quiet)
        assert completed.wait(10), "responsive feed lost model completion"
        app.idle(loud)
        recovered = app.stream_page(loud, before, tail=2)
        assert recovered["generation"] == before["generation"]
        assert recovered["events"][0]["type"] == "reset"
        assert len(json.dumps(recovered).encode()) <= 1048576
        # The reset carries the newest history; the prompt sits on the page
        # before it, behind the long answer.
        snapshot = recovered["snapshot"]
        assert snapshot["history"]["older"] is not None
        earliest = min(entry["position"] for entry in snapshot["history"]["items"])
        with app.api(f"/sessions/{loud}/history?before={earliest}&limit=2") as response:
            history = json.load(response)
        assert "a long durable prompt under pressure" in [
            part["text"]
            for entry in history["items"]
            if entry["kind"] == "user"
            for part in entry["content"]
            if part["kind"] == "text"
        ]
