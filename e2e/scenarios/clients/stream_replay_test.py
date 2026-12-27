"""A client rebuilds the durable transcript from the session stream across
daemon restarts.

Generated operation sequences prompt turns, attach readers from the client's
cursor, an earlier saved cursor, a JSON snapshot's cursor, or a bogus one,
keep a reader live across turns, and crash or gracefully restart the daemon in
place. After every catch-up, the transcript the client rebuilt (a reset's
history followed by the ``message`` events it applied) must equal the model's
list of turns: no lost turn, no duplicate, no reordering. Incremental batches
must continue the cursor's sequence contiguously, and a cursor from a previous
daemon process must get a reset onto a new generation, never a replay.

Replay within one actor, a replaced actor's cursor, an evicted cursor and a
reset that cannot read history are checked in process by
apps/albedo/test/albedo/session/history/stream_replay_test.gleam. Only a real daemon
restart shows the generation changing across processes, and only the real
listener shows what a reconnecting client receives on the socket.
"""

import json
from dataclasses import dataclass, field
from typing import Any

from hypothesis import example, given, settings
from hypothesis import strategies as st

import hypothesis_profiles
from harness import Albedo, Provider, latest_user, text
from scenario_support._ws_support import EventSocket

BASE64URL = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"


@dataclass(frozen=True)
class Turn:
    """Prompt one turn and wait for the session to settle."""


@dataclass(frozen=True)
class Connect:
    """Attach from the client's own cursor; keep reading live if ``live``."""

    live: bool


@dataclass(frozen=True)
class Rewind:
    """Attach from the cursor saved ``back`` checkpoints ago, with the
    transcript the client had rebuilt at that point."""

    back: int
    live: bool


@dataclass(frozen=True)
class Bogus:
    """Attach with a cursor this session never issued: a foreign
    ``generation``, or with None the current generation ``sequence`` past
    where it has reached."""

    generation: str | None
    sequence: int


@dataclass(frozen=True)
class Snapshot:
    """Install a JSON session snapshot and its cursor, as a client may before
    watching."""


@dataclass(frozen=True)
class Restart:
    """Replace the daemon process under the same home."""

    crash: bool


type Op = Turn | Connect | Rewind | Bogus | Snapshot | Restart

OPS = st.lists(
    st.one_of(
        # Turns are cheap and give replay something to carry; restarts are
        # the expensive operation.
        st.just(Turn()),
        st.just(Turn()),
        st.builds(Connect, st.booleans()),
        st.builds(Rewind, st.integers(0, 8), st.booleans()),
        st.builds(
            Bogus,
            st.none() | st.text(BASE64URL, min_size=22, max_size=22),
            st.integers(0, 1 << 20),
        ),
        st.just(Snapshot()),
        st.builds(Restart, st.booleans()),
    ),
    max_size=8,
)


@dataclass(frozen=True)
class Cursor:
    generation: str
    sequence: int
    # The daemon process that issued it: each restart starts a new epoch.
    epoch: int


@dataclass
class Checkpoint:
    cursor: Cursor
    entries: list[dict[str, Any]]


def project(entries: list[dict[str, Any]]) -> list[tuple[str, str]]:
    return [
        (
            entry["kind"],
            "".join(
                part["text"] for part in entry["content"] if part["kind"] == "text"
            ),
        )
        for entry in entries
    ]


class Reader:
    """One session follow on its own event socket, read batch by batch."""

    def __init__(self, app: Albedo, session: str, after: Cursor | None) -> None:
        self.socket = EventSocket(app)
        try:
            self.socket.follow_session(
                "session",
                session,
                after=None if after is None else (after.generation, after.sequence),
            )
        except BaseException:
            self.socket.close()
            raise

    def batch(self) -> dict[str, Any]:
        return self.socket.batch("session")

    def next(self) -> dict[str, Any] | None:
        """The next batch, or None once the daemon has ended the follow."""
        return self.socket.next_batch("session")

    def close(self) -> None:
        self.socket.close()


@dataclass
class Client:
    """What a stream consumer keeps: a rebuilt transcript and its cursor."""

    entries: list[dict[str, Any]] = field(default_factory=list)
    cursor: Cursor | None = None
    reader: Reader | None = None
    checkpoints: list[Checkpoint] = field(default_factory=list)


