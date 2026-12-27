"""A daemon killed at any named point of a short workload keeps what it had
acknowledged, and the sessions go on after a restart on the same home.

Only a real VM halt and restart, with a real kernel that outlives the daemon,
shows this, so it is a scenario. The property draws a workload and a crash
point. A workload is up to three turns that run up to two Python cells each,
quick or slow, the first of which may mail a second session; each turn is
sent once the sessions rest, while an earlier cell runs, or at once. A crash
point is a named commit (POINTS) and which occurrence of it; a point the
workload never reaches crashes it at rest. The Erlang crash probe halts
the VM there, the one daemon restarts in place, and the test checks the
documented contract (docs/http-sessions.md#input-admission-and-outcomes,
robot-docs/kernel.md, robot-docs/inbox.md) against what the client saw before
the crash:

- every history entry read before the crash is still there, complete entries
  unchanged, and no entry appears twice;
- the daemon still knows every input it accepted; each one, and each one the
  client resent with the same identity after the crash, is in the transcript
  exactly once, and its turn ends in a terminal state, `completed` if it was
  seen completed;
- every tool call has exactly one result, and a cell's code ran at most once,
  to its end when its result reports it finished;
- a letter whose receipt the sending cell got reaches the recipient once;
- once the kernel has reported in, no cell is left started, the session takes
  a new prompt that runs a cell, and no kernel the crash orphaned still runs.

The test prints how often each point fired, how long the restarted daemon
took to settle, and how many cells that ended while it was down were answered
with a stand-in, so a discovery run's log shows what it reached.
"""

import http.client
import json
import re
import sys
import urllib.error
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import pytest
from hypothesis import example, given, settings
from hypothesis import strategies as st

import hypothesis_profiles
import subproc
from harness import (
    ROOT,
    Albedo,
    Provider,
    Reply,
    alive,
    operation_id,
    python,
    text,
    wait_until,
)
from scenario_support.inspect_support import Inspection
from wait import Deadline, Stopwatch

CONVERSATION = "'albedo@records@history@conversation'"
JOURNAL = "'albedo@kernel@journal'"
MAIL = "'albedo@records@storage@mail'"
OPERATIONS = "'albedo@records@storage@operations'"

# Where the daemon can die: a module, a function, and whether the VM halts as
# the call starts or once it returns {ok, _}.
POINTS = {
    # A person's input or a letter stored in an inbox, inside the transaction
    # that admits it and before the client hears back.
    "inbox row stored": (MAIL, "put", "return"),
    # A model reply received and about to be written, and once it is written;
    # every transcript write goes through this one commit.
    "transcript write starts": (CONVERSATION, "commit_with_letters", "call"),
    "transcript committed": (CONVERSATION, "commit_with_letters", "return"),
    # The kernel asked to run a saved cell and the journal recorded it.
    "cell marked started": (JOURNAL, "mark_started", "return"),
    # A cell's outcome journaled, by the kernel's report or the tool's.
    "cell outcome journaled": (JOURNAL, "settle", "return"),
    # A turn's terminal state recorded, inside its transaction.
    "turn outcome recorded": (OPERATIONS, "finish_turn_in", "return"),
}

TURN = re.compile(r"crash turn (\w+) cells=(\d) mail=([\w-]+) slow=(\d)")
VERIFY = re.compile(r"crash verify (\w+)")
TERMINAL = {"completed", "interrupted", "failed", "abandoned"}


# When a turn is sent: once the session rests, while a cell of an earlier
# turn runs (or at rest, if none does), or right after the previous turn.
SENDS = ("at rest", "mid cell", "at once")


@dataclass(frozen=True)
class Turn:
    cells: int
    # Whether its first cell mails the second session.
    mail: bool
    # Whether its cells wait half a second before they end.
    slow: bool
    send: str


@dataclass(frozen=True)
class Case:
    turns: tuple[Turn, ...]
    point: str
    nth: int


