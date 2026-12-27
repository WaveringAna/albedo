"""Text a crash cut off mid-generation is recovered from its spill file.

The provider pauses only after a responsive subscriber has observed its prefix,
so the crash lands while the actor holds a spilled prefix. Capture, leases,
eviction and spill bookkeeping are checked in process by
apps/albedo/test/albedo/observation/active_output_test.gleam and
apps/albedo/test/albedo/records/storage/media/active_output_store_test.gleam, and the
client's reader by test/harness/e2e_support/active_output_reader_test.py.
"""

import base64
import json
import threading
import urllib.parse
from collections.abc import Callable, Iterator
from typing import Any

from harness import (
    ROOT,
    Albedo,
    Provider,
    Reply,
    operation_id,
    text,
    wait_until,
)
from scenario_support._ws_support import EventSocket
from scenario_support.inspect_support import Inspection


def delta(text: str, thinking: bool = False) -> dict[str, Any]:
    return {
        "id": "fixture",
        "choices": [
            {
                "index": 0,
                "delta": {"reasoning_content" if thinking else "content": text},
                "finish_reason": None,
            }
        ],
    }


def reference_text(app: Albedo, reference: dict[str, Any]) -> str:
    pieces = []
    token = None
    while True:
        url = urllib.parse.urlsplit(reference["url"])
        query = urllib.parse.parse_qs(url.query)
        if token is not None:
            query["next"] = [token]
        path = urllib.parse.urlunsplit(
            ("", "", url.path, urllib.parse.urlencode(query, doseq=True), "")
        )
        with app.api(path) as response:
            page = json.load(response)
        for part in page["parts"]:
            if part["field"] == reference["field"]:
                pieces.append(
                    base64.b64decode(part["text"])
                    if part["encoding"] == "base64"
                    else part["text"].encode()
                )
        token = page["next"]
        if token is None:
            return b"".join(pieces).decode()


def active_text(app: Albedo, descriptor: dict[str, Any]) -> str:
    return (
        descriptor["text"]
        if descriptor["text"] is not None
        else reference_text(app, descriptor["reference"])
    )


class ActiveOutputProbe:
    """Inspect actor memory or age a retired lease without advancing wall time."""

    def __init__(self, app: Albedo) -> None:
        source = ROOT / "e2e/fixtures/probes/albedo_active_output_probe.erl"
        self.inspection = Inspection(app, source)

    def call(self, function: str, *arguments: Any) -> Any:
        values = ",".join(f"<<{json.dumps(str(argument))}>>" for argument in arguments)
        return self.inspection.call_json(function, f"[{values}]")


class PausedOutput:
    """One scripted response, with an actor-observed barrier. Its caller sets
    `release` once done with it, failed or not; the provider waits a minute
    for it otherwise."""

    def __init__(
        self,
        app: Albedo,
        provider: Provider,
        chunks: list[str],
        thinking: str = "",
        *,
        session: str | None = None,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self.app, self.prefix, self.thinking = app, "".join(chunks), thinking
        self._clock = clock
        self.suffix = "FINAL_SUFFIX"
        self.release, self.ready, self.observed = (threading.Event() for _ in range(3))
        self.events: list[dict[str, Any]] = []
        self.errors: list[Exception] = []
        self.initial: dict[str, Any] | None = None
        self.first_text_at: float | None = None
        self.prefix_at: float | None = None

        provider.script = lambda _: Reply("text", events=self._response(chunks))
        self.session = session or app.session()
        self.input_id = operation_id()

        self.thread = threading.Thread(target=self._observe, daemon=True)
        self.thread.start()
        assert self.ready.wait(10), "subscriber did not attach"
        app.api(
            f"/sessions/{self.session}/inputs/{self.input_id}",
            {"kind": "message", "text": "generate the fixture"},
            method="PUT",
        ).close()
        assert self.observed.wait(20), "actor did not emit complete prefix"
        self.raise_errors()

    def _response(self, chunks: list[str]) -> Iterator[dict[str, Any]]:
        if self.thinking:
            yield delta(self.thinking, True)
        for chunk in chunks:
            yield delta(chunk)
        if not self.release.wait(60):
            raise AssertionError("paused provider was not released")
        yield delta(self.suffix)
        yield {
            "id": "fixture",
            "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
        }

    def _record_text_prefix(self, part: str, text_chars: int) -> int:
        now = self._clock() if self._clock is not None else None
        self.first_text_at = self.first_text_at or now
        if not self.prefix.startswith(part, text_chars):
            raise AssertionError(f"streamed prefix differs at offset {text_chars}")
        text_chars += len(part)
        if text_chars == len(self.prefix):
            self.prefix_at = now
            self.observed.set()
        return text_chars

    def _consume_batch(
        self, batch: dict[str, Any], text_chars: int
    ) -> tuple[int, bool]:
        if self.initial is None:
            self.initial = batch
            self.ready.set()
        for event in batch["events"]:
            self.events.append(event)
            if event["type"] == "text" and not self.observed.is_set():
                text_chars = self._record_text_prefix(event["data"]["text"], text_chars)
            if event["type"] == "turn_completed":
                return text_chars, True
        return text_chars, False

    def _observe(self) -> None:
        text_chars = 0
        try:
            with EventSocket(self.app) as events:
                events.follow_session("session", self.session)
                while (batch := events.next_batch("session")) is not None:
                    text_chars, done = self._consume_batch(batch, text_chars)
                    if done:
                        return
        except Exception as error:  # noqa: BLE001
            self.errors.append(error)
            self.ready.set()
            self.observed.set()

    def raise_errors(self) -> None:
        """Raise what the subscriber failed with, as it failed."""
        if self.errors:
            raise self.errors[0]

    def snapshot(self) -> dict[str, Any]:
        with self.app.api(f"/sessions/{self.session}?tail=20") as response:
            return json.load(response)

    def finish(self) -> None:
        self.release.set()
        self.app.idle(self.session)
        self.thread.join(10)
        assert not self.thread.is_alive(), "subscriber did not see completion"
        self.raise_errors()
        assert self.events[-1]["type"] == "turn_completed", (
            "stream ended before turn_completed"
        )


def test_crashed_daemon_recovers_spilled_text_output() -> None:
    with (
        Provider(lambda _: Reply("text", value="unused")) as provider,
        Albedo(provider) as app,
    ):
        # Numbered, because a reply that repeats itself is cut off.
        prefix = "".join(f"spilled crash prefix {n} " for n in range(4000))
        paused = PausedOutput(app, provider, [prefix])
        try:
            wait_until(
                lambda: list((app.home / "active-output").glob("*.data")),
                10,
                "spill file was not created",
            )
            provider.script = lambda _: text("resumed reply")
            app.restart(crash=True)
        finally:
            paused.release.set()
        app.idle(paused.session)
        history = app.history(paused.session)
        recovered = next(
            item
            for item in history["items"]
            if item["kind"] == "assistant" and not item["content_complete"]
        )
        ref = recovered["content"][0]["reference"]
        assert ref["bytes"] == len(prefix.encode())
        with app.api(ref["url"]) as response:
            body = json.load(response)
        assert "spilled crash prefix " in json.dumps(body)
        assert list((app.home / "active-output").glob("*.data")) == []