@dataclass
class Coverage:
    replays: int = 0
    generation_resets: int = 0
    live_batches: int = 0


class Replay:
    """Runs operation sequences against one daemon and checks each rebuild
    against the model of what the session holds."""

    def __init__(self, app: Albedo) -> None:
        self.app = app
        self.epoch = 0
        self.coverage = Coverage()

    def run_sequence(self, ops: list[Op]) -> None:
        app = self.app
        self.session = app.session()
        self.turns = 0
        self.generations: dict[str, int] = {}
        client = self.client = Client()
        try:
            for op in ops:
                self.step(op)
            # Every sequence ends with a reconnect that must rebuild it all.
            self.step(Connect(False))
        finally:
            if client.reader is not None:
                client.reader.close()

    def model(self) -> list[tuple[str, str]]:
        return [
            item
            for turn in range(1, self.turns + 1)
            for item in (
                ("user", f"turn {turn}"),
                ("assistant", answer(f"turn {turn}")),
            )
        ]

    def current(self) -> Cursor:
        with self.app.api(f"/sessions/{self.session}?tail=0") as response:
            cursor = json.load(response)["cursor"]
        return Cursor(cursor["generation"], cursor["sequence"], self.epoch)

    def step(self, op: Op) -> None:
        client = self.client
        match op:
            case Turn():
                self.turns += 1
                self.app.prompt(self.session, f"turn {self.turns}").close()
                self.app.idle(self.session)
                if client.reader is not None:
                    self.catch_up(client.reader, live=True)
            case Connect(live):
                self.attach(client.cursor, client.entries, live)
            case Rewind(back, live):
                if client.checkpoints:
                    saved = client.checkpoints[-1 - back % len(client.checkpoints)]
                    self.attach(saved.cursor, list(saved.entries), live)
                else:
                    self.attach(None, [], live)
            case Bogus(generation, sequence):
                self._step_bogus(generation, sequence)
            case Snapshot():
                self._step_snapshot()
            case Restart(crash):
                self.app.restart(crash=crash)
                if client.reader is not None:
                    # A live reader sees whatever the old process sent before
                    # it went, then the end of the socket, not a hang.
                    while (batch := client.reader.next()) is not None:
                        self.apply(batch)
                    self.disconnect()
                self.epoch += 1

    def _step_bogus(self, generation: str | None, sequence: int) -> None:
        if generation is None:
            now = self.current()
            cursor = Cursor(now.generation, now.sequence + 1 + sequence, now.epoch)
        else:
            cursor = Cursor(generation, sequence, self.epoch)
        # Whatever the client held under that cursor is not this
        # session's; the reset must replace all of it.
        garbage = [
            {
                "id": "bogus",
                "kind": "user",
                "content": [{"kind": "text", "text": "x"}],
            }
        ]
        self.attach(cursor, garbage, live=False, unavailable=True)

    def _step_snapshot(self) -> None:
        client = self.client
        self.disconnect()
        with self.app.api(f"/sessions/{self.session}?tail=100") as response:
            snapshot = json.load(response)
        history = snapshot["history"]
        assert history["older"] is None, "history outgrew the tail"
        client.entries = list(history["items"])
        cursor = snapshot["cursor"]
        self.observe(cursor["generation"])
        client.cursor = Cursor(cursor["generation"], cursor["sequence"], self.epoch)
        client.checkpoints.append(Checkpoint(client.cursor, list(client.entries)))
        self.check()

    def disconnect(self) -> None:
        if self.client.reader is not None:
            self.client.reader.close()
            self.client.reader = None

    def attach(
        self,
        after: Cursor | None,
        entries: list[dict[str, Any]],
        live: bool,
        *,
        unavailable: bool = False,
    ) -> None:
        """Attach from ``after`` holding ``entries``. A cursor from another
        daemon process, or one ``unavailable`` to replay, must reset."""
        self.disconnect()
        client = self.client
        client.cursor, client.entries = after, entries
        reader = Reader(self.app, self.session, after)
        first = reader.batch()
        events = first["events"]
        resets = bool(events) and events[0]["type"] == "reset"
        if after is None:
            assert resets, f"first attachment without a reset: {events}"
            assert events[0]["data"]["reason"] == "initial"
        elif unavailable:
            assert resets, f"{after} replayed instead of resetting: {events}"
        elif after.epoch != self.epoch:
            assert resets, f"{after} replayed instead of resetting: {events}"
            assert first["generation"] != after.generation
            assert events[0]["data"]["reason"] == "generation_changed"
            self.coverage.generation_resets += 1
        elif not resets:
            self.coverage.replays += any(e["type"] == "message" for e in events)
        self.apply(first)
        self.catch_up(reader, live=False)
        if live:
            client.reader = reader
        else:
            reader.close()

    def catch_up(self, reader: Reader, *, live: bool) -> None:
        """Read until the client holds everything published before now, then
        compare its transcript with the model."""
        target = self.current()
        client = self.client
        while not (
            client.cursor is not None
            and client.cursor.generation == target.generation
            and client.cursor.sequence >= target.sequence
        ):
            self.apply(reader.batch())
            self.coverage.live_batches += live
        self.check()

    def apply(self, batch: dict[str, Any]) -> None:
        client = self.client
        events = batch["events"]
        generation, sequence = batch["generation"], batch["cursor"]
        self.observe(generation)
        if events and events[0]["type"] == "reset":
            history = batch["snapshot"]["history"]
            assert history["older"] is None, "history outgrew the tail"
            client.entries = list(history["items"])
            events = events[1:]
            start = sequence - len(events)
        else:
            assert client.cursor is not None, "first batch without a reset"
            assert generation == client.cursor.generation, (
                "generation changed without a reset"
            )
            start = client.cursor.sequence
        for event in events:
            assert event["type"] != "failure", event
        assert [event["sequence"] for event in events] == list(
            range(start + 1, sequence + 1)
        ), "incremental events do not continue the cursor"
        notices = [event["data"] for event in events if event["type"] == "message"]
        if notices:
            min_pos = min(notice["position"] for notice in notices)
            with self.app.api(
                f"/sessions/{self.session}/history?after={min_pos - 1}&limit=200"
            ) as response:
                fetched = json.load(response)["items"]
            by_id = {entry["id"]: entry for entry in fetched}
            client.entries += [by_id[notice["entry_id"]] for notice in notices]
        client.cursor = Cursor(generation, sequence, self.epoch)
        client.checkpoints.append(Checkpoint(client.cursor, list(client.entries)))

    def observe(self, generation: str) -> None:
        """A generation belongs to one daemon process: a later one never
        reuses it."""
        epoch = self.generations.setdefault(generation, self.epoch)
        assert epoch == self.epoch, f"generation {generation} outlived a restart"

    def check(self) -> None:
        entries = self.client.entries
        assert len({entry["id"] for entry in entries}) == len(entries), (
            "duplicate entry"
        )
        assert project(entries) == self.model()


