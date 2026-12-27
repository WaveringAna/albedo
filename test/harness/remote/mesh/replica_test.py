"""Replica tests drive the real scheduler API without a network or a live daemon."""

import asyncio
import base64
import json
from pathlib import Path
from typing import Any

import pytest

from mesh.replica import Replicas

OWNER = "a" * 64
FOLLOWER = "b" * 64
SESSION = "/sessions/s"
HISTORY = SESSION + "/history"
ARTIFACTS = "/extensions/artifacts/items?session=s"
OFFER = {"op": "replicate", "session": "s", "peers": ["box"]}


def row(position: int, text: str) -> dict[str, Any]:
    return {
        "id": str(position),
        "position": position,
        "kind": "user",
        "input_id": f"user-{position}",
        "content": [{"kind": "text", "text": text}],
    }


class Homes:
    def __init__(self, directory: Path) -> None:
        self.directory = directory
        self.seen: list[str] = []
        self.api: dict[str, object] = {ARTIFACTS: {"items": [], "next": None}}
        self.owner = self.open(OWNER)
        self.follower = self.open(FOLLOWER)

    def open(self, machine: str) -> Replicas:
        home = self.directory / machine
        home.mkdir(exist_ok=True)

        def resolve(label: str) -> str:
            peer = FOLLOWER if label == "box" else label
            if peer not in (OWNER, FOLLOWER):
                raise ValueError("unpaired")
            return peer

        async def get(peer: str, path: str) -> tuple[int, bytes]:
            assert peer == OWNER
            self.seen.append(path)
            response = self.api[path]
            if isinstance(response, int):
                return response, b""
            if isinstance(response, bytes):
                return 200, response
            return 200, json.dumps(response).encode()

        async def notify(peer: str, msg: dict[str, object]) -> dict[str, object]:
            other = self.owner if peer == OWNER else self.follower
            return await other.incoming(machine, msg)

        return Replicas(home, machine, resolve, get, notify)

    def snapshot(self, *rows: dict[str, Any], sequence: int) -> None:
        history = {"items": list(rows[-1:]), "high_water": len(rows)}
        snapshot = {
            "id": "s",
            "name": "notes",
            "history": history,
            "cursor": {"generation": "actor", "sequence": sequence},
            "status": {"phase": "idle"},
            "pending_inputs": [{"id": "do-not-run"}],
        }
        self.api[SESSION] = self.api[SESSION + "?tail=1"] = snapshot
        self.api[HISTORY + "?after=0"] = {
            "items": rows,
            "high_water": len(rows),
            "newer": None,
        }

    async def start(self) -> None:
        assert (await self.owner.handle(dict(OFFER)))["peers"] == [FOLLOWER]
        await self.owner.sync()
        await self.follower.sync()

    async def read(self, **fields: object) -> dict[str, Any]:
        result = await self.follower.handle({"op": "replica", "session": "s", **fields})
        assert result["read_only"] and result["owner"] == OWNER
        assert len(json.dumps(result)) < 65536
        return result

    async def blob(self, item: dict[str, Any]) -> bytes:
        offset = 0
        data = bytearray()
        while True:
            response = await self.read(blob=item["blob"], offset=offset)
            data.extend(base64.b64decode(response["data"]))
            if response["next"] is None:
                return bytes(data)
            offset = response["next"]


def test_recovery_and_authority(tmp_path: Path) -> None:
    async def exercise() -> None:
        homes = Homes(tmp_path)
        a, b, c = row(1, "one"), row(2, "two"), row(3, "three")
        homes.snapshot(a, sequence=1)
        await homes.start()
        homes.owner = homes.open(OWNER)
        homes.follower = homes.open(FOLLOWER)
        assert (await homes.read())["items"] == [a]
        homes.seen.clear()
        homes.snapshot(a, b, c, sequence=3)
        homes.api[HISTORY + "?before=2&limit=1"] = {"items": [a]}
        homes.api[HISTORY + "?after=1"] = {
            "items": [b],
            "newer": "more+",
            "high_water": 3,
        }
        next_page = HISTORY + "?next=more%2B"
        homes.api[next_page] = 503
        await homes.follower.sync()
        assert (await homes.read())["items"] == [a]
        homes.api[next_page] = {"items": [c], "newer": None, "high_water": 3}
        await homes.follower.sync()
        assert (await homes.read())["items"] == [a, b, c]
        assert HISTORY + "?after=0" not in homes.seen
        homes.snapshot(a, b, row(3, "reused"), sequence=4)
        await homes.follower.sync()
        assert (await homes.read())["items"][-1] == row(3, "reused")
        homes.snapshot(a, sequence=5)
        await homes.follower.sync()
        assert (await homes.read())["items"] == [a]
        with pytest.raises(ValueError):
            await homes.owner.handle({**OFFER, "peers": ["unknown"]})
        with pytest.raises(ValueError):
            await homes.follower.incoming(OWNER, dict(OFFER))
        with pytest.raises(ValueError):
            await homes.read(blob="../policy.json")
        await homes.owner.handle({**OFFER, "peers": []})
        await homes.follower.sync()
        with pytest.raises(ValueError):
            await homes.read()
        await homes.start()
        homes.api[SESSION + "?tail=1"] = 410
        await homes.follower.sync()
        assert not (await homes.open(FOLLOWER).handle({"op": "replicas"}))["replicas"]

    asyncio.run(exercise())


