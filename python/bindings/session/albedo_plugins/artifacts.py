"""Artifacts: web pages the agent makes, from one HTML file to a built app.

Each save uploads only the files the daemon does not have yet (by SHA-256),
then records the version as a manifest of path, hash and size. See
extensions/artifacts/README.md.
"""

import asyncio
import base64
import builtins
import hashlib
import json
import os
import re
from dataclasses import dataclass
from pathlib import Path
from typing import TypedDict

import albedo_trace
from albedo_api import Host, HostError, PythonApi, Record, scoped_host


@dataclass
class _State:
    host: Host | None = None


_STATE = _State()


def _host() -> Host:
    if _STATE.host is None:
        raise RuntimeError("artifacts plugin not initialized")
    return _STATE.host


FILE_LIMIT = 16 * 1024 * 1024
VERSION_LIMIT = 64 * 1024 * 1024
SKIPPED = {".git", ".DS_Store", "node_modules", "__pycache__"}
# A built page that loads its own files from the server root ("/assets/...")
# would reach albedo web's own files instead of the artifact's.
ROOTED = re.compile(r"""(?:src|href)\s*=\s*["']/(?![/])""", re.I)


class Artifact(Record):
    """One artifact at one version: artifact.id and artifact["id"] both work."""

    id: str
    title: str
    version: int
    versions: int
    entry: str
    session: str
    workspace: str
    created_at: int
    updated_at: int
    bytes: int


class _ManifestEntry(TypedDict):
    path: str
    hash: str
    size: int


Files = dict[str, "str | bytes | None"]


async def _host_dict(method: str, args: dict[str, object]) -> dict[str, object]:
    reply = await _host()(method, args)
    if not isinstance(reply, dict):
        raise TypeError(f"expected dict from {method}, got {type(reply).__name__}")
    return reply


def _manifest_entry(raw: object) -> _ManifestEntry:
    if not isinstance(raw, dict):
        raise TypeError("malformed artifact manifest entry")
    path = raw["path"]
    digest = raw["hash"]
    size = raw["size"]
    if (
        not isinstance(path, str)
        or not isinstance(digest, str)
        or type(size) is not int
    ):
        raise TypeError("malformed artifact manifest entry")
    return {"path": path, "hash": digest, "size": size}


def _encoded(value: str | bytes) -> bytes:
    if isinstance(value, str):
        return value.encode("utf-8")
    if isinstance(value, (bytes, bytearray, memoryview)):
        return bytes(value)
    raise TypeError(f"a file is str or bytes, not {type(value).__name__}")


def _walk(directory: str) -> dict[str, bytes]:
    root = Path(directory).expanduser().resolve()
    if not root.is_dir():
        raise FileNotFoundError(f"no such directory: {directory}")
    found: dict[str, bytes] = {}
    total = 0
    for folder, folders, names in os.walk(root):
        folders[:] = sorted(name for name in folders if name not in SKIPPED)
        for name in sorted(names):
            if name in SKIPPED:
                continue
            path = Path(folder) / name
            relative = path.relative_to(root).as_posix()
            size = path.stat().st_size
            if size > FILE_LIMIT:
                raise ValueError(f"{relative} is larger than 16 MiB")
            total += size
            if total > VERSION_LIMIT:
                raise ValueError(f"{directory} holds more than 64 MiB")
            with path.open("rb") as file:
                found[relative] = file.read()
    if not found:
        raise ValueError(f"{directory} is empty")
    return found


def _rooted(files: dict[str, bytes]) -> builtins.list[str]:
    return [
        path
        for path, data in files.items()
        if path.lower().endswith((".html", ".htm"))
        and ROOTED.search(data.decode("utf-8", "replace"))
    ]


