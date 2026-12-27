"""Per-board snapshots. Concurrent writers order equal Lamport ticks by machine id."""

import asyncio
import json
import re
from collections.abc import Awaitable, Callable
from pathlib import Path
from uuid import UUID

from mesh.membership import Roster, private, save
from mesh.wire import Message

BOARD_LIMIT = 512 * 1024
MAX_BOARDS = 256
MAX_STORAGE = 32 * 1024 * 1024
MAX_BATCH = 8
_REVISION = re.compile(r"([1-9][0-9]{0,17}):([0-9a-f]{64})")
type Stamp = tuple[int, str]
type Fetch = Callable[[str, Message], Awaitable[Message]]


def _id(value: object) -> str:
    if not isinstance(value, str) or len(value) != 36 or str(UUID(value)) != value:
        raise ValueError("invalid board id")
    return value


def _stamp(value: object) -> Stamp:
    if not isinstance(value, str) or not (found := _REVISION.fullmatch(value)):
        raise ValueError("invalid board revision")
    return int(found[1]), found[2]


def _check(value: object) -> None:
    if value is None:
        return
    if not isinstance(value, dict) or set(value) != {"layout", "name"}:
        raise ValueError("invalid board")
    name, layout = value["name"], value["layout"]
    if not isinstance(name, str) or not 0 < len(name.encode()) <= 1024:
        raise ValueError("invalid board name")
    if (
        not isinstance(layout, dict)
        or not layout
        or not isinstance(layout.get("windows"), dict)
    ):
        raise ValueError("invalid board windows")
    if (
        not layout.get("root")
        or not isinstance(layout.get("root"), dict)
        or not isinstance(layout.get("floats"), list)
    ):
        raise ValueError("invalid board layout")


def _encode(value: object) -> bytes:
    return json.dumps(
        value, ensure_ascii=False, separators=(",", ":"), allow_nan=False
    ).encode()


def _error(status: int, reason: str) -> Message:
    return {"ok": False, "status": status, "error": reason}


