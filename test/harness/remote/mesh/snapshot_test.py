"""Cold copies use native exports, never a projection of remote history."""

import asyncio
import hashlib
import json
from pathlib import Path
from urllib.parse import parse_qs, urlsplit
from uuid import UUID, uuid7

import pytest

from mesh.recovery.archive import CHUNK, LIMIT
from mesh.recovery.snapshot import Snapshots
from mesh.wire import DOCUMENT, Message

ACTIVE = "a" * 64
FIRST = "b" * 64
SECOND = "c" * 64
SESSION = str(uuid7())
GENERATION = "g" * 21 + "A"
PARTS = [b"", b"x" * CHUNK + b"\xff", b"attachment"]


class Homes:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.targets = {
            id: str(root / id / "work & refs") for id in (ACTIVE, FIRST, SECOND)
        }
        for directory in self.targets.values():
            Path(directory).mkdir(parents=True)
        self.owner = Snapshots(root / ACTIVE, ACTIVE, self.notify, self.export)
        self.standbys = {id: self.open(id) for id in (FIRST, SECOND)}
        self.keep = ""
        self.reviewed = False
        self.transfer = ""
        self.broken = ""
        self.requests: list[Message] = []
        self.received = [bytearray() for _ in PARTS]
        self.state = "staging"
        self.calls: list[str] = []

    def open(self, id: str) -> Snapshots:
        return Snapshots(self.root / id, id, self.notify, self.http)

    async def notify(self, target: str, req: Message) -> Message:
        assert len(json.dumps(req).encode()) < DOCUMENT
        self.requests.append(req)
        if self.broken == "drop" and req["offset"] and target == FIRST:
            raise OSError("disconnected")
        if self.broken == "bad ack" and target == SECOND:
            return {"ok": True, "offset": req["size"], "checkpoint": req["checkpoint"]}
        if req["offset"] == 0:
            return await self.standbys[target].incoming(
                ACTIVE, req, self.targets, self.keep
            )
        return await self.standbys[target].incoming(ACTIVE, req)

    async def export(
        self, method: str, path: str, data: bytes, mime: str
    ) -> tuple[int, bytes]:
        self.transfer = path.rsplit("/", 1)[1]
        assert UUID(self.transfer).version == 7
        assert (method, path, mime) == (
            "POST",
            f"/server/mesh/checkpoints/{self.transfer}",
            "application/json",
        )
        body: Message = {"session": SESSION}
        if self.reviewed:
            body["acknowledged"] = True
        elif self.keep:
            body["generation"] = GENERATION
        assert json.loads(data) == body
        if self.broken == "unsupported":
            return 422, b'{"detail":"session has schedules or external bindings"}'
        folder = self.root / ACTIVE / "transfers" / self.transfer / "checkpoint"
        folder.mkdir(parents=True)
        segments = []
        for index, part in enumerate(PARTS):
            (folder / f"{index}.seg").write_bytes(part)
            segments.append(
                {"bytes": len(part), "digest": hashlib.sha256(part).hexdigest()}
            )
        manifest = {
            "protocol": 3,
            "id": self.transfer,
            "root": SESSION,
            "workspace": self.targets[ACTIVE],
            "sessions": [SESSION],
            "segments": segments,
        }
        profile = {
            "session_id": SESSION,
            "model": "example",
            "profile": "local",
            "allow_unfit": True,
        }
        activation = {
            "protocol": 3,
            "sessions": [profile],
            "profiles": {},
            "family": {"origin": "", "host": "", "stubs": []},
        }
        if self.broken == "workspace":
            manifest["workspace"] = "/other"
        if self.broken == "lost export":
            raise OSError("export reply lost")
        if self.broken == "family":
            manifest["sessions"] = [SESSION, str(uuid7())]
        if self.broken == "activation":
            profile["session_id"] = str(uuid7())
        if self.broken == "digest":
            (folder / "2.seg").write_bytes(b"replacement"[: len(PARTS[2])])
        if self.broken == "symlink":
            other = self.root / "unrelated"
            other.write_bytes(PARTS[2])
            (folder / "2.seg").unlink()
            (folder / "2.seg").symlink_to(other)
        export = {
            "manifest": json.dumps(manifest),
            "activation": json.dumps(activation),
        }
        return 200, json.dumps(export).encode()

    async def http(
        self, method: str, path: str, data: bytes, mime: str
    ) -> tuple[int, bytes]:
        self.calls.append(path)
        url = urlsplit(path)
        base = f"/transfers/{self.transfer}/import"
        query = parse_qs(url.query)
        error = None
        if url.path == base:
            assert method == "PUT" and mime == "application/json"
            assert query["workspace"] == [self.targets[FIRST]]
            assert json.loads(data)["sessions"] == [SESSION]
        elif url.path == base + "/activate":
            assert method == "POST" and self.received == PARTS
            assert json.loads(data)["sessions"][0]["profile"] == "local"
            if self.broken == "activation error":
                error = {"code": "transfer_collision"}
            else:
                self.state = "active"
        else:
            assert method == "PUT" and mime == "application/octet-stream"
            index = int(url.path.removeprefix(base + "/segments/"))
            assert len(self.received[index]) == int(query["offset"][0])
            self.received[index].extend(data)
            if self.broken == "interrupt":
                raise OSError("lost reply")
        status = {
            "state": self.state,
            "session_id": SESSION,
            "protocol": 3,
            "received": list(map(len, self.received)),
            "error": error,
        }
        return 200, json.dumps(status).encode()