async def _upload(files: dict[str, bytes]) -> builtins.list[_ManifestEntry]:
    manifest: builtins.list[_ManifestEntry] = [
        {"path": path, "hash": hashlib.sha256(data).hexdigest(), "size": len(data)}
        for path, data in files.items()
    ]
    by_hash = {entry["hash"]: files[entry["path"]] for entry in manifest}
    raw_missing = await _host()("artifacts.missing", {"hashes": builtins.list(by_hash)})
    if not isinstance(raw_missing, list):
        raise TypeError(
            f"expected list from artifacts.missing, got {type(raw_missing).__name__}"
        )
    missing: builtins.list[str] = []
    for digest in raw_missing:
        if not isinstance(digest, str):
            raise TypeError("artifacts.missing hashes must be strings")
        missing.append(digest)
    gate = asyncio.Semaphore(4)

    async def send(digest: str) -> None:
        async with gate:
            data = base64.b64encode(by_hash[digest]).decode("ascii")
            await _host()("artifacts.upload", {"hash": digest, "data": data})

    await asyncio.gather(*(send(digest) for digest in missing))
    return manifest


def _one_source(html: object, files: object, directory: object) -> None:
    given = [
        name
        for name, value in (("html", html), ("files", files), ("directory", directory))
        if value is not None
    ]
    if len(given) > 1:
        raise ValueError(
            f"give one of html, files or directory, not {' and '.join(given)}"
        )


def _cell() -> str | None:
    capture = albedo_trace.current()
    cell_id = getattr(capture, "id", None)
    return cell_id if isinstance(cell_id, str) else None


async def _save(arguments: dict[str, object]) -> Artifact:
    saved = await _host_dict("artifacts.save", {**arguments, "cell": _cell()})
    raw_artifact = saved["artifact"]
    if not isinstance(raw_artifact, dict):
        raise TypeError("artifacts.save artifact must be a dict")
    artifact = Artifact(raw_artifact)
    albedo_trace.artifact(artifact.id, artifact.version, artifact.title)
    return artifact


