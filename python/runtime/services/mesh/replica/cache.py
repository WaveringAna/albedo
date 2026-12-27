"""Immutable replica payloads. Only an atomic manifest replacement publishes a pull."""

import base64
import hashlib
import json
from collections.abc import Iterator, Sequence
from pathlib import Path

from pydantic import BaseModel, Field

from mesh.membership import key, save

type Record = dict[str, object]

MAX_BYTES = 256 * 1024 * 1024
MAX_BLOBS = 8192
CHUNK = 32 * 1024


class ReplicaMissing(ValueError):
    """The holder has no copy of the requested session or asset."""


def encode(value: object) -> bytes:
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode()


class Page(BaseModel):
    blob: str
    count: int
    assets: dict[str, int]


class Artifact(Page):
    version: int


class Cursor(BaseModel):
    generation: str
    sequence: int

    def follows(self, old: Cursor) -> bool:
        return self.generation == old.generation and self.sequence >= old.sequence


class Manifest(BaseModel):
    owner: str
    session: str
    name: str
    high_water: int
    cursor: Cursor | None
    anchor: str
    active: bool
    synced_at: int
    audited_at: int
    pages: list[Page] = Field(default_factory=list)
    artifacts: dict[str, Artifact] = Field(default_factory=dict)

    def assets(self) -> dict[str, int]:
        return {
            digest: size
            for page in [*self.pages, *self.artifacts.values()]
            for digest, size in page.assets.items()
        }

    def summary(self) -> Record:
        return {
            "owner": self.owner,
            "session": self.session,
            "name": self.name[:64],
            "high_water": self.high_water,
            "count": sum(page.count for page in self.pages),
            "synced_at": self.synced_at,
            "read_only": True,
        }


class Cache:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.manifest = path / "manifest.json"
        self.size = 0
        self.files: dict[str, int] = {}

    def load(self) -> Manifest | None:
        try:
            return Manifest.model_validate_json(self.manifest.read_bytes())
        except FileNotFoundError:
            return None

    def collect(self) -> None:
        head = self.load()
        if head is None and not self.path.exists():
            return
        keep = head.assets() if head else {}
        for file in self.path.iterdir():
            if file != self.manifest and file.name not in keep:
                file.unlink()
        if head is None:
            self.path.rmdir()

    def save(self, data: bytes, assets: dict[str, int]) -> str:
        digest = hashlib.sha256(data).hexdigest()
        if digest not in self.files:
            self.size += len(data)
            if self.size > MAX_BYTES or len(self.files) >= MAX_BLOBS:
                raise ValueError("replica pull exceeds capacity")
            self.files[digest] = len(data)
            save(self.path / digest, data)
        assets[digest] = len(data)
        return digest

    def versions(self, artifact: Artifact) -> dict[int, Record]:
        history = json.loads((self.path / artifact.blob).read_bytes())
        return {item["version"]: item for item in history}

    def publish(self, head: Manifest) -> None:
        assets = head.assets()
        if len(assets) > MAX_BLOBS or sum(assets.values()) > MAX_BYTES:
            raise ValueError("replica exceeds capacity")
        save(self.manifest, head.model_dump_json().encode())

    def read(self, head: Manifest, request: Record) -> Record:
        offset = request.get("offset", 0)
        if type(offset) is not int or not 0 <= offset <= MAX_BYTES:
            raise ValueError("invalid replica offset")
        blob = request.get("blob")
        if blob is not None:
            return self._chunk(head, blob, offset)
        pages = head.pages
        if request.get("view") == "artifacts":
            pages = list(head.artifacts.values())
        items: list[Record] = []
        size = 0
        for row in self._rows(pages, offset):
            size += len(json.dumps(row).encode())
            if size > 56_000 or len(items) == 100:
                return {"items": items, "next": offset + len(items)}
            items.append(row)
        return {"items": items, "next": None}

    def _chunk(self, head: Manifest, blob: object, offset: int) -> Record:
        digest = key(blob)
        if digest not in head.assets():
            raise ReplicaMissing("unknown replica content")
        with (self.path / digest).open("rb") as file:
            file.seek(offset)
            data = file.read(CHUNK + 1)
        return {
            "data": base64.b64encode(data[:CHUNK]).decode(),
            "next": offset + CHUNK if len(data) > CHUNK else None,
        }

    def _rows(self, pages: Sequence[Page], offset: int) -> Iterator[Record]:
        for page in pages:
            if offset >= page.count:
                offset -= page.count
                continue
            rows = json.loads((self.path / page.blob).read_bytes())
            for index in range(offset, len(rows)):
                row = rows[index]
                if len(json.dumps(row)) > 56_000:
                    yield {
                        "id": row["id"],
                        "kind": row.get("kind"),
                        "page_blob": page.blob,
                        "index": index,
                    }
                else:
                    yield row
            offset = 0