def test_only_a_local_restore_can_activate_and_resume(tmp_path: Path) -> None:
    async def exercise() -> None:
        homes = Homes(tmp_path)
        stamp, holders = await homes.owner.copy(SESSION, homes.targets)
        assert holders == [ACTIVE, FIRST, SECOND]
        assert not list((tmp_path / ACTIVE / "transfers").iterdir())
        standby = homes.open(FIRST)
        await standby.verify(SESSION, stamp, homes.targets)
        with pytest.raises(ValueError, match="targets changed"):
            await standby.restore(
                SESSION, stamp, {**homes.targets, SECOND: "/different"}
            )
        assert not homes.calls
        homes.broken = "interrupt"
        with pytest.raises(OSError, match="lost reply"):
            await standby.restore(SESSION, stamp, homes.targets)
        homes.broken = "activation error"
        with pytest.raises(ValueError, match="activation failed"):
            await homes.open(FIRST).restore(SESSION, stamp, homes.targets)
        homes.broken = ""
        await homes.open(FIRST).restore(SESSION, stamp, homes.targets)
        await homes.open(FIRST).restore(SESSION, stamp, homes.targets)
        assert homes.state == "active"
        assert sum("activate" in path for path in homes.calls) == 2

    asyncio.run(exercise())


def test_interrupted_rearm_preserves_old_checkpoint_and_counts_only_verified_copies(
    tmp_path: Path,
) -> None:
    async def exercise() -> None:
        homes = Homes(tmp_path)
        homes.keep, _ = await homes.owner.copy(SESSION, homes.targets)
        for failure, peer in [("drop", SECOND), ("bad ack", FIRST)]:
            homes.broken = failure
            stamp, holders = await homes.owner.copy(
                SESSION, homes.targets, homes.keep, GENERATION
            )
            assert holders == [ACTIVE, peer]
            await homes.open(peer).verify(SESSION, stamp, homes.targets)
            for voter in homes.targets:
                await homes.open(voter).verify(SESSION, homes.keep, homes.targets)
        path = tmp_path / FIRST / "mesh/cold" / SESSION / stamp
        raw = path.read_bytes()
        index = raw.index(b"local", raw.index(b'"activation"'))
        path.write_bytes(raw[:index] + b"other" + raw[index + 5 :])
        with pytest.raises(ValueError, match="digest mismatch"):
            await homes.open(FIRST).restore(SESSION, stamp, homes.targets)
        assert not homes.calls

    asyncio.run(exercise())


def test_operator_review_is_explicit_and_excludes_automatic_generation(
    tmp_path: Path,
) -> None:
    async def exercise() -> None:
        homes = Homes(tmp_path)
        homes.keep, _ = await homes.owner.copy(SESSION, homes.targets)
        homes.reviewed = True
        with pytest.raises(ValueError, match="generation"):
            await homes.owner.copy(
                SESSION, homes.targets, homes.keep, GENERATION, acknowledged=True
            )
        stamp, holders = await homes.owner.copy(
            SESSION, homes.targets, homes.keep, acknowledged=True
        )
        assert stamp != homes.keep and holders == [ACTIVE, FIRST, SECOND]
        assert not homes.calls

    asyncio.run(exercise())


def test_export_refusal_names_the_blocker(tmp_path: Path) -> None:
    homes = Homes(tmp_path)
    homes.broken = "unsupported"
    with pytest.raises(ValueError, match="schedules or external bindings"):
        asyncio.run(homes.owner.copy(SESSION, homes.targets))
    assert not homes.requests


def test_export_lost_before_enrollment_is_cleaned_on_abort(tmp_path: Path) -> None:
    async def exercise() -> None:
        homes = Homes(tmp_path)
        homes.broken = "lost export"
        with pytest.raises(OSError, match="export reply lost"):
            await homes.owner.copy(SESSION, homes.targets)
        await homes.open(ACTIVE).discard(SESSION)
        assert not list((tmp_path / ACTIVE / "transfers").iterdir())
        assert not list((tmp_path / ACTIVE / "mesh/cold").iterdir())

    asyncio.run(exercise())


@pytest.mark.parametrize(
    "defect", ["family", "activation", "workspace", "digest", "symlink"]
)
def test_unsafe_export_never_leaves_the_owner(tmp_path: Path, defect: str) -> None:
    homes = Homes(tmp_path)
    homes.broken = defect
    with pytest.raises((ValueError, OSError)):
        asyncio.run(homes.owner.copy(SESSION, homes.targets))
    assert not homes.requests
    assert not list((tmp_path / ACTIVE / "transfers").iterdir())


def test_reject_unknown_voters_wrong_offsets_and_unbounded_frames(
    tmp_path: Path,
) -> None:
    async def exercise() -> None:
        homes = Homes(tmp_path)
        stamp, _ = await homes.owner.copy(SESSION, homes.targets)
        first = homes.requests[0]
        standby = homes.open(FIRST)
        for frame in [
            {**first, "session": "../s"},
            {**first, "size": LIMIT + 1},
            {**first, "op": "activate"},
        ]:
            with pytest.raises(ValueError):
                await standby.incoming(ACTIVE, frame, homes.targets, stamp)
        with pytest.raises(ValueError):
            await standby.incoming("d" * 64, first, homes.targets, stamp)
        await standby.incoming(ACTIVE, first, homes.targets, stamp)
        last = homes.requests[-1]
        with pytest.raises(ValueError):
            await standby.incoming(SECOND, last)
        with pytest.raises(ValueError):
            await standby.incoming(ACTIVE, {**last, "offset": 1})
        await standby.verify(SESSION, stamp, homes.targets)

    asyncio.run(exercise())