def test_rewind_past_old_head_and_large_row_recovery(tmp_path: Path) -> None:
    async def exercise() -> None:
        homes = Homes(tmp_path)
        homes.snapshot(row(1, "gone"), sequence=1)
        await homes.start()
        newer = row(1, "z" * 80_000)
        homes.snapshot(newer, row(2, "second"), sequence=2)
        homes.api[HISTORY + "?before=2&limit=1"] = {"items": [newer]}
        await homes.follower.sync()
        large, after = (await homes.read())["items"]
        assert after == row(2, "second")
        data = await homes.blob({"blob": large["page_blob"]})
        assert json.loads(data)[large["index"]] == newer

    asyncio.run(exercise())


def test_bytes_survive_without_capabilities_or_workspace_paths(tmp_path: Path) -> None:
    async def exercise() -> None:
        homes = Homes(tmp_path)
        upload = b"upload" * 8000
        a = row(1, "not a file path")
        a["files"] = [{"name": "foo", "size": len(upload)}, {"name": "gone", "size": 2}]
        image = {"url": HISTORY + "/1/image-0?v=abc", "field": "image-0", "bytes": 3}
        ref = {"field": "body", "bytes": 3, "url": "/not-trusted"}
        a["content"] += [
            {"kind": "image", "image": {"reference": image}},
            {"kind": "reference", "reference": ref},
        ]
        homes.snapshot(a, sequence=1)
        homes.api[HISTORY + "/1/attachments/0?input_id=user-1"] = upload
        homes.api[HISTORY + "/1/attachments/1?input_id=user-1"] = 404
        homes.api[image["url"]] = b"img"
        content = HISTORY + "/content?entries=1:body"
        part = {"entry_id": "1", "field": "body", "offset_bytes": 0, "text": "é"}
        homes.api[content] = {"parts": [part], "next": "more"}
        homes.api[content + "&next=more"] = {
            "parts": [{**part, "offset_bytes": 2, "text": "!"}],
            "next": None,
        }
        artifact = "a12345678901"
        key = "c" * 32
        item = {
            "id": artifact,
            "key": key,
            "version": 1,
            "session_id": "s",
            "title": "notes",
        }
        homes.api[ARTIFACTS] = {"items": [item], "next": None}
        detail = f"/extensions/artifacts/items/{artifact}"
        first = {"version": 1, "files": [{"path": "#?.html", "size": 4}]}
        homes.api[detail] = {**item, "history": [first]}
        url = f"/extensions/artifacts/frame/{artifact}.{key}/1/.albedo/file"
        homes.api[url + "?name=%23%3F.html&raw=true"] = b"html"
        await homes.start()
        homes.seen.clear()
        await homes.follower.sync()
        assert homes.seen == [SESSION + "?tail=1", ARTIFACTS]
        homes.follower = homes.open(FOLLOWER)
        saved = (await homes.read())["items"][0]
        assert await homes.blob(saved["files"][0]) == upload
        assert saved["files"][1]["unavailable"]
        assert await homes.blob(saved["content"][1]) == b"img"
        assert await homes.blob(saved["content"][2]) == "é!".encode()
        version = (await homes.read(view="artifacts"))["items"][0]
        assert await homes.blob(version["files"][0]) == b"html"
        item["version"] = 2
        second = {"version": 2, "files": [{"path": "index.html", "size": 3}]}
        homes.api[detail] = {**item, "history": [second, first]}
        frame = f"/extensions/artifacts/frame/{artifact}.{key}/2/.albedo/file"
        homes.api[frame + "?name=index.html&raw=true"] = b"new"
        await homes.follower.sync()
        assert not any(path.startswith(url) for path in homes.seen)
        newest, prior = (await homes.read(view="artifacts"))["items"]
        assert await homes.blob(newest["files"][0]) == b"new"
        assert prior == version
        await asyncio.to_thread(check_contents)
        homes.api[ARTIFACTS] = {"items": [], "next": None}
        await homes.follower.sync()
        assert not (await homes.read(view="artifacts"))["items"]

    def check_contents() -> None:
        for path in tmp_path.rglob("*"):
            if path.is_file():
                data = path.read_bytes()
                assert b"c" * 32 not in data
                assert b"do-not-run" not in data

    asyncio.run(exercise())
