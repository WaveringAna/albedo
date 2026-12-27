"""Bridge the pairing actor's public directory to authenticated peers.

Only a direct reply refreshes an issuer's cache. A revoked member loses its
cache on removal. The actor requires a short local lease even for cached keys.
"""

import json
import os
import stat
import time
from pathlib import Path

from mesh.membership import Peer, Roster, key, save
from mesh.wire import Message

OFFLINE = 7 * 24 * 3600
MAX_SIGNERS = 256


def _snapshot(data: object) -> Message:
    if not isinstance(data, dict) or type(data.get("enabled")) is not bool:
        raise ValueError("invalid browser announcement")
    signers = data.get("signers")
    if not isinstance(signers, list) or len(signers) > MAX_SIGNERS:
        raise ValueError("invalid browser signers")
    if not data["enabled"]:
        return {"enabled": False, "signers": []}
    result: Message = {"enabled": True, "signers": sorted({key(s) for s in signers})}
    if "endpoint" in data:
        address = Peer.parse(
            {"name": "browser", "id": data["endpoint"], "relay": data.get("relay")},
            local=False,
        )
        result.update(endpoint=address.id, relay=address.route)
    return result


class Browsers:
    def __init__(self, root: Path, roster: Roster) -> None:
        self.roster = roster
        self.export = root / "browser.json"
        self.lease = root / "visitors.json"
        self.path = root / "introductions.json"
        self.cache: dict[str, tuple[int, Message]] = {}
        self.expires = 0
        self.grants: set[str] = set()
        self.stop()
        if not roster.local and self.path.exists():
            saved = json.loads(self.path.read_bytes())
            if saved["mesh"] != roster.mesh or saved["self"] != roster.me.id:
                raise ValueError("browser introductions belong to another home")
            for source, (at, record) in saved["issuers"].items():
                if source in roster.peers and type(at) is int:
                    self.cache[source] = at, _snapshot(record)

    def announcement(self) -> Message:
        if self.roster.local:
            return {}
        try:
            info = self.export.lstat()
            if not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o600:
                return {}
            if info.st_uid != os.getuid() or info.st_size > 65536:
                return {}
            if not -1 <= time.time() - info.st_mtime <= 15:
                return {}
            return _snapshot(json.loads(self.export.read_bytes()))
        except OSError, ValueError:
            return {}

    def _save(self) -> None:
        if not self.cache:
            self.path.unlink(missing_ok=True)
            return
        data = {
            "mesh": self.roster.mesh,
            "self": self.roster.me.id,
            "issuers": self.cache,
        }
        save(self.path, json.dumps(data).encode())

    def update(self, source: str, value: object) -> None:
        if self.roster.local or source not in self.roster.peers:
            return
        now = int(time.time())
        record = _snapshot(value)
        old = self.cache.get(source)
        if old and old[1] == record and 0 <= now - old[0] < 3600:
            return
        self.cache[source] = now, record
        self._save()
        self.refresh()

    def route(self, source: str) -> Message:
        entry = self.cache.get(source)
        if entry and source in self.roster.peers:
            _, record = entry
            if "endpoint" in record:
                return {"endpoint": record["endpoint"], "relay": record["relay"]}
        return {}

    def refresh(self) -> None:
        now = int(time.time())
        expired = [
            k
            for k, (at, _) in self.cache.items()
            if k not in self.roster.peers or not 0 <= now - at < OFFLINE
        ]
        for source in expired:
            del self.cache[source]
        if expired:
            self._save()
        grants: set[str] = set()
        for _, record in self.cache.values():
            keys = record["signers"]
            if isinstance(keys, list):
                grants.update(keys)
        if not grants:
            if self.grants:
                self.stop()
            return
        if grants == self.grants and now + 15 < self.expires <= now + 60:
            return
        expires = now + 45
        save(
            self.lease,
            json.dumps({"expires": expires, "signers": sorted(grants)}).encode(),
        )
        self.grants = grants
        self.expires = expires

    def stop(self) -> None:
        self.lease.unlink(missing_ok=True)
        self.expires = 0
        self.grants.clear()
