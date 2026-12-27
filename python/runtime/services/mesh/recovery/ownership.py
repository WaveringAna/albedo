"""Session ownership decisions for a fixed, explicitly enrolled group of three.

Idle is the only transferable state. A busy reservation outlives both actor
and controller. A timeout is never evidence that the work did not run.
"""

import asyncio
import json
import re
import secrets
import time
from collections.abc import Awaitable, Callable, Generator
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Literal, Protocol

from pydantic import BaseModel, ConfigDict, Field

from mesh.membership import Roster, key, private, save
from mesh.quorum import Quorum
from mesh.recovery.archive import workspace_path
from mesh.recovery.identity import session_id
from mesh.recovery.snapshot import Snapshots
from mesh.wire import Message

_LIMIT = 16
_GRACE = 10.0
_FAILURES = (
    ValueError,
    OSError,
    asyncio.IncompleteReadError,
    asyncio.LimitOverrunError,
)
type Notify = Callable[[str, Message], Awaitable[Message]]


class Local(Protocol):
    async def __call__(
        self, method: str, path: str, data: bytes = b"", mime: str = "application/json"
    ) -> tuple[int, bytes]: ...


class Record(BaseModel):
    model_config = ConfigDict(frozen=True, extra="forbid")
    owner: str
    phase: Literal["preparing", "idle", "busy", "reviewing", "promoting", "cancelled"]
    targets: dict[str, str]
    checkpoint: str = ""
    holders: list[str] = Field(default_factory=list)
    previous: list[str] = Field(default_factory=list)
    generation: str = ""
    incarnation: str = ""

    def workspace(self, machine: str) -> str:
        path = self.targets.get(machine)
        if path is None:
            raise ValueError("not a target for this checkpoint")
        return workspace_path(path)

    def transition(
        self,
        *,
        phase: Literal["idle", "busy", "reviewing", "promoting", "cancelled"],
        owner: str | None = None,
        generation: str = "",
        incarnation: str = "",
    ) -> Record:
        return Record(
            phase=phase,
            owner=owner or self.owner,
            previous=[*self.previous, self.owner] if owner else self.previous,
            targets=self.targets,
            checkpoint=self.checkpoint,
            holders=self.holders,
            generation=generation,
            incarnation=incarnation,
        )


@dataclass(frozen=True)
class View:
    revision: int
    record: Record | None

    def required(self) -> Record:
        if not self.record or self.record.phase == "cancelled":
            raise ValueError("session has no failover authority")
        return self.record


def _view(reply: Message) -> View:
    if reply.get("ok") is not True:
        raise ValueError(str(reply.get("error") or "cannot confirm authority"))
    revision = reply.get("revision")
    if type(revision) is not int or revision < 0:
        raise ValueError("invalid authority revision")
    value = reply.get("value")
    return View(revision, Record.model_validate(value) if value is not None else None)