class Boards:
    def __init__(self, root: Path, roster: Roster) -> None:
        self.roster = roster
        self.root = root / "boards"
        self.lock = asyncio.Lock()
        self.index: dict[str, Message] = {}
        self.sizes: dict[str, int] = {}
        private(self.root)
        for path in self.root.glob("*.json"):
            data = path.read_bytes()
            entry = json.loads(data)
            if _id(entry["id"]) != path.stem or entry["mesh"] != roster.mesh:
                raise ValueError("board identity mismatch")
            _stamp(entry["revision"])
            self._remember(entry, len(data))

    def _remember(self, entry: Message, size: int) -> None:
        ident = _id(entry["id"])
        self.index[ident] = {
            "id": ident,
            "revision": entry["revision"],
            "name_at": entry.get("name_at", entry["revision"]),
            "layout_at": entry.get("layout_at", entry["revision"]),
            "deleted": entry["value"] is None,
        }
        self.sizes[ident] = size

    def _list(self) -> Message:
        return {
            "mesh": self.roster.mesh,
            "self": self.roster.me.id,
            "boards": list(self.index.values()),
        }

    def _read(self, ident: str) -> Message:
        if ident not in self.index:
            return _error(404, "board not found")
        return json.loads((self.root / f"{ident}.json").read_bytes())

    def _store(
        self, ident: str, revision: str, value: object, stamps: Message
    ) -> Message:
        _check(value)
        if any(
            _stamp(stamps[field]) > _stamp(revision)
            for field in ("name_at", "layout_at")
        ):
            raise ValueError("invalid field revision")
        entry: Message = {
            "id": ident,
            "mesh": self.roster.mesh,
            "revision": revision,
            "name_at": stamps["name_at"],
            "layout_at": stamps["layout_at"],
            "value": value,
            "deleted": value is None,
        }
        data = _encode(entry)
        if len(data) > BOARD_LIMIT + 512 or len(_encode(value)) > BOARD_LIMIT:
            return _error(413, "board too large")
        size = sum(self.sizes.values()) - self.sizes.get(ident, 0) + len(data)
        if size > MAX_STORAGE or (
            ident not in self.index and len(self.index) >= MAX_BOARDS
        ):
            return _error(413, "board storage full")
        save(self.root / f"{ident}.json", data)
        self._remember(entry, len(data))
        return entry

    def _write(self, ident: str, req: Message) -> Message:
        if req.get("mesh") != self.roster.mesh or req.get("self") != self.roster.me.id:
            return _error(409, "mesh changed")
        previous = self.index.get(ident, {})
        base = previous.get("revision")
        if previous.get("deleted") or req["base"] != base:
            return _error(409, "board changed")
        if base is None and req["value"] is None:
            return _error(400, "cannot delete an unknown board")
        tick = 1 if base is None else _stamp(base)[0] + 1
        revision = f"{tick}:{self.roster.me.id}"
        value = req["value"]
        stamps = self._changes(ident, revision, value)
        return self._store(ident, revision, value, stamps)

    def _changes(self, ident: str, revision: str, value: object) -> Message:
        stamps: Message = {"name_at": revision, "layout_at": revision}
        if not isinstance(value, dict) or ident not in self.index:
            return stamps
        old = self._read(ident)["value"]
        if isinstance(old, dict):
            for field in ("name", "layout"):
                if value.get(field) == old[field]:
                    stamps[field + "_at"] = self.index[ident][field + "_at"]
        return stamps

    async def handle(self, req: Message) -> Message:
        if not self.roster.mesh:
            return _error(404, "no joined mesh")
        async with self.lock:
            try:
                return await asyncio.to_thread(self._handle, req)
            except ValueError, KeyError, RecursionError:
                return _error(400, "invalid board request")

    def _handle(self, req: Message) -> Message:
        if req["op"] == "boards":
            return self._list()
        ident = _id(req.get("id"))
        if req["op"] == "board":
            return self._read(ident)
        if req["op"] == "board-save":
            return self._write(ident, req)
        return _error(400, "unknown board operation")

    def _newer(self, ident: str, summary: Message) -> bool:
        current = self.index.get(ident)
        if current is None:
            return True
        if current["deleted"] != summary["deleted"]:
            return summary["deleted"] is True
        return any(
            _stamp(summary.get(field, summary["revision"])) > _stamp(current[field])
            for field in ("revision", "name_at", "layout_at")
        )

    def _merge(self, ident: str, other: Message) -> Message:
        # Each field keeps its own stamp. A new aggregate revision makes a
        # combined value visible even to readers of the winning revision.
        revision = str(other["revision"])
        stamps: Message = {k: other.get(k, revision) for k in ("name_at", "layout_at")}
        value = other["value"]
        _check(value)
        current = self.index.get(ident)
        if current and isinstance(value, dict):
            ours = self._read(ident)["value"]
            if not isinstance(ours, dict):
                raise ValueError("board already deleted")
            value = value.copy()
            for field in ("name", "layout"):
                k = field + "_at"
                if _stamp(current[k]) > _stamp(stamps[k]):
                    stamps[k] = current[k]
                    value[field] = ours[field]
            existing = _stamp(current["revision"])
            if existing >= _stamp(revision) or value != other["value"]:
                tick = max(existing[0], _stamp(revision)[0]) + 1
                revision = f"{tick}:{self.roster.me.id}"
        return self._store(ident, revision, value, stamps)

    async def _pull(self, source: str, summary: Message, fetch: Fetch) -> bool:
        ident = _id(summary.get("id"))
        async with self.lock:
            if not self._newer(ident, summary):
                return False
        body = await fetch(source, {"op": "board", "id": ident})
        if body.get("mesh") != self.roster.mesh or body.get("id") != ident:
            raise ValueError("board source mismatch")
        revision = body.get("revision")
        if not isinstance(revision, str) or body.get("deleted") is not (
            body["value"] is None
        ):
            raise ValueError("invalid board record")
        async with self.lock:
            self.roster.lookup(source)
            if self._newer(ident, body):
                result = await asyncio.to_thread(self._merge, ident, body)
                if result.get("ok") is False:
                    raise ValueError("cannot store board")
        return True

    async def pull(self, source: str, fetch: Fetch) -> None:
        directory = await fetch(source, {"op": "boards"})
        summaries = directory.get("boards")
        if directory.get("self") != source or directory.get("mesh") != self.roster.mesh:
            raise ValueError("board directory mismatch")
        if not isinstance(summaries, list) or len(summaries) > MAX_BOARDS:
            raise ValueError("invalid board directory")
        count = 0
        for summary in summaries:
            if isinstance(summary, dict) and await self._pull(source, summary, fetch):
                count += 1
                if count >= MAX_BATCH:
                    break
