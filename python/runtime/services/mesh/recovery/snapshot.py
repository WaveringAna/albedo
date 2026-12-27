"""Only the local authority controller can restore a cold checkpoint."""

import asyncio
import base64
import json
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from pathlib import Path
from threading import Lock
from urllib.parse import quote
from uuid import uuid7

from pydantic import BaseModel, Field

from mesh.membership import key
from mesh.recovery.archive import (
    CHUNK,
    LIMIT,
    Archive,
    Slot,
    check_targets,
    digest,
    discard,
)
from mesh.recovery.identity import session_id
from mesh.wire import Message

type Notify = Callable[[str, Message], Awaitable[Message]]
type Http = Callable[[str, str, bytes, str], Awaitable[tuple[int, bytes]]]
_JSON = "application/json"


def _refusal(action: str, status: int, raw: bytes) -> ValueError:
    message = f"checkpoint {action} refused (HTTP {status})"
    if status not in (409, 422) or len(raw) > 16384:
        return ValueError(message)
    try:
        problem = json.loads(raw)
    except ValueError:
        return ValueError(message)
    if isinstance(problem, dict) and isinstance(detail := problem.get("detail"), str):
        message += ": " + " ".join(detail.split())[:200]
    return ValueError(message)


class _Frame(BaseModel):
    session: str
    checkpoint: str
    offset: int = Field(ge=0, lt=LIMIT)
    size: int = Field(gt=0, le=LIMIT)
    data: str = Field(max_length=4 * ((CHUNK + 2) // 3))

    def decode(self) -> bytes:
        session_id(self.session)
        digest(self.checkpoint)
        chunk = base64.b64decode(self.data, validate=True)
        if not chunk or len(chunk) != min(CHUNK, self.size - self.offset):
            raise ValueError("invalid checkpoint chunk length")
        return chunk


@dataclass
class _Upload:
    slot: Slot
    source: str
    checkpoint: str
    size: int

    def append(self, source: str, frame: _Frame, chunk: bytes) -> Message:
        if self.source != source or self.checkpoint != frame.checkpoint:
            raise ValueError("unexpected checkpoint sender or digest")
        if frame.size != self.size:
            raise ValueError("unexpected checkpoint size")
        offset = self.slot.append(frame.offset, chunk)
        result: Message = {"ok": True, "offset": offset}
        if offset == self.size:
            result["checkpoint"] = self.slot.finish(self.checkpoint).checkpoint
        return result


class Snapshots:
    def __init__(self, home: Path, me: str, notify: Notify, http: Http) -> None:
        self.home = home
        self.me = key(me)
        self.notify = notify
        self.http = http
        self.uploads: dict[str, _Upload] = {}
        self.lock = Lock()

    def _begin(self, session: str, targets: dict[str, str], keep: str) -> Slot:
        check_targets(self.me, targets)
        slot = Slot(self.home, session, targets)
        self.uploads.pop(session, None)
        slot.begin(keep)
        return slot

    def _receive(
        self, source: str, req: Message, targets: dict[str, str] | None, keep: str
    ) -> Message:
        if req.get("op") != "snapshot" or source == self.me:
            raise ValueError("expected a checkpoint from another voter")
        frame = _Frame.model_validate(req, strict=True)
        chunk = frame.decode()
        with self.lock:
            if frame.offset == 0:
                if (
                    not targets
                    or source not in targets
                    or targets != req.get("targets")
                ):
                    raise ValueError("unexpected checkpoint voters")
                slot = self._begin(frame.session, targets, keep)
                self.uploads[frame.session] = _Upload(
                    slot, source, frame.checkpoint, frame.size
                )
            upload = self.uploads.get(frame.session)
            if not upload:
                raise ValueError("no checkpoint upload in progress")
            result = upload.append(source, frame, chunk)
            if "checkpoint" in result:
                del self.uploads[frame.session]
            return result

    async def incoming(
        self,
        source: str,
        req: Message,
        targets: dict[str, str] | None = None,
        keep: str = "",
    ) -> Message:
        """First frame requires the caller's current authority and voter checks."""
        return await asyncio.to_thread(self._receive, source, req, targets, keep)

    def _start(
        self, session: str, targets: dict[str, str], keep: str, transfer: str
    ) -> Slot:
        with self.lock:
            slot = self._begin(session, targets, keep)
            slot.export(transfer)
            return slot

    def _collect(self, slot: Slot, transfer: str, raw: bytes) -> Archive:
        with self.lock:
            return slot.collect(transfer, raw, self.me)

    async def copy(
        self,
        session: str,
        targets: dict[str, str],
        keep: str = "",
        generation: str | None = None,
        *,
        acknowledged: bool = False,
    ) -> tuple[str, list[str]]:
        request: Message = {"session": session}
        if acknowledged is True:
            if generation is not None:
                raise ValueError("manual reconciliation cannot name a generation")
            request["acknowledged"] = True
        elif generation is not None:
            request["generation"] = generation
        transfer = str(uuid7())
        slot = await asyncio.to_thread(self._start, session, targets, keep, transfer)
        path = f"/server/mesh/checkpoints/{transfer}"
        status, raw = await self.http("POST", path, json.dumps(request).encode(), _JSON)
        if status != 200:
            raise _refusal("export", status, raw)
        archive = await asyncio.to_thread(self._collect, slot, transfer, raw)
        peers = [peer for peer in slot.targets if peer != self.me]
        saved = await asyncio.gather(
            *(self._send(peer, slot, archive) for peer in peers)
        )
        return archive.checkpoint, [self.me, *(peer for peer in saved if peer)]

    async def _send(self, peer: str, slot: Slot, archive: Archive) -> str | None:
        try:
            async with asyncio.timeout(90):
                return await self._stream(peer, slot, archive)
        except (
            OSError,
            ValueError,
            asyncio.IncompleteReadError,
            asyncio.LimitOverrunError,
        ):
            return None

    async def _stream(self, peer: str, slot: Slot, archive: Archive) -> str | None:
        offset = 0
        frame: Message = {
            "op": "snapshot",
            "session": slot.session,
            "checkpoint": archive.checkpoint,
            "size": archive.size,
        }
        while True:
            count = min(CHUNK, archive.size - offset)
            data = await asyncio.to_thread(archive.read, offset, count)
            request = {
                **frame,
                "offset": offset,
                "data": base64.b64encode(data).decode(),
            }
            if offset == 0:
                request["targets"] = slot.targets
            reply = await self.notify(peer, request)
            offset += count
            if reply.get("ok") is not True or reply.get("offset") != offset:
                return None
            if offset == archive.size:
                return peer if reply.get("checkpoint") == archive.checkpoint else None

    def _load(self, session: str, checkpoint: str, targets: dict[str, str]) -> Archive:
        with self.lock:
            check_targets(self.me, targets)
            return Slot(self.home, session, targets).load(checkpoint)

    def _discard(self, session: str) -> None:
        with self.lock:
            self.uploads.pop(session, None)
            discard(self.home, session)

    async def discard(self, session: str) -> None:
        """Only after quorum has cancelled the unpublished enrollment."""
        await asyncio.to_thread(self._discard, session)

    async def verify(
        self, session: str, checkpoint: str, targets: dict[str, str]
    ) -> None:
        await asyncio.to_thread(self._load, session, checkpoint, targets)

    async def restore(
        self, session: str, checkpoint: str, targets: dict[str, str]
    ) -> None:
        """Caller holds the promotion reservation until the new home is healthy."""
        archive = await asyncio.to_thread(self._load, session, checkpoint, targets)
        transfer = _Import(self.http, archive)
        async with asyncio.timeout(120):
            await transfer.restore(targets[self.me])


class _Status(BaseModel):
    state: str
    session_id: str
    protocol: int
    received: list[int]
    error: object | None


class _Import:
    def __init__(self, http: Http, archive: Archive) -> None:
        self.http = http
        self.archive = archive
        self.path = f"/transfers/{archive.manifest.id}/import"

    async def _call(
        self, method: str, suffix: str, data: bytes = b"", mime: str = _JSON
    ) -> _Status:
        status, raw = await self.http(method, self.path + suffix, data, mime)
        if status not in (200, 202):
            raise _refusal("import", status, raw)
        reply = _Status.model_validate_json(raw, strict=True)
        manifest = self.archive.manifest
        if reply.session_id != manifest.root or reply.protocol != manifest.protocol:
            raise ValueError("unexpected checkpoint import")
        if reply.error is not None:
            raise ValueError("checkpoint activation failed")
        return reply

    async def _upload(self, received: list[int]) -> None:
        start = self.archive.start
        for i, segment in enumerate(self.archive.manifest.segments):
            offset = received[i]
            if not 0 <= offset <= segment.bytes:
                raise ValueError("invalid staged checkpoint offset")
            while offset < segment.bytes:
                count = min(segment.bytes - offset, CHUNK)
                data = await asyncio.to_thread(self.archive.read, start + offset, count)
                suffix = f"/segments/{i}?offset={offset}"
                await self._call("PUT", suffix, data, "application/octet-stream")
                offset += count
            start += segment.bytes

    async def restore(self, target: str) -> None:
        export = self.archive.export
        query = "?workspace=" + quote(target, safe="")
        reply = await self._call("PUT", query, export.manifest.encode())
        if reply.state == "staging":
            if len(reply.received) != len(self.archive.manifest.segments):
                raise ValueError("missing staged checkpoint offsets")
            await self._upload(reply.received)
        if reply.state in ("staging", "ready"):
            reply = await self._call("POST", "/activate", export.activation.encode())
        while reply.state in ("importing", "installing"):
            await asyncio.sleep(0.5)
            reply = await self._call("GET", "")
        if reply.state != "active":
            raise ValueError("checkpoint did not activate")