def cell_code(tag: str, index: int, recipient: str | None, slow: bool) -> str:
    """A cell that leaves one `ran` line per run in ran-<cell>, so a second
    run shows, `done` once its work succeeded, and `end` however it ends; a
    mailing cell keeps the receipt it got, the sender's acknowledgment."""
    name = f"{tag}-{index}"
    work = ["await asyncio.sleep(0.5)"] if slow else []
    if recipient is not None:
        work += [
            f"receipt = await mail.submit({recipient!r}, 'letter {tag}')",
            f"pathlib.Path('sent-{tag}').write_text(json.dumps(receipt))",
        ]
    # Inline, not a shared helper: a backgrounded cell may still run when
    # the next one starts in the same namespace.
    mark = f"open('ran-{name}', 'a').write('{{}}\\n')".format
    lines = [
        f"# cell {name};",
        mark("ran"),
        "try:",
        *(f"    {line}" for line in work),
        f"    {mark('done')}",
        "finally:",
        f"    {mark('end')}",
        f"print('cell {name} done')",
    ]
    return "\n".join(lines)


def _next_turn_reply(content: str, called: str) -> Reply | None:
    for tag, cells, recipient, slow in TURN.findall(content):
        for index in range(int(cells)):
            if f"# cell {tag}-{index};" not in called:
                mail = recipient if index == 0 and recipient != "-" else None
                return python(cell_code(tag, index, mail, slow == "1"))
    return None


def _next_verify_reply(content: str, called: str) -> Reply | None:
    for tag in VERIFY.findall(content):
        if f"# cell verify-{tag};" not in called:
            return python(
                f"# cell verify-{tag};\n"
                "print(json.dumps({'kernel_pid': os.getpid(), "
                "'cells': await cells.list(limit=50)}))"
            )
        return text(f"verified {tag}")
    return None


def reply(request: dict[str, Any]) -> Reply:
    """Run each cell the conversation's turns ask for, once, in order: a
    cell is asked for again only if no assistant entry ever called it."""
    messages = request.get("messages") or []
    called = "".join(json.dumps(m) for m in messages if m.get("role") == "assistant")
    asked = [json.dumps(m.get("content")) for m in messages if m.get("role") == "user"]
    for content in asked:
        next_reply = _next_turn_reply(content, called) or _next_verify_reply(
            content, called
        )
        if next_reply is not None:
            return next_reply
    return text("turn finished")


@st.composite
def turns(draw: st.DrawFn) -> Turn:
    mail = draw(st.booleans())
    cells = draw(st.integers(1 if mail else 0, 2))
    return Turn(cells, mail, draw(st.booleans()), draw(st.sampled_from(SENDS)))


cases = st.builds(
    Case,
    turns=st.lists(turns(), min_size=1, max_size=3).map(tuple),
    point=st.sampled_from(sorted(POINTS)),
    nth=st.integers(1, 5),
)

# The crash the old example scenario pinned: right after the first cell of a
# two-cell turn is marked started.
AFTER_THE_CELL_IS_MARKED_STARTED = Case(
    (Turn(2, False, False, "at rest"),), "cell marked started", 1
)


@dataclass
class Model:
    """What the client was told before the crash."""

    # Input id -> request body, for every PUT sent; accepted are the ones
    # the daemon answered.
    sent: dict[str, tuple[str, dict[str, Any]]] = field(default_factory=dict)
    accepted: set[str] = field(default_factory=set)
    completed: set[str] = field(default_factory=set)
    # Session -> entry id -> the entry as last read.
    seen: dict[str, dict[str, Any]] = field(default_factory=dict)
    # The cells that had ended when the daemon died.
    ended: set[str] = field(default_factory=set)


class Gone(Exception):
    """The daemon died under a request."""


def inspected(app: Albedo) -> None:
    app.daemon.env["ALBEDO_INSPECT"] = "1"


def test_acknowledged_work_survives_a_crash() -> None:
    with Provider(reply) as provider, Albedo(provider, prepare=inspected) as app:
        crashes = Crashes(app)
        try:

            @settings(max_examples=hypothesis_profiles.cases(1))
            @example(case=AFTER_THE_CELL_IS_MARKED_STARTED)
            @given(case=cases)
            def survives(case: Case) -> None:
                fired = crashes.crash(case)
                if case == AFTER_THE_CELL_IS_MARKED_STARTED:
                    assert fired, "the pinned crash point never fired"

            survives()
        finally:
            crashes.report()


