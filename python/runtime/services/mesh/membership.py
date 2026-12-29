"""Persist verified peer identities separately from routes and invitation secrets."""

import base64
import binascii
import json
import os
import re
import secrets
import socket
import stat
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit

MAX_MEMBERS = 32
MAX_REMOVALS = 128
LIFETIME = 300
PREFIX = "albedo1"
_KEY = re.compile(r"[0-9a-f]{64}")
_ALIAS = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,62}")


def private(path: Path) -> None:
    path.mkdir(mode=0o700, exist_ok=True)
    info = path.lstat()
    if (
        not stat.S_ISDIR(info.st_mode)
        or info.st_uid != os.getuid()
        or info.st_mode & 0o077
    ):
        raise ValueError(f"not a private directory: {path}")


def save(path: Path, data: bytes) -> None:
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        pending = Path(tmp.name)
        try:
            tmp.write(data)
            tmp.flush()
            os.fsync(tmp.fileno())
            tmp.close()
            pending.replace(path)
            fd = os.open(path.parent, os.O_RDONLY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
        finally:
            pending.unlink(missing_ok=True)


def key(value: object) -> str:
    if not isinstance(value, str) or not _KEY.fullmatch(value):
        raise ValueError("invalid machine id")
    return value


def name(value: object) -> str:
    if not isinstance(value, str) or not _ALIAS.fullmatch(value):
        raise ValueError("expected a machine name of 1 to 63 letters, digits, _ or -")
    return value


def machine_name() -> str:
    return name(socket.gethostname().split(".")[0])


def _route(record: dict[str, object], *, local: bool) -> str:
    route = record.get("addr" if local else "relay")
    if not isinstance(route, str) or len(route) > 512:
        raise ValueError("invalid mesh route or incompatible relay mode")
    if local:
        if not re.fullmatch(r"127[.]0[.]0[.]1:[0-9]{1,5}", route):
            raise ValueError("expected a loopback address")
        if not 0 < int(route.split(":")[1]) <= 65535:
            raise ValueError("invalid loopback port")
    else:
        url = urlsplit(route)
        if url.scheme != "https" or not url.hostname or url.username is not None:
            raise ValueError("invalid mesh relay")
        if url.path not in ("", "/") or url.query or url.fragment:
            raise ValueError("mesh relay must be an https origin")
    return route


@dataclass(frozen=True)
class Peer:
    id: str
    name: str
    route: str

    @classmethod
    def parse(cls, value: object, *, local: bool) -> Peer:
        if not isinstance(value, dict) or not value:
            raise ValueError("missing machine record")
        return cls(
            key(value.get("id")), name(value.get("name")), _route(value, local=local)
        )

    def public(self) -> dict[str, str]:
        return {"id": self.id, "name": self.name}

    def address(self) -> dict[str, str]:
        field = "relay" if self.route.startswith("https://") else "addr"
        return {"id": self.id, field: self.route}

    def record(self) -> dict[str, str]:
        return {**self.address(), "name": self.name}


class Roster:
    def __init__(self, directory: Path, me: Peer, *, local: bool) -> None:
        self.path = directory / "members.json"
        self.me = me
        self.local = local
        self.peers: dict[str, Peer] = {}
        self.removed: set[str] = set()
        self.mesh = ""
        try:
            document = json.loads(self.path.read_bytes())
        except FileNotFoundError:
            return
        if not isinstance(document, dict) or document.get("self") != me.id:
            raise ValueError("membership belongs to a different identity")
        self.mesh = key(document.get("mesh"))
        self.merge(document, initial=True)

    def lookup(self, label: object) -> Peer:
        for peer in self.peers.values():
            if label in (peer.name, peer.id):
                return peer
        raise ValueError("unknown or revoked machine")

    def records(self) -> dict[str, object]:
        return {
            "mesh": self.mesh,
            "members": [p.record() for p in self.peers.values()],
            "removed": sorted(self.removed),
        }

    def check(self, peer: Peer) -> None:
        marker = self.path.parent.parent / "iroh" / "peers" / peer.name / "id"
        if marker.exists() and marker.read_text().strip() != peer.id:
            raise ValueError("the machine name is pinned to another identity")
        if peer.id == self.me.id:
            raise ValueError("that ticket is from this computer")
        if peer.id in self.removed:
            raise ValueError(
                f"{peer.name} was removed; it needs a new Albedo home to link again"
            )
        if any(
            peer.name.casefold() == p.name.casefold() and peer.id != p.id
            for p in [self.me, *self.peers.values()]
        ):
            raise ValueError(f"another linked computer is named {peer.name}")
        if peer.id in self.peers and peer.name != self.peers[peer.id].name:
            raise ValueError("machine identity already has a different name")

    def merge(self, doc: dict[str, object], *, initial: bool = False) -> None:
        mesh = key(doc.get("mesh"))
        if self.mesh and mesh != self.mesh:
            raise ValueError("already joined a different mesh")
        members, removed = doc.get("members"), doc.get("removed")
        if (
            not isinstance(members, list)
            or not isinstance(removed, list)
            or len(members) > MAX_MEMBERS
        ):
            raise ValueError("invalid membership update")
        banned = self.removed.union(key(k) for k in removed)
        if self.me.id in banned or len(banned) > MAX_REMOVALS:
            raise ValueError("invalid revocation set")
        result = {k: p for k, p in self.peers.items() if k not in banned}
        for record in members:
            p = Peer.parse(record, local=self.local)
            if p.id == self.me.id or p.id in banned:
                continue
            self.check(p)
            result.setdefault(p.id, p)
        names = {p.name.casefold() for p in result.values()}
        if len(result) >= MAX_MEMBERS or len(result) != len(names):
            raise ValueError("mesh is full or has duplicate machine names")
        if not initial and (
            result != self.peers or banned != self.removed or mesh != self.mesh
        ):
            data = {
                "self": self.me.id,
                "mesh": mesh,
                "members": [p.record() for p in result.values()],
                "removed": sorted(banned),
            }
            save(self.path, json.dumps(data).encode())
        self.mesh, self.peers, self.removed = mesh, result, banned

    def add(self, peer: Peer, mesh: str) -> None:
        self.check(peer)
        self.merge({"mesh": mesh, "members": [peer.record()], "removed": []})

    def revoke(self, peer: Peer) -> None:
        self.merge({"mesh": self.mesh, "members": [], "removed": [peer.id]})


def encode_ticket(me: Peer, secret: str) -> str:
    data = json.dumps(
        {"peer": me.record(), "secret": secret}, separators=(",", ":")
    ).encode()
    return PREFIX + base64.urlsafe_b64encode(data).decode().rstrip("=")


def decode_ticket(ticket: object, *, local: bool) -> tuple[Peer, str]:
    if (
        not isinstance(ticket, str)
        or len(ticket) > 4096
        or not ticket.startswith(PREFIX)
    ):
        raise ValueError("that is not a whole ticket; copy it again")
    raw = ticket[len(PREFIX) :]
    try:
        value = json.loads(
            base64.b64decode(raw + "=" * (-len(raw) % 4), altchars=b"-_", validate=True)
        )
    except (ValueError, binascii.Error) as error:
        raise ValueError("that is not a whole ticket; copy it again") from error
    if not isinstance(value, dict) or not value:
        raise ValueError("that is not a whole ticket; copy it again")
    return Peer.parse(value.get("peer"), local=local), key(value.get("secret"))


@dataclass(frozen=True)
class Proposal:
    peer: Peer
    code: str
    deadline: float
    nonce: str

    def active(self) -> bool:
        return time.monotonic() < self.deadline


class Invitations:
    def __init__(self, roster: Roster) -> None:
        self.roster = roster
        self.incoming: Proposal | None = None
        self.outgoing: Proposal | None = None
        self._secret = ""
        self._expires = 0.0

    def invite(self) -> dict[str, object]:
        self._secret = secrets.token_hex(32)
        self._expires = time.monotonic() + LIFETIME
        self.incoming = None
        return {
            "ticket": encode_ticket(self.roster.me, self._secret),
            "expires_at": int(time.time()) + LIFETIME,
        }

    def redeem(self, peer: Peer, request: dict[str, object]) -> dict[str, object]:
        secret = key(request.get("secret"))
        if time.monotonic() >= self._expires or not secrets.compare_digest(
            self._secret, secret
        ):
            raise ValueError("that ticket was used, replaced or expired")
        self.roster.check(peer)
        nonce = key(request.get("nonce"))
        code = secrets.token_hex(4)
        self._secret = ""
        self.incoming = Proposal(peer, code, self._expires, nonce)
        return {"code": code}
