"""Pull public projections. Never follow a URL or filesystem path from history."""

import asyncio
import hashlib
import json
import re
import time
from collections.abc import Awaitable, Callable
from urllib.parse import quote

from mesh.replica.cache import Artifact, Cache, Cursor, Manifest, Page, Record, encode

type Request = Callable[[str, str], Awaitable[tuple[int, bytes]]]


def text(value: object) -> str:
    if not isinstance(value, str) or not value:
        raise ValueError("expected a nonempty string")
    return value


def identity(value: object) -> str:
    label = text(value)
    if not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}", label):
        raise ValueError("invalid resource id")
    return label


def number(value: object) -> int:
    if type(value) is not int or value < 0:
        raise ValueError("invalid counter")
    return value


def record(value: object) -> Record:
    if not isinstance(value, dict) or not value:
        raise ValueError("expected an object")
    return value


def records(value: object) -> list[Record]:
    if not isinstance(value, list) or len(value) > 8192:
        raise ValueError("expected an array")
    return [record(row) for row in value]


def anchor(page: Record) -> str:
    return hashlib.sha256(encode(page["items"])).hexdigest()


class Pull:
    def __init__(
        self, cache: Cache, request: Request, owner: str, session: str
    ) -> None:
        self.cache = cache
        self.request = request
        self.owner = owner
        self.session = session
        self.path = f"/sessions/{session}"
        self.remaining = 4096

    async def _get(self, path: str, *, optional: bool = False) -> bytes | None:
        self.remaining -= 1
        if self.remaining < 0:
            raise ValueError("too many replica requests")
        status, body = await self.request(self.owner, path)
        if optional and status == 404:
            return None
        if status != 200 or len(body) > 32 * 1024 * 1024:
            raise ValueError("owner resource unavailable")
        return body

    async def _json(self, path: str) -> Record:
        body = await self._get(path)
        if not body or len(body) > 1024 * 1024:
            raise ValueError("invalid replica response")
        return record(json.loads(body))

    async def _save(self, data: bytes, assets: dict[str, int]) -> str:
        return await asyncio.to_thread(self.cache.save, data, assets)

    async def _reference(self, entry: str, ref: Record) -> bytes:
        field = identity(ref["field"])
        query = f"{self.path}/history/content?entries={entry}:{field}"
        url = query
        data = bytearray()
        while True:
            page = await self._json(url)
            for part in records(page["parts"]):
                if part["entry_id"] != entry or part["field"] != field:
                    raise ValueError("wrong history reference")
                if part["offset_bytes"] != len(data):
                    raise ValueError("invalid content offset")
                data.extend(text(part["text"]).encode())
            if len(data) > 32 * 1024 * 1024:
                raise ValueError("oversized history reference")
            if page["next"] is None:
                break
            url = query + "&next=" + quote(text(page["next"]), safe="")
        if len(data) != ref["bytes"]:
            raise ValueError("incomplete history reference")
        return bytes(data)

    async def _download(self, url: str, file: Record, assets: dict[str, int]) -> None:
        data = await self._get(url, optional=True)
        if data is None:
            file.pop("blob", None)
            file["unavailable"] = True
        elif len(data) == file["size"]:
            file["blob"] = await self._save(data, assets)
        else:
            raise ValueError("file size mismatch")

    async def _content(self, row: Record, assets: dict[str, int]) -> None:
        entry = identity(row["id"])
        base = f"{self.path}/history/{entry}"
        for index, file in enumerate(records(row.get("files", []))):
            input_id = quote(text(row["input_id"]), safe="")
            url = f"{base}/attachments/{index}?input_id={input_id}"
            await self._download(url, file, assets)
        for part in records(row["content"]):
            if part["kind"] == "reference":
                data = await self._reference(entry, record(part["reference"]))
                part["blob"] = await self._save(data, assets)
            elif part["kind"] == "image":
                ref = record(record(part["image"])["reference"])
                asset: Record = {"size": ref["bytes"]}
                path = f"{base}/{identity(ref['field'])}"
                version = text(ref["url"]).partition("?v=")[2]
                if version:
                    path += "?v=" + quote(version, safe="")
                await self._download(path, asset, assets)
                part.update(asset)

    async def _artifact(
        self, artifact: str, version: int, saved: Artifact | None
    ) -> Artifact:
        detail = await self._json(f"/extensions/artifacts/items/{artifact}")
        if detail["session_id"] != self.session or detail["version"] != version:
            raise ValueError("artifact changed during sync")
        key = identity(detail["key"])
        assets: dict[str, int] = {}
        previous = await asyncio.to_thread(self.cache.versions, saved) if saved else {}
        history = records(detail["history"])
        for item in history:
            item.update(id=artifact, title=detail["title"])
            old = previous.get(number(item["version"]))
            if old is not None:
                item["files"] = old["files"]
                for file in records(old["files"]):
                    assets[text(file["blob"])] = number(file["size"])
                continue
            frame = f"{artifact}.{key}/{number(item['version'])}"
            prefix = f"/extensions/artifacts/frame/{frame}"
            for file in records(item["files"]):
                name = quote(text(file["path"]), safe="")
                url = f"{prefix}/.albedo/file?name={name}&raw=true"
                await self._download(url, file, assets)
                if "blob" not in file:
                    raise ValueError("missing artifact file")
        blob = await self._save(encode(history), assets)
        return Artifact(version=version, blob=blob, count=len(history), assets=assets)

    async def _artifacts(self, head: Manifest, previous: Manifest | None) -> None:
        prior = previous.artifacts if previous else {}
        query = f"/extensions/artifacts/items?session={self.session}"
        url = query
        while True:
            body = await self._get(url, optional=True)
            if body is None and url == query:
                head.artifacts = prior
                return
            page = record(json.loads(body or b""))
            for item in records(page["items"]):
                artifact = identity(item["id"])
                version = number(item["version"])
                saved = prior.get(artifact)
                if saved is None or saved.version != version:
                    saved = await self._artifact(artifact, version, saved)
                head.artifacts[artifact] = saved
            if page["next"] is None:
                return
            url = query + "&next=" + quote(text(page["next"]), safe="")

    async def _snapshot(self) -> Manifest | None:
        status, body = await self.request(self.owner, self.path + "?tail=1")
        if status in (404, 410):
            return None
        if status != 200 or len(body) > 1024 * 1024:
            raise ValueError("owner snapshot unavailable")
        snapshot = record(json.loads(body))
        if snapshot["id"] != self.session:
            raise ValueError("unexpected session")
        page = record(snapshot["history"])
        now = int(time.time())
        return Manifest(
            owner=self.owner,
            session=self.session,
            name=text(snapshot["name"]),
            active=record(snapshot["status"])["phase"] != "idle",
            cursor=Cursor.model_validate(snapshot["cursor"])
            if snapshot["cursor"]
            else None,
            anchor=anchor(page),
            high_water=number(page["high_water"]),
            synced_at=now,
            audited_at=now,
        )

    async def _can_append(self, old: Manifest, head: Manifest) -> bool:
        if old.high_water > head.high_water or head.synced_at - old.audited_at >= 3600:
            return False
        if old.cursor and (not head.cursor or not head.cursor.follows(old.cursor)):
            return False
        if old.high_water == head.high_water:
            return old.anchor == head.anchor and (
                head.active or old.cursor == head.cursor
            )
        # A rewind can reuse positions before the next poll. Verify the old end.
        page = await self._json(
            f"{self.path}/history?before={old.high_water + 1}&limit=1"
        )
        return anchor(page) == old.anchor

    async def _history(self, head: Manifest, after: int) -> None:
        url = f"{self.path}/history?after={after}"
        while True:
            page = await self._json(url)
            if number(page["high_water"]) != head.high_water:
                raise ValueError("history changed during pull")
            rows = records(page["items"])
            if rows:
                assets: dict[str, int] = {}
                for row in rows:
                    await self._content(row, assets)
                blob = await self._save(encode(rows), assets)
                head.pages.append(Page(blob=blob, count=len(rows), assets=assets))
            if page["newer"] is None:
                return
            token = quote(text(page["newer"]), safe="")
            url = f"{self.path}/history?next={token}"

    async def capture(self, old: Manifest | None) -> Manifest | None:
        head = await self._snapshot()
        if head is None:
            return None
        after = 0
        append = old is not None and await self._can_append(old, head)
        if append and old:
            after = old.high_water
            head.pages = old.pages.copy() if head.high_water > after else old.pages
            head.audited_at = old.audited_at
        if not append or head.high_water > after:
            await self._history(head, after)
        await self._artifacts(head, old)
        if old is None or head.pages is not old.pages:
            return head
        if head.artifacts != old.artifacts or head.name != old.name:
            return head
        return old
