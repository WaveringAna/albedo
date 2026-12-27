"""Exercise private homes without starting either public relay service."""

import asyncio
import json
from pathlib import Path
from unittest.mock import patch
from uuid import uuid7

import pytest

from mesh.boards import Boards
from mesh.browsers import OFFLINE, Browsers
from mesh.membership import Peer, Roster, private, save
from mesh.wire import Message

FIRST = Peer("a" * 64, "opal", "https://relay.test/")
SECOND = Peer("b" * 64, "iris", "https://relay.test/")
GROUP = "c" * 64
DEVICE = "d" * 64
ADDRESS = {"endpoint": "e" * 64, "relay": "https://browser.test/"}


def roster(path: Path, me: Peer, peer: Peer) -> Roster:
    private(path)
    book = Roster(path, me, local=False)
    book.add(peer, GROUP)
    return book


def test_browser_imports_expire_and_are_never_reexported(tmp_path: Path) -> None:
    book = roster(tmp_path, FIRST, SECOND)
    grants = Browsers(tmp_path, book)
    save(grants.export, json.dumps({"enabled": True, "signers": []}).encode())
    grants.update(SECOND.id, {"enabled": True, "signers": [DEVICE], **ADDRESS})
    assert json.loads(grants.lease.read_bytes())["signers"] == [DEVICE]
    assert grants.announcement() == {"enabled": True, "signers": []}
    assert grants.route(SECOND.id) == ADDRESS
    grants.stop()
    assert not grants.lease.exists()
    restored = Browsers(tmp_path, book)
    restored.refresh()
    assert restored.lease.exists()
    observed = restored.cache[SECOND.id][0]
    with patch("mesh.browsers.time.time", return_value=observed + OFFLINE):
        restored.refresh()
        assert not restored.lease.exists()
        assert restored.route(SECOND.id) == {}


def test_browser_revoke_removes_keys_and_routes(tmp_path: Path) -> None:
    book = roster(tmp_path, FIRST, SECOND)
    grants = Browsers(tmp_path, book)
    snapshot: Message = {"enabled": True, "signers": [DEVICE], **ADDRESS}
    grants.update(SECOND.id, snapshot)
    grants.update(SECOND.id, {"enabled": False, "signers": [DEVICE]})
    assert not grants.lease.exists()
    grants.update(SECOND.id, snapshot)
    book.revoke(SECOND)
    grants.refresh()
    grants.update(SECOND.id, snapshot)
    assert not grants.lease.exists()
    assert not grants.route(SECOND.id)
    assert not grants.path.exists()


def test_only_fresh_private_browser_records_are_advertised(tmp_path: Path) -> None:
    grants = Browsers(tmp_path, roster(tmp_path, FIRST, SECOND))
    save(grants.export, json.dumps({"enabled": True, "signers": [DEVICE]}).encode())
    with patch(
        "mesh.browsers.time.time", return_value=grants.export.stat().st_mtime + 16
    ):
        assert not grants.announcement()
    grants.export.chmod(0o644)
    assert not grants.announcement()
    with pytest.raises(ValueError, match="machine id"):
        grants.update(SECOND.id, {"enabled": True, "signers": ["not a signer"]})


def test_peers_converge_after_concurrent_writes_and_deletion(tmp_path: Path) -> None:
    async def exercise() -> None:
        one, two = tmp_path / "one", tmp_path / "two"
        a = Boards(one, roster(one, FIRST, SECOND))
        b = Boards(two, roster(two, SECOND, FIRST))
        homes = {FIRST.id: a, SECOND.id: b}
        board = str(uuid7())
        layout = {"windows": {}, "root": {"kind": "canvas"}, "floats": []}
        put: Message = {
            "op": "board-save",
            "id": board,
            "mesh": GROUP,
            "self": FIRST.id,
            "base": None,
            "value": {"name": "first", "layout": layout},
        }
        read: Message = {"op": "board", "id": board}
        first = await a.handle(put)
        assert (await b.handle(put))["status"] == 409
        assert (await a.handle(put))["status"] == 409
        assert (await a.handle({**put, "mesh": "0" * 64, "base": first["revision"]}))[
            "status"
        ] == 409

        async def fetch(home: str, request: Message) -> Message:
            return await homes[home].handle(request)

        await b.pull(FIRST.id, fetch)
        assert await b.handle(read) == first
        update = {**put, "base": first["revision"]}
        await a.handle({**update, "value": {"name": "opal", "layout": layout}})
        second = await b.handle(
            {**update, "self": SECOND.id, "value": {"name": "iris", "layout": layout}}
        )
        await asyncio.gather(a.pull(SECOND.id, fetch), b.pull(FIRST.id, fetch))
        assert await a.handle(read) == await b.handle(read) == second
        moved = {**layout, "root": {"kind": "canvas", "x": 32}}
        fresh = {**put, "base": second["revision"]}
        await a.handle({**fresh, "value": {"name": "rename", "layout": layout}})
        await b.handle(
            {**fresh, "self": SECOND.id, "value": {"name": "iris", "layout": moved}}
        )
        await asyncio.gather(a.pull(SECOND.id, fetch), b.pull(FIRST.id, fetch))
        await asyncio.gather(a.pull(SECOND.id, fetch), b.pull(FIRST.id, fetch))
        merged = await a.handle(read)
        assert merged == await b.handle(read)
        assert merged["value"] == {"name": "rename", "layout": moved}
        await a.handle({**put, "base": merged["revision"], "value": None})
        await b.pull(FIRST.id, fetch)
        again = Boards(two, Roster(two, SECOND, local=False))
        dead = await again.handle(read)
        assert dead["deleted"] and dead["value"] is None
        assert (
            await again.handle({**put, "self": SECOND.id, "base": dead["revision"]})
        )["status"] == 409

    asyncio.run(exercise())
