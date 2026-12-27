"""A private checkpoint is one header line followed by the native segments in order."""

import hashlib
import os
import re
import shutil
import stat
from collections.abc import Generator
from contextlib import contextmanager, suppress
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO

from pydantic import BaseModel, ConfigDict, Field

from mesh.membership import key, private, save
from mesh.recovery.identity import session_id

CHUNK = 256 * 1024
LIMIT = 128 * 1024 * 1024
_HEADER = 8 * 1024 * 1024
_SESSIONS = 16
_DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
_DIGEST = re.compile(r"[0-9a-f]{64}")


def digest(value: object) -> str:
    if not isinstance(value, str) or not _DIGEST.fullmatch(value):
        raise ValueError("invalid checkpoint digest")
    return value


def workspace_path(value: object) -> str:
    if not isinstance(value, str) or len(value) > 2048 or "\x00" in value:
        raise ValueError("invalid checkpoint workspace")
    if not Path(value).is_absolute() or ".." in Path(value).parts:
        raise ValueError("expected an absolute checkpoint workspace")
    return value


def check_targets(me: str, targets: dict[str, str]) -> None:
    if len(targets) != 3 or me not in targets:
        raise ValueError("expected three checkpoint voters")
    for voter, name in targets.items():
        key(voter)
        workspace_path(name)
    if not Path(targets[me]).is_dir():
        raise ValueError("checkpoint workspace missing on this machine")


class _Wire(BaseModel):
    model_config = ConfigDict(hide_input_in_errors=True)


class Segment(_Wire):
    bytes: int = Field(ge=0, le=LIMIT)
    digest: str = Field(pattern=r"^[0-9a-f]{64}$")


class Manifest(_Wire):
    protocol: int = Field(ge=3)
    id: str
    root: str
    workspace: str
    sessions: list[str]
    segments: list[Segment] = Field(min_length=1, max_length=8192)

    def size(self, header: bytes) -> int:
        size = len(header) + sum(item.bytes for item in self.segments)
        if len(header) > _HEADER or size > LIMIT:
            raise ValueError("checkpoint too large")
        return size


class _Profile(_Wire):
    session_id: str
    profile: str
    model: str


class _Activation(_Wire):
    protocol: int
    sessions: list[_Profile] = Field(min_length=1, max_length=1)
    profiles: dict[str, str] = Field(default_factory=dict)
    family: dict[str, object] = Field(default_factory=dict)

    def check(self, session: str, protocol: int) -> None:
        want = self.sessions[0]
        if want.session_id != session or self.protocol != protocol:
            raise ValueError("activation does not match checkpoint")
        if not want.profile or not want.model or self.profiles:
            raise ValueError("expected the saved profile and model")
        if self.family.get("stubs", []) != []:
            raise ValueError("cannot restore relatives automatically")


class Export(_Wire):
    manifest: str
    activation: str

    def check(self, session: str) -> Manifest:
        if len(self.manifest.encode()) > 4 * 1024 * 1024:
            raise ValueError("checkpoint manifest exceeds transfer limit")
        manifest = Manifest.model_validate_json(self.manifest, strict=True)
        request = _Activation.model_validate_json(self.activation, strict=True)
        session_id(manifest.id)
        if manifest.sessions != [session] or manifest.root != session:
            raise ValueError("expected a standalone session")
        request.check(session, manifest.protocol)
        return manifest


class _Header(_Wire):
    targets: dict[str, str]
    export: Export


@dataclass(frozen=True)
class Archive:
    path: Path
    checkpoint: str
    export: Export
    manifest: Manifest
    start: int
    size: int

    def read(self, offset: int, count: int) -> bytes:
        with _regular(self.path) as file:
            file.seek(offset)
            return _read(file, count)


def _read(file: BinaryIO, count: int) -> bytes:
    data = file.read(count)
    if len(data) != count:
        raise ValueError("truncated checkpoint")
    return data


def _chunks(file: BinaryIO, count: int) -> Generator[bytes]:
    for n in range(0, count, CHUNK):
        yield _read(file, min(CHUNK, count - n))