class Artifacts:
    async def create(
        self,
        title: str,
        html: str | None = None,
        *,
        files: Files | None = None,
        directory: str | None = None,
        entry: str = "index.html",
    ) -> Artifact:
        """Make an artifact from one page (html), several files (files=
        {path: str | bytes}) or a built app (directory=). It opens beside
        the chat."""
        _one_source(html, files, directory)
        if html is not None:
            tree = {entry: _encoded(html)}
        elif files is not None:
            tree = {
                path: _encoded(value)
                for path, value in files.items()
                if value is not None
            }
        elif directory is not None:
            tree = _walk(directory)
        else:
            raise ValueError("give the page: create(title, html), files= or directory=")
        self._check(tree, entry)
        manifest = await _upload(tree)
        return await _save({"title": title, "entry": entry, "files": manifest})

    async def _update_manifest_files(
        self,
        id: str,
        *,
        html: str | None,
        files: Files | None,
        entry: str | None,
        title: str | None,
    ) -> Artifact:
        current = await _host_dict("artifacts.manifest", {"id": id})
        raw_files = current["files"]
        current_entry = current["entry"]
        if not isinstance(raw_files, list) or not isinstance(current_entry, str):
            raise TypeError("malformed artifacts.manifest reply")
        kept: dict[str, _ManifestEntry] = {}
        for raw_item in raw_files:
            item = _manifest_entry(raw_item)
            kept[item["path"]] = item
        changed: dict[str, bytes] = {}
        if html is not None:
            changed[entry or current_entry] = _encoded(html)
        for path, value in (files or {}).items():
            if value is None:
                if kept.pop(path, None) is None:
                    raise ValueError(f"{path} is not a file of {id}")
            else:
                changed[path] = _encoded(value)
        self._check(changed, None)
        for item in await _upload(changed):
            kept[item["path"]] = item
        return await _save(
            {
                "id": id,
                "title": title,
                "entry": entry,
                "files": builtins.list(kept.values()),
            }
        )

    async def update(
        self,
        id: str,
        html: str | None = None,
        *,
        files: Files | None = None,
        directory: str | None = None,
        entry: str | None = None,
        title: str | None = None,
    ) -> Artifact:
        """Write the next version. html replaces the entry page; files=
        changes only the paths it names (None removes one); directory=
        replaces the whole tree. With only title= it renames."""
        _one_source(html, files, directory)
        if html is None and files is None and directory is None:
            if title is None:
                raise ValueError(
                    "give the next version (html, files= or directory=) or a new title"
                )
            return await _save({"id": id, "title": title})
        if directory is not None:
            tree = _walk(directory)
            self._check(tree, entry)
            manifest = await _upload(tree)
            return await _save(
                {"id": id, "title": title, "entry": entry, "files": manifest}
            )
        return await self._update_manifest_files(
            id, html=html, files=files, entry=entry, title=title
        )

    def _check(self, tree: dict[str, bytes], entry: str | None) -> None:
        if entry is not None and entry not in tree:
            raise ValueError(
                f"the entry page {entry} is not among the files "
                f"({', '.join(sorted(tree)[:8])})"
            )
        rooted = _rooted(tree)
        if rooted:
            raise ValueError(
                f'{rooted[0]} loads files from the server root (src="/..."), '
                "which an artifact cannot serve; use relative paths "
                "(vite: build --base ./, or base: './' in vite.config)"
            )

    async def list(
        self, limit: int = 20, session: str | None = None
    ) -> builtins.list[Artifact]:
        """Artifacts newest change first; session="current" keeps this session's."""
        if session not in (None, "current"):
            raise ValueError('session is None (every session) or "current"')
        items = await _host()(
            "artifacts.list", {"limit": limit, "current": session == "current"}
        )
        if not isinstance(items, list):
            raise TypeError(
                f"expected list from artifacts.list, got {type(items).__name__}"
            )
        artifacts_list: builtins.list[Artifact] = []
        for item in items:
            if not isinstance(item, dict):
                raise TypeError("malformed artifacts.list entry")
            artifacts_list.append(Artifact(item))
        return artifacts_list

    async def get(self, id: str, version: int | None = None) -> Artifact:
        """One version (the latest by default), with files as {path: size}."""
        return Artifact(
            await _host_dict("artifacts.get", {"id": id, "version": version})
        )

    async def read(
        self, id: str, path: str | None = None, version: int | None = None
    ) -> str | bytes:
        """One file of a version, the entry page by default: str for text,
        bytes otherwise."""
        reply = await _host_dict(
            "artifacts.read", {"id": id, "path": path, "version": version}
        )
        encoded = reply["data"]
        if not isinstance(encoded, str):
            raise TypeError("artifacts.read data must be str")
        data = base64.b64decode(encoded)
        try:
            return data.decode("utf-8")
        except UnicodeDecodeError:
            return data

    async def state(self, id: str) -> dict[str, str]:
        """What the page saved in its localStorage."""
        reply = await _host_dict("artifacts.state", {"id": id})
        raw_state = reply["state"]
        if not isinstance(raw_state, str):
            raise TypeError("artifacts.state state must be str")
        loaded = json.loads(raw_state)
        if not isinstance(loaded, dict):
            raise TypeError("artifacts.state JSON must be an object")
        return loaded

    async def errors(self, id: str) -> builtins.list[Record]:
        """What failed in the page, oldest first (the newest 20 are kept)."""
        raw = await _host()("artifacts.errors", {"id": id})
        if not isinstance(raw, list):
            raise TypeError(
                f"expected list from artifacts.errors, got {type(raw).__name__}"
            )
        entries: builtins.list[Record] = []
        for item in raw:
            if not isinstance(item, dict):
                raise TypeError("malformed artifacts.errors entry")
            entries.append(Record(item))
        return entries

    async def url(self, id: str, version: int | None = None) -> str:
        """The page's address on the running albedo web.

        It uses the origin the gateway hands out (its public address, tailnet
        name, or a shared address, else loopback). Without a version it is the
        `latest/` address, which follows updates.
        """
        reply = await _host_dict("artifacts.frame", {"id": id, "version": version})
        frame_path = reply["path"]
        if not isinstance(frame_path, str):
            raise TypeError("artifacts.frame path must be str")
        try:
            origin = await _host()("artifacts.web_origin", {})
        except ArtifactError as error:
            if error.code != "unavailable":
                raise
            raise ArtifactError(
                error.code,
                (
                    "albedo web is not running; start it with "
                    'run("albedo", "web", "--no-open", service=True)'
                ),
            ) from error
        if not isinstance(origin, str):
            raise TypeError(
                f"expected str from artifacts.web_origin, got {type(origin).__name__}"
            )
        return origin.rstrip("/") + frame_path


artifacts = Artifacts()


class ArtifactError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = scoped_host(api.host, ArtifactError)
    return {"artifacts": artifacts, "ArtifactError": ArtifactError}