def test_rebuilt_transcript_survives_reconnects_and_restarts() -> None:
    reply = Provider(lambda request: text(answer(latest_user(request))))
    with reply as provider, Albedo(provider) as app:
        replay = Replay(app)

        @settings(max_examples=hypothesis_profiles.cases(1))
        @given(OPS)
        # The example this suite held before, a cursor from a crashed
        # daemon resetting onto durable history, with enough turns after
        # the crash that the new process passes the old cursor's sequence.
        @example(
            [Turn(), Connect(False), Restart(True), Turn(), Turn(), Connect(False)]
        )
        # Shrunk from a daemon that replayed any cursor's sequence whatever
        # its generation: a foreign cursor at the start of a fresh
        # session's sequence must still reset.
        @example([Bogus("dHAgdDFohWjRTS-0E28b4Z", 0)])
        # A live reader across turns, same-generation replay from an older
        # cursor, a JSON snapshot's cursor, a graceful restart and a
        # cursor ahead of the session.
        @example(
            [
                Connect(True),
                Turn(),
                Snapshot(),
                Turn(),
                Rewind(1, False),
                Connect(True),
                Restart(False),
                Bogus(None, 7),
                Rewind(2, False),
            ]
        )
        def sequence(ops: list[Op]) -> None:
            replay.run_sequence(ops)

        sequence()
    if hypothesis_profiles.PROFILE == "gate":
        # The fixed examples reach these; another seed that misses one
        # has found no defect.
        assert replay.coverage.replays > 0
        assert replay.coverage.generation_resets > 0
        assert replay.coverage.live_batches > 0


def answer(prompt: str) -> str:
    return "answer to " + prompt