@contextmanager
def _regular(
    path: Path, parent: int | None = None, *, append: bool = False
) -> Generator[BinaryIO]:
    access = os.O_WRONLY | os.O_APPEND if append else os.O_RDONLY
    flags = access | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(
        os.open(path, flags, dir_fd=parent), "ab" if append else "rb"
    ) as file:
        info = os.fstat(file.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError("not a regular checkpoint file")
        yield file


def _check(
    file: BinaryIO, session: str, targets: dict[str, str], path: Path
) -> Archive:
    line = file.readline(_HEADER + 1)
    if len(line) > _HEADER or not line.endswith(b"\n"):
        raise ValueError("invalid checkpoint header")
    header = _Header.model_validate_json(line, strict=True)
    if header.targets != targets:
        raise ValueError("checkpoint targets changed")
    manifest = header.export.check(session)
    size = manifest.size(line)
    if os.fstat(file.fileno()).st_size != size:
        raise ValueError("invalid checkpoint size")
    whole = hashlib.sha256(line)
    for item in manifest.segments:
        part = hashlib.sha256()
        for data in _chunks(file, item.bytes):
            part.update(data)
            whole.update(data)
        if part.hexdigest() != item.digest:
            raise ValueError("checkpoint segment digest mismatch")
    stamp = whole.hexdigest()
    return Archive(path / stamp, stamp, header.export, manifest, len(line), size)


def _sync(path: Path) -> None:
    fd = os.open(path, _DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


@contextmanager
def _transfer(home: Path, transfer: str) -> Generator[int]:
    root = os.open(home / "transfers", _DIRECTORY)
    try:
        fd = os.open(session_id(transfer), _DIRECTORY, dir_fd=root)
        try:
            yield fd
        finally:
            os.close(fd)
            with suppress(OSError):
                os.rmdir(transfer, dir_fd=root)
    finally:
        os.close(root)


def _pack(fd: int, segments: list[Segment], out: BinaryIO) -> None:
    folder = os.open("checkpoint", _DIRECTORY, dir_fd=fd)
    try:
        for index, item in enumerate(segments):
            with _regular(Path(f"{index}.seg"), folder) as file:
                if os.fstat(file.fileno()).st_size != item.bytes:
                    raise ValueError("wrong checkpoint segment size")
                out.writelines(_chunks(file, item.bytes))
    finally:
        os.close(folder)


def _cleanup(home: Path, slot: Path) -> None:
    # A crash can leave native segments without an export receipt.
    with (
        suppress(FileNotFoundError),
        _regular(slot / "source") as file,
        _transfer(home, file.read(37).decode()) as fd,
    ):
        shutil.rmtree("checkpoint", dir_fd=fd)


def _root(home: Path) -> Path:
    root = home / "mesh" / "cold"
    private(root.parent)
    private(root)
    return root


def discard(home: Path, session: str) -> None:
    path = _root(home) / session_id(session)
    if path.exists():
        private(path)
        _cleanup(home, path)
        shutil.rmtree(path)
        _sync(path.parent)


class Slot:
    """Keep the committed file until the next owner supplies a newer digest."""

    def __init__(self, home: Path, session: str, targets: dict[str, str]) -> None:
        self.home = home
        self.session = session_id(session)
        self.targets = dict(targets)
        self.path = _root(home) / session
        self.pending = self.path / "pending"

    def begin(self, keep: str) -> None:
        if keep:
            digest(keep)
        if (
            not self.path.exists()
            and len(list(self.path.parent.iterdir())) >= _SESSIONS
        ):
            raise ValueError("too many protected sessions")
        private(self.path)
        for path in self.path.iterdir():
            if path.name != keep and _DIGEST.fullmatch(path.name):
                path.unlink()
        self.pending.unlink(missing_ok=True)
        self.pending.touch(mode=0o600, exist_ok=False)

    def append(self, offset: int, chunk: bytes) -> int:
        with _regular(self.pending, append=True) as file:
            if file.tell() != offset:
                raise ValueError("unexpected checkpoint offset")
            file.write(chunk)
            return file.tell()

    def export(self, transfer: str) -> None:
        _cleanup(self.home, self.path)
        save(self.path / "source", transfer.encode())

    def collect(self, transfer: str, raw: bytes, source: str) -> Archive:
        with _transfer(self.home, transfer) as fd:
            try:
                export = Export.model_validate_json(raw, strict=True)
                manifest = export.check(self.session)
                if (
                    manifest.id != transfer
                    or manifest.workspace != self.targets[source]
                ):
                    raise ValueError("unexpected checkpoint id or workspace")
                header = _Header(targets=self.targets, export=export)
                line = header.model_dump_json().encode() + b"\n"
                manifest.size(line)
                with _regular(self.pending, append=True) as file:
                    if file.tell():
                        raise ValueError("superseded checkpoint")
                    file.write(line)
                    _pack(fd, manifest.segments, file)
            finally:
                shutil.rmtree("checkpoint", dir_fd=fd)
        return self.finish()

    def finish(self, expected: str = "") -> Archive:
        with _regular(self.pending) as file:
            archive = _check(file, self.session, self.targets, self.path)
            if expected and expected != archive.checkpoint:
                raise ValueError("checkpoint digest mismatch")
            os.fsync(file.fileno())
        self.pending.replace(archive.path)
        for directory in (self.path, self.path.parent, self.path.parent.parent):
            _sync(directory)
        return archive

    def load(self, checkpoint: str) -> Archive:
        if not self.path.exists():
            raise ValueError("missing checkpoint")
        private(self.path)
        with _regular(self.path / digest(checkpoint)) as file:
            archive = _check(file, self.session, self.targets, self.path)
            if archive.checkpoint != checkpoint:
                raise ValueError("checkpoint digest mismatch")
            return archive