class Crashes:
    """Crashes of one daemon, one drawn case after another, and what each
    left behind."""

    def __init__(
        self, app: Albedo, stopwatch: Callable[[], Stopwatch] = Stopwatch
    ) -> None:
        self.app = app
        self._stopwatch = stopwatch
        source = ROOT / "e2e/fixtures/probes/albedo_crash_probe.erl"
        self.probe = Inspection(app, source)
        points = ", ".join(f"{{{m}, {f}}}" for m, f, _ in POINTS.values())
        assert self.probe.call("missing", f"[[{points}]]") == ""
        self.serial = 0
        # How often each point fired and was drawn, and how long each
        # restarted daemon took to settle its sessions, for inspecting what a
        # run reached.
        self.fired: dict[str, list[int]] = {}
        self.resumed: list[float] = []
        # Cells that finished while the daemon was down but were answered
        # with a stand-in.
        self.stand_ins = 0

    def report(self) -> None:
        resumed = sorted(self.resumed) or [0.0]
        print(
            f"crash points fired/drawn: {self.fired}; resume seconds: median "
            f"{resumed[len(resumed) // 2]:.2f}, max {resumed[-1]:.2f}; finished "
            f"cells answered by a stand-in: {self.stand_ins}",
            file=sys.stderr,
        )

    def crash(self, case: Case) -> bool:
        app = self.app
        self.serial += 1
        name = f"c{self.serial}"
        before = kernels(app.home)
        # Named, so a letter's sender label never quotes a turn's prompt.
        main = app.session(name="main")
        peer = (
            app.session(name="peer") if any(turn.mail for turn in case.turns) else None
        )
        sessions = [main] + ([peer] if peer else [])
        model = Model(seen={session: {} for session in sessions})
        module, function, when = POINTS[case.point]
        self.probe.call("arm", f"[{module}, {function}, {case.nth}, {when}]")
        pid = app.daemon._pid
        assert pid is not None
        try:
            for index, turn in enumerate(case.turns):
                if index and turn.send == "at rest":
                    self.settle(sessions, model)
                elif index and turn.send == "mid cell":
                    self.settle([main], model, lambda: running(app.workspace, name))
                tag = f"{name}t{index}"
                content = (
                    f"crash turn {tag} cells={turn.cells} "
                    f"mail={peer if turn.mail else '-'} slow={int(turn.slow)}"
                )
                self.submit(main, content, model)
            self.settle(sessions, model)
            fired = False
        except Gone:
            fired = True
        if not fired:
            # The workload ended before the point fired: crash at rest.
            fired = not alive(pid)
        tally = self.fired.setdefault(case.point, [0, 0])
        tally[0] += fired
        tally[1] += 1
        app.daemon.kill()
        wait_until(lambda: not alive(pid), 15, f"daemon {pid} did not exit")
        model.ended = {
            path.name.removeprefix("ran-")
            for path in app.workspace.glob(f"ran-{name}t*")
            if "end" in path.read_text().split()
        }
        app.restart()
        stopwatch = self._stopwatch()
        for session in sessions:
            app.idle(session, timeout=60)
        self.resumed.append(stopwatch.elapsed())
        self.check(case, name, main, peer, model, before)
        return fired

    def submit(self, session: str, content: str, model: Model) -> None:
        ident = operation_id()
        path = f"/sessions/{session}/inputs/{ident}"
        body = {"kind": "message", "text": content}
        model.sent[ident] = (path, body)
        try:
            with self.app.api(path, body, method="PUT") as response:
                json.load(response)
        except urllib.error.HTTPError as failure:
            pytest.fail(f"input refused: {failure}")
        except (OSError, http.client.HTTPException) as failure:
            raise Gone from failure
        model.accepted.add(ident)

    def settle(
        self,
        sessions: list[str],
        model: Model,
        until: Callable[[], bool] = lambda: False,
    ) -> None:
        """Read what the client can see until every session rests or `until`
        holds, or the daemon dies."""
        deadline = Deadline(60)
        while True:
            try:
                resting = all(
                    tuple(self.observe(session, model) for session in sessions)
                )
                resting = resting or until()
            except (OSError, http.client.HTTPException) as failure:
                if isinstance(failure, urllib.error.HTTPError) and failure.code != 503:
                    raise
                if not alive(self.app.daemon._pid or 0):
                    raise Gone from failure
                resting = False
            if resting:
                return
            assert deadline.remaining(), "the workload never settled"

    def observe(self, session: str, model: Model) -> bool:
        app = self.app
        for entry in app.history(session)["items"]:
            model.seen[session][entry["id"]] = entry
        for ident, (path, _) in model.sent.items():
            if ident in model.accepted and path.startswith(f"/sessions/{session}/"):
                with app.api(path) as response:
                    turn = json.load(response)["turn"]
                if turn and turn["state"] == "completed":
                    model.completed.add(ident)
        with app.api(f"/sessions/{session}?tail=0") as response:
            snapshot = json.load(response)
        return snapshot["status"]["phase"] == "idle" and not snapshot["pending_inputs"]

    def check(
        self,
        case: Case,
        name: str,
        main: str,
        peer: str | None,
        model: Model,
        before: set[int],
    ) -> None:
        app = self.app
        # The daemon still knows every input it accepted before the crash.
        for ident in model.accepted:
            with app.api(model.sent[ident][0]) as response:
                known = json.load(response)
            assert known["admission"] == "accepted", known
        # Recovery resends the same PUT: an accepted input keeps its decision,
        # one the crash cut off is decided now, and neither runs twice.
        for path, body in model.sent.values():
            with app.api(path, body, method="PUT") as response:
                decided = json.load(response)
            assert decided["admission"] == "accepted", decided
        sessions = [main] + ([peer] if peer else [])
        for session in sessions:
            app.idle(session, timeout=60)
        history = {session: app.history(session)["items"] for session in sessions}
        for session in sessions:
            entries = history[session]
            ids = [entry["id"] for entry in entries]
            assert len(ids) == len(set(ids)), f"an entry repeats: {ids}"
            after = {entry["id"]: entry for entry in entries}
            after_tools = {
                entry["tool"]["tool_call_id"]: entry
                for entry in entries
                if entry["kind"] == "tool" and entry.get("tool")
            }
            for ident, entry in model.seen[session].items():
                self._check_seen_entry(ident, entry, after, after_tools)
            self.paired(entries)
        for ident, (path, _) in model.sent.items():
            with app.api(path) as response:
                outcome = json.load(response)
            assert outcome["delivery"] == "committed", outcome
            assert outcome["turn"]["state"] in TERMINAL, outcome
            if ident in model.completed:
                assert outcome["turn"]["state"] == "completed", outcome
            copies = [e for e in history[main] if e.get("input_id") == ident]
            assert len(copies) == 1, f"input {ident} in history: {copies}"
        self.effects(case, name, history, model)
        self.verify(name, main, before, peer is not None)

    def _check_seen_entry(
        self,
        ident: str,
        entry: dict[str, Any],
        after: dict[str, dict[str, Any]],
        after_tools: dict[str, dict[str, Any]],
    ) -> None:
        tool = entry.get("tool")
        if entry["kind"] == "tool" and tool and tool.get("status") == "running":
            call_id = tool["tool_call_id"]
            assert call_id in after_tools, f"acknowledged tool lost: {entry}"
            settled = after_tools[call_id]
            assert settled["tool"]["status"] == "completed", settled
            if entry.get("content_complete"):
                before_args = [
                    part
                    for part in entry["content"]
                    if part.get("field") == "arguments"
                ]
                after_args = [
                    part
                    for part in settled["content"]
                    if part.get("field") == "arguments"
                ]
                assert json.dumps(before_args, sort_keys=True) == json.dumps(
                    after_args, sort_keys=True
                ), f"acknowledged tool arguments changed: {call_id}"
            return
        assert ident in after, f"acknowledged entry lost: {entry}"
        if entry.get("content_complete"):
            assert json.dumps(entry["content"], sort_keys=True) == json.dumps(
                after[ident]["content"], sort_keys=True
            ), f"acknowledged entry changed: {ident}"

    def paired(self, entries: list[dict[str, Any]]) -> None:
        """Every settled tool call has one completed merged entry."""
        tools = [e for e in entries if e["kind"] == "tool"]
        ids = [e["tool"]["tool_call_id"] for e in tools]
        assert sorted(ids) == sorted(set(ids)), "a tool call repeats"
        assert all(e["tool"]["status"] == "completed" for e in tools), (
            "uncompleted tool call after idle"
        )

    def _check_cell_effects(
        self,
        tag: str,
        cells: int,
        finished: set[str],
        unknown: set[str],
        model: Model,
    ) -> None:
        workspace = self.app.workspace
        for cell in range(cells):
            cell_name = f"{tag}-{cell}"
            ran = workspace / f"ran-{cell_name}"
            lines = ran.read_text().split() if ran.exists() else []
            runs = lines.count("ran")
            assert runs <= 1, f"cell {cell_name} ran {runs} times"
            # A result that reports the cell finished is that one run's.
            if cell_name in finished:
                assert lines == ["ran", "done", "end"], cell_name
            # The kernel outlives the daemon, so a cell that ended while
            # it was down can answer its call; a stand-in is documented
            # only when it misses the claim deadline (robot-docs/kernel.md).
            if cell_name in unknown and cell_name in model.ended:
                self.stand_ins += 1

    def _check_mail_effect(self, tag: str, letters: list[str]) -> None:
        copies = sum(f"letter {tag}" in letter for letter in letters)
        if (self.app.workspace / f"sent-{tag}").exists():
            assert copies == 1, f"acknowledged letter {tag}"
        else:
            assert copies <= 1, f"letter {tag}"

    def effects(
        self,
        case: Case,
        name: str,
        history: dict[str, list[dict[str, Any]]],
        model: Model,
    ) -> None:
        reported = [*results(entries) for entries in history.values()]
        finished = {cell for cell, result in reported if result.get("status") == "ok"}
        unknown = {
            cell for cell, result in reported if "outcome unknown" in str(result)
        }
        letters = [
            json.dumps(entry["content"])
            for entries in list(history.values())[1:]
            for entry in entries
            if entry["mail"] is not None
        ]
        for index, turn in enumerate(case.turns):
            tag = f"{name}t{index}"
            self._check_cell_effects(tag, turn.cells, finished, unknown, model)
            if turn.mail:
                self._check_mail_effect(tag, letters)

    def verify(self, name: str, main: str, before: set[int], peer: bool) -> None:
        """The session takes a new prompt that runs a cell; once its kernel
        has reported in, no earlier cell is still marked started, and no
        kernel the crash orphaned is still running."""
        app = self.app
        # A cell the crash cut off keeps running in the kernel, which
        # reports its end and wakes the session.
        wait_until(
            lambda: not running(app.workspace, name), 30, "a cut-off cell never ended"
        )
        app.idle(main, timeout=60)
        app.prompt(main, f"crash verify {name}").close()
        app.idle(main, timeout=60)
        entries = app.history(main)["items"]
        assert f"verified {name}" in json.dumps(entries[-1])
        result = next(
            result for cell, result in results(entries) if cell == f"verify-{name}"
        )
        assert result["status"] == "ok", result
        listing = json.loads(result["output"])
        for cell in listing["cells"]:
            if cell["first_line"].startswith(f"cell {name}t"):
                assert cell["status"] != "started", cell
        # Each session runs at most one kernel: the main session's is the
        # one that answered, and the peer may have booted one.
        started = kernels(app.home) - before - {listing["kernel_pid"]}
        assert len(started) <= int(peer), f"orphaned kernels: {started}"


def running(workspace: Path, name: str) -> bool:
    """Whether a cell of the case `name` has started and not ended."""
    return any(
        "end" not in path.read_text().split()
        for path in workspace.glob(f"ran-{name}t*")
    )


def results(entries: list[dict[str, Any]]) -> list[tuple[str, dict[str, Any]]]:
    """What each cell reported, as its tool result's JSON line, by the name
    its first line gives."""
    found = []
    for entry in entries:
        if entry["kind"] != "tool":
            continue
        parts = {part.get("field"): part.get("value") for part in entry["content"]}
        named = re.match(
            r"# cell (\S+);", (parts.get("arguments") or {}).get("code", "")
        )
        found.append((named[1] if named else "", json.loads(parts["result"])))
    return found


def kernels(home: Path) -> set[int]:
    """The kernel processes the daemon on `home` started: each runs from a
    directory under the home's `run`."""
    listing = subproc.run(
        ["ps", "-axww", "-o", "pid=,args="],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    return {
        int(line.split(None, 1)[0])
        for line in listing.splitlines()
        if f" --run {home}/run/" in line
    }