class Recovery:
    def __init__(
        self,
        home: Path,
        book: Roster,
        *,
        quorum: Callable[[], Quorum | None],
        voters: Callable[[], list[str]],
        online: set[str],
        notify: Notify,
        http: Local,
    ) -> None:
        self.book = book
        self.me = book.me.id
        self.online = online
        self.quorum = quorum
        self.voters = voters
        self.notify = notify
        self.http = http
        self.incarnation = secrets.token_hex(16)
        self.markers = home / "mesh" / "protected"
        private(self.markers)
        self.store = Snapshots(home, self.me, notify, http)
        self.active: set[str] = set()
        self.guarded = {
            session_id(path.name)
            for path in self.markers.iterdir()
            if len(path.name) == 36
        }
        self.notes: dict[str, str] = {}
        self.absent: dict[str, tuple[int, float]] = {}
        self.last: dict[str, float] = {}

    def _group(self) -> Quorum:
        group = self.quorum()
        if not group or self.me not in self.voters():
            raise ValueError("configure the three voters on each machine first")
        return group

    async def _read(self, sid: str) -> View:
        view = _view(await self._group().authority(sid))
        if view.record and set(view.record.targets) != set(self.voters()):
            raise ValueError("voter group does not match the protected session")
        return view

    async def _commit(self, sid: str, expected: int, next_record: Record) -> View:
        group = self._group()
        reply = await group.authority(sid, expected, next_record.model_dump())
        result = _view(reply)
        if self.quorum() is not group or result.record != next_record:
            raise ValueError("authority changed; check failover status")
        return result

    @contextmanager
    def _barrier(self, sid: str) -> Generator[None]:
        # Never queue an admission behind a checkpoint: the checkpoint may
        # itself be waiting for the actor that asked for admission.
        if sid in self.active:
            raise ValueError("session ownership transition in progress")
        self.active.add(sid)
        try:
            yield
        finally:
            self.active.discard(sid)

    def _mark(self, sid: str) -> None:
        if sid not in self.guarded and len(self.guarded) >= _LIMIT:
            raise ValueError("too many protected sessions")
        save(self.markers / sid, (self.me + "\n").encode())
        self.guarded.add(sid)

    async def _session(self, sid: str) -> Message | None:
        status, data = await self.http("GET", f"/sessions/{sid}?tail=0")
        if status == 404:
            return None
        if status != 200:
            raise ValueError("local session unavailable")
        session = json.loads(data)
        if not isinstance(session, dict) or session.get("id") != sid:
            raise ValueError("invalid local session")
        return session

    async def _empty(self, sid: str, workspace: str) -> None:
        if not await asyncio.to_thread(Path(workspace_path(workspace)).is_dir):
            raise ValueError("standby workspace is missing")
        if await self._session(sid) is not None:
            raise ValueError("a session with this id already exists here")

    async def _targets(self, sid: str, requested: object) -> dict[str, str]:
        if not isinstance(requested, dict) or len(requested) != 2:
            raise ValueError("choose two standby workspaces")
        session = await self._session(sid)
        if not session:
            raise ValueError("local session missing")
        targets = {self.me: workspace_path(session.get("workspace"))}
        for label, path in requested.items():
            targets[self.book.lookup(label).id] = workspace_path(path)
        if set(targets) != set(self.voters()):
            raise ValueError("standbys must be the other two voters")
        for peer, workspace in targets.items():
            if peer != self.me:
                await self.notify(
                    peer,
                    {
                        "op": "standby-check",
                        "session": sid,
                        "workspace": workspace,
                        "voters": sorted(targets),
                    },
                )
        return targets

    async def _enable(self, sid: str, requested: object) -> View:
        before = await self._read(sid)
        if before.record and before.record.phase not in ("cancelled", "preparing"):
            raise ValueError("already protected; check failover status")
        if before.record and before.record.owner != self.me:
            raise ValueError("another home owns enrollment")
        targets = await self._targets(sid, requested)
        self._mark(sid)
        draft = Record(owner=self.me, phase="preparing", targets=targets)
        prepared = await self._commit(sid, before.revision, draft)
        try:
            return await self._seal(sid, prepared)
        except _FAILURES:
            # A lost commit reply must not turn the original back into a local
            # writer. Cancel only the exact, still-unpublished enrollment.
            cancelled = draft.transition(phase="cancelled")
            await self._commit(sid, prepared.revision, cancelled)
            await self._discard(sid)
            raise

    async def _discard(self, sid: str) -> None:
        await self.store.discard(sid)
        (self.markers / sid).unlink(missing_ok=True)
        self.guarded.discard(sid)
        self.absent.pop(sid, None)
        self.last.pop(sid, None)
        self.notes.pop(sid, None)

    async def _seal(self, sid: str, view: View) -> View:
        old = view.required()
        review = old.phase == "reviewing"
        digest, holders = await self.store.copy(
            sid,
            old.targets,
            old.checkpoint,
            generation=None if review else old.generation or None,
            acknowledged=review,
        )
        required = 3 if old.phase == "preparing" else 2
        if self.me not in holders or len(set(holders)) < required:
            raise ValueError("not enough durable copies to seal checkpoint")
        ready = Record(
            owner=self.me,
            phase="idle",
            targets=old.targets,
            checkpoint=key(digest),
            holders=sorted(holders),
            previous=old.previous,
        )
        return await self._commit(sid, view.revision, ready)

    async def _enter(self, sid: str, generation: object) -> Message:
        if sid not in self.guarded:
            raise ValueError("unverified session guard")
        if not isinstance(generation, str) or not re.fullmatch(
            r"[a-zA-Z0-9_-]{22}", generation
        ):
            raise ValueError("invalid session generation")
        view = await self._read(sid)
        current = view.required()
        if current.owner != self.me:
            raise ValueError("another machine owns this session")
        if current.phase == "idle":
            busy = current.transition(
                phase="busy", incarnation=self.incarnation, generation=generation
            )
            await self._commit(sid, view.revision, busy)
        elif (
            current.phase != "busy"
            or current.generation != generation
            or current.incarnation != self.incarnation
        ):
            raise ValueError("work paused; verify unresolved work before recovery")
        self.last[sid] = time.monotonic()
        return {"ok": True}

    def _report(self, sid: str, view: View) -> Message:
        state = view.required()
        response: Message = {
            "ok": True,
            "session": sid,
            "local": self.me,
            "revision": view.revision,
            "owner": state.owner,
            "phase": state.phase,
            "checkpoint": state.checkpoint or None,
            "targets": state.targets,
            "holders": state.holders,
        }
        reason = self.notes.get(sid)
        if reason:
            response["reason"] = reason
        return response

    async def _review(self, sid: str, req: Message) -> View:
        if req.get("acknowledged") is not True or type(req.get("revision")) is not int:
            raise ValueError(
                "review the interrupted work and confirm its effects first"
            )
        view = await self._read(sid)
        current = view.required()
        if view.revision != req["revision"] or current.owner != self.me:
            raise ValueError("review must match the current owner and revision")
        if current.phase not in ("busy", "reviewing") or sid not in self.guarded:
            raise ValueError("no protected interruption on this home")
        session = await self._session(sid)
        if not session or not _reviewable(session):
            raise ValueError("cannot review a missing, queued or running session")
        reviewing = current.transition(phase="reviewing")
        reserved = await self._commit(sid, view.revision, reviewing)
        try:
            sealed = await self._seal(sid, reserved)
        except _FAILURES as exc:
            raise ValueError(
                f"review not sealed at revision {reserved.revision}: {exc}"
            ) from exc
        self.notes.pop(sid, None)
        return sealed

    async def handle(self, req: Message) -> Message:
        sid = session_id(req.get("session"))
        op = req.get("op")
        if op == "failover-status":
            return self._report(sid, await self._read(sid))
        with self._barrier(sid):
            if op == "failover-enter":
                return await self._enter(sid, req.get("generation"))
            if op == "failover-reconcile":
                return self._report(sid, await self._review(sid, req))
            if op == "failover-enable":
                return self._report(sid, await self._enable(sid, req.get("targets")))
        raise ValueError("unknown failover operation")

    async def incoming(self, source: str, request: Message) -> Message:
        self._group()
        if source not in self.voters() or source == self.me:
            raise ValueError("not an enrolled voter")
        sid = session_id(request.get("session"))
        op = request.get("op")
        if op == "standby-check":
            if request.get("voters") != sorted(self.voters()):
                raise ValueError("different voter group")
            await self._empty(sid, workspace_path(request.get("workspace")))
            return {"ok": True}
        if op == "standby-witness":
            view = await self._read(sid)
            current = view.required()
            allowed = (
                current.phase == "idle"
                and current.owner != self.me
                and current.owner not in self.online
            )
            return {"ok": True, "absent": allowed, "revision": view.revision}
        if op != "snapshot":
            raise ValueError("unknown standby operation")
        if request.get("offset") != 0:
            return await self.store.incoming(source, request)
        with self._barrier(sid):
            return await self._begin_upload(sid, source, request)

    async def _begin_upload(self, sid: str, source: str, request: Message) -> Message:
        current = (await self._read(sid)).required()
        if current.owner != source or current.phase not in (
            "preparing",
            "busy",
            "reviewing",
        ):
            raise ValueError("checkpoint is not from the active owner")
        if sid not in self.guarded:
            await self._empty(sid, current.workspace(self.me))
            self._mark(sid)
        return await self.store.incoming(
            source, request, current.targets, current.checkpoint
        )

    def _missing(self, sid: str, view: View) -> bool:
        current = view.required()
        if current.owner in self.online or current.phase != "idle":
            self.absent.pop(sid, None)
            return False
        seen = self.absent.get(sid)
        now = time.monotonic()
        if not seen or seen[0] != view.revision:
            self.absent[sid] = (view.revision, now)
            return False
        return now - seen[1] >= _GRACE

    async def _promote(self, sid: str, view: View) -> None:
        current = view.required()
        if self.me not in current.holders or self.me in current.previous:
            return
        (other,) = set(current.targets) - {self.me, current.owner}
        if other not in self.online:
            return
        witness = await self.notify(other, {"op": "standby-witness", "session": sid})
        if (
            witness.get("absent") is not True
            or witness.get("revision") != view.revision
        ):
            return
        await self._empty(sid, current.workspace(self.me))
        await self.store.verify(sid, current.checkpoint, current.targets)
        if current.owner in self.online:
            return
        taking = current.transition(phase="promoting", owner=self.me)
        # Both survivors may try. Only this CAS permits installing a runnable
        # copy; the marker denies all admissions until activation completes.
        reserved = await self._commit(sid, view.revision, taking)
        await self._activate(sid, reserved)

    async def _activate(self, sid: str, view: View) -> None:
        current = view.required()
        await self.store.restore(sid, current.checkpoint, current.targets)
        session = await self._session(sid)
        if not session or session.get("workspace") != current.workspace(self.me):
            raise ValueError("imported workspace did not match")
        if not _idle(session):
            raise ValueError("restored session is not idle")
        await self._commit(sid, view.revision, current.transition(phase="idle"))

    async def _rearm(self, sid: str, view: View) -> None:
        current = view.required()
        if current.incarnation != self.incarnation:
            raise ValueError(
                "interrupted work needs review; automatic promotion paused"
            )
        observed = self.last.get(sid, 0)
        if time.monotonic() - observed < 2:
            return
        session = await self._session(sid)
        if not session or not _idle(session):
            return
        if sid in self.active or self.last.get(sid, 0) != observed:
            return
        with self._barrier(sid):
            # No new owner can be elected from busy. The daemon also checks
            # actor generation, admission and durable state at the barrier.
            await self._seal(sid, view)

    async def _advance(self, sid: str) -> None:
        view = await self._read(sid)
        if view.record and view.record.phase == "cancelled":
            with self._barrier(sid):
                if (await self._read(sid)) == view:
                    await self._discard(sid)
            return
        current = view.required()
        if current.owner != self.me:
            if self._missing(sid, view):
                with self._barrier(sid):
                    await self._promote(sid, view)
        elif current.phase == "promoting":
            with self._barrier(sid):
                await self._activate(sid, view)
        elif current.phase == "busy":
            await self._rearm(sid, view)

    async def _watch(self, sid: str) -> None:
        if sid in self.active:
            return
        try:
            await self._advance(sid)
            self.notes.pop(sid, None)
        except _FAILURES as exc:
            self.notes[sid] = str(exc)[:256] or "cannot confirm authority"

    async def watch(self) -> None:
        # A slow copy must not delay another session's promotion. At most one
        # observer per protected session, all cancelled with this supervisor.
        running: dict[str, asyncio.Task[None]] = {}
        async with asyncio.TaskGroup() as tasks:
            while True:
                running = {sid: t for sid, t in running.items() if not t.done()}
                if self.quorum():
                    for sid in self.guarded - running.keys():
                        running[sid] = tasks.create_task(self._watch(sid))
                await asyncio.sleep(2)


def _reviewable(session: Message) -> bool:
    state = session.get("status")
    if not isinstance(state, dict) or session.get("pending_inputs"):
        return False
    return state.get("phase") in ("idle", "interrupted")


def _idle(session: Message) -> bool:
    state = session.get("status")
    return (
        isinstance(state, dict)
        and state.get("phase") == "idle"
        and not session.get("pending_inputs")
    )
