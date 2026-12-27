"""Read-only recovery copies, never a second session owner.

An authenticated offer wakes a follower. Only a fresh index from that owner
selects sessions. The daemon owns uploads, history, events and execution.
"""

import asyncio
import hashlib
import http.client
import json
import shutil
from collections.abc import Awaitable, Callable
from pathlib import Path

from pydantic import BaseModel, Field

from mesh.membership import MAX_MEMBERS, key, private, save
from mesh.replica.cache import Cache, Manifest, Record, ReplicaMissing
from mesh.replica.pull import Pull, Request, identity, record, text

type Notify = Callable[[str, Record], Awaitable[Record]]
MAX_COPIES = 32
LINK_ERRORS = (
    OSError,
    ValueError,
    asyncio.IncompleteReadError,
    asyncio.LimitOverrunError,
)


class Policy(BaseModel):
    offers: dict[str, list[str]] = Field(default_factory=dict)
    owners: set[str] = Field(default_factory=set)

    def sessions(self, peer: str) -> list[str]:
        return [sid for sid, peers in self.offers.items() if peer in peers]


class Replicas:
    def __init__(
        self,
        home: Path,
        self_id: str,
        resolve: Callable[[str], str],
        request: Request,
        notify: Notify,
    ) -> None:
        self.id = key(self_id)
        self.resolve = resolve
        self.request = request
        self.notify = notify
        self.root = home / "mesh" / "replicas" / self.id
        for path in (home / "mesh", self.root.parent, self.root):
            private(path)
        self.settings = self.root / "policy.json"
        try:
            self.policy = Policy.model_validate_json(self.settings.read_bytes())
        except FileNotFoundError:
            self.policy = Policy()
        self.copies: dict[tuple[str, str], Manifest] = {}
        for path in self.root.glob("copy-*"):
            private(path)
            cache = Cache(path)
            if head := cache.load():
                self.copies[head.owner, head.session] = head
            cache.collect()
        self.failed: set[str] = set()
        self.updating = asyncio.Lock()
        self.publishing = asyncio.Lock()

    async def _save(self, policy: Policy) -> None:
        await asyncio.to_thread(save, self.settings, policy.model_dump_json().encode())
        self.policy = policy

    def _cache(self, peer: str, session: str) -> Cache:
        digest = hashlib.sha256(f"{peer}:{session}".encode()).hexdigest()
        return Cache(self.root / ("copy-" + digest))

    def _peer(self, label: object) -> str:
        peer = key(self.resolve(text(label)))
        if peer == self.id:
            raise ValueError("cannot replicate to this machine")
        return peer

    async def _offer(self, session: str, labels: object) -> Record:
        if not isinstance(labels, list) or len(labels) > MAX_MEMBERS:
            raise ValueError("expected a list of peer names")
        if labels:
            try:
                status, body = await self.request(self.id, f"/sessions/{session}")
            except http.client.HTTPException as exc:
                raise ValueError("local session unavailable") from exc
            if status != 200 or record(json.loads(body)).get("id") != session:
                raise ValueError("local session unavailable")
        async with self.updating:
            peers = sorted({self._peer(label) for label in labels})
            policy = self.policy.model_copy(deep=True)
            if peers:
                policy.offers[session] = peers
            else:
                policy.offers.pop(session, None)
            if sum(map(len, policy.offers.values())) > MAX_COPIES:
                raise ValueError("too many replica targets")
            await self._save(policy)
        return {"ok": True, "session": session, "owner": self.id, "peers": peers}

    async def handle(self, request: Record) -> Record:
        op = request.get("op")
        if op == "replicas":
            return {
                "ok": True,
                "offers": [
                    {"session": session, "peers": peers}
                    for session, peers in self.policy.offers.items()
                ],
                "replicas": [head.summary() for head in self.copies.values()],
                "failed": sorted(self.failed),
            }
        session = identity(request.get("session"))
        if op == "replicate":
            return await self._offer(session, request.get("peers"))
        if op != "replica":
            raise ValueError("unknown replica operation")
        async with self.publishing:
            return await self._read(session, request)

    async def _read(self, session: str, request: Record) -> Record:
        owner = request.get("owner")
        matches = [
            head
            for (peer, sid), head in self.copies.items()
            if sid == session and owner in (None, peer)
        ]
        if len(matches) != 1:
            raise ReplicaMissing("replica not found or owner ambiguous")
        head = matches[0]
        cache = self._cache(head.owner, session)
        page = await asyncio.to_thread(cache.read, head, request)
        return {"ok": True, **head.summary(), **page}

    async def incoming(self, peer_id: str, request: Record) -> Record:
        peer = self._peer(peer_id)
        if request.get("op") == "replica_index":
            return {"ok": True, "sessions": self.policy.sessions(peer)}
        if request.get("op") != "replica_offer":
            raise ValueError("unknown peer replica operation")
        async with self.updating:
            if peer not in self.policy.owners:
                if len(self.policy.owners) >= MAX_MEMBERS:
                    raise ValueError("too many replica owners")
                policy = self.policy.model_copy(deep=True)
                policy.owners.add(peer)
                await self._save(policy)
        return {"ok": True}

    async def _announce(self, peer: str) -> None:
        try:
            sessions = self.policy.sessions(peer)
            async with asyncio.timeout(10):
                await self.notify(
                    self._peer(peer), {"op": "replica_offer", "sessions": sessions}
                )
        except LINK_ERRORS:
            self.failed.add(peer)

    async def _drop(self, peer: str, session: str) -> None:
        cache = self._cache(peer, session)
        async with self.publishing:
            cache.manifest.unlink(missing_ok=True)
            self.copies.pop((peer, session), None)
            await asyncio.to_thread(shutil.rmtree, cache.path)

    async def _pull(self, peer: str, session: str) -> None:
        old = self.copies.get((peer, session))
        if old is None and len(self.copies) >= MAX_COPIES:
            raise ValueError("too many incoming replicas")
        cache = self._cache(peer, session)
        private(cache.path)
        try:
            async with asyncio.timeout(120):
                head = await Pull(cache, self.request, peer, session).capture(old)
            self._peer(peer)
            if head is None:
                await self._drop(peer, session)
            elif head is not old:
                async with self.publishing:
                    await asyncio.to_thread(cache.publish, head)
                    self.copies[peer, session] = head
        finally:
            current = self.copies.get((peer, session))
            if current is None or cache.files or current is not old:
                await asyncio.to_thread(cache.collect)

    async def _follow(self, peer: str) -> None:
        async with asyncio.timeout(10):
            answer = await self.notify(self._peer(peer), {"op": "replica_index"})
        active = answer.get("sessions")
        if answer.get("ok") is not True or not isinstance(active, list):
            raise ValueError("invalid replica index")
        if len(active) > MAX_COPIES:
            raise ValueError("too many replica offers")
        wanted = {identity(sid) for sid in active}
        for owner, session in list(self.copies):
            if owner == peer and session not in wanted:
                await self._drop(peer, session)
        if not wanted:
            async with self.updating:
                policy = self.policy.model_copy(deep=True)
                policy.owners.discard(peer)
                await self._save(policy)
        for session in sorted(wanted):
            try:
                await self._pull(peer, session)
            except (
                OSError,
                ValueError,
                KeyError,
                RecursionError,
                http.client.HTTPException,
            ):
                self.failed.add(peer)

    async def sync(self) -> None:
        self.failed.clear()
        targets = {peer for peers in self.policy.offers.values() for peer in peers}
        await asyncio.gather(*(self._announce(peer) for peer in targets))
        for peer in tuple(self.policy.owners):
            try:
                await self._follow(peer)
            except LINK_ERRORS:
                self.failed.add(peer)
