"""One mesh controller per daemon home. Only the local socket can administer it."""

import asyncio
import contextlib
import json
import secrets
import time
from collections import defaultdict
from functools import partial
from pathlib import Path

from albedo_visits import VisitHost
from mesh import api
from mesh import directory as agent_directory
from mesh.boards import Boards
from mesh.browsers import Browsers
from mesh.git.checkpoint import CLONE_SECONDS, checkpoint
from mesh.git.copies import copies
from mesh.membership import (
    LIFETIME,
    Invitations,
    Peer,
    Proposal,
    Roster,
    decode_ticket,
    key,
    private,
    save,
)
from mesh.quorum import Quorum
from mesh.reattach import Visits
from mesh.recovery.ownership import Recovery
from mesh.replica import Replicas
from mesh.replica.cache import ReplicaMissing
from mesh.wire import (
    DOCUMENT,
    LIMIT,
    Listeners,
    Message,
    Stream,
    bridge,
    receive,
    reply,
    send,
)

ERRORS = (ValueError, OSError, asyncio.IncompleteReadError, asyncio.LimitOverrunError)


class Controller:
    def __init__(
        self, home: Path, me: Peer, workspace: Path, modules: list[str], *, local: bool
    ) -> None:
        self.home = home
        self.root = home / "mesh"
        self.book = Roster(self.root, me, local=local)
        self.invitations = Invitations(self.book)
        self.boards = Boards(self.root, self.book)
        self.browsers = Browsers(self.root, self.book)
        self.online: set[str] = set()
        self.listeners = Listeners()
        self.channels: dict[str, set[asyncio.StreamWriter]] = defaultdict(set)
        self.sockets: dict[str, asyncio.Server] = {}
        self.visits = VisitHost(me.name, workspace, modules)
        self.pipes = Visits(self.visits)
        self.quorum: Quorum | None = None
        self.voters: list[str] = []
        self.voter_exit: asyncio.Task[None] | None = None
        self.changed = asyncio.Event()
        self.lock = asyncio.Lock()
        self.replicas = Replicas(home, me.id, self.resolve, self.request, self.notify)
        self.recovery = Recovery(
            home,
            self.book,
            quorum=lambda: self.quorum,
            voters=lambda: self.voters,
            online=self.online,
            notify=self.notify,
            http=partial(api.local, home),
        )

    def resolve(self, label: str) -> str:
        if label in (self.book.me.id, self.book.me.name):
            return self.book.me.id
        return self.book.lookup(label).id

    async def request(self, machine: str, path: str) -> tuple[int, bytes]:
        target = None if machine == self.book.me.id else self.book.lookup(machine).id
        return await asyncio.to_thread(api.get, self.home, target, path)

    def _track(self, identity: str, writer: asyncio.StreamWriter) -> None:
        self.channels[identity].add(writer)
        self.online.add(identity)

    def _forget(self, identity: str, writer: asyncio.StreamWriter) -> None:
        if current := self.channels.get(identity):
            current.discard(writer)
            if not current:
                self.channels.pop(identity, None)

    async def _call(self, peer: Peer, request: Message) -> tuple[Stream, Message]:
        """A short exchange or the preface of a stream. Never retry a write."""
        op = request.get("op")
        timeout = 90 if op in ("git-check", "git-restore", "snapshot") else 15
        if op == "git-clone":
            timeout = CLONE_SECONDS + 10
        async with asyncio.timeout(timeout):
            limit = DOCUMENT if op in ("board", "boards", "snapshot") else LIMIT
            reader, writer = await asyncio.open_unix_connection(
                self.root / "dial.sock", limit=limit
            )
            try:
                send(writer, peer.address())
                await reply(reader)
                send(writer, request, limit=limit)
                response = await reply(reader, limit=limit)
            except BaseException:
                writer.close()
                raise
            return (reader, writer), response

    async def _message(self, peer: Peer, request: Message) -> Message:
        (_, writer), response = await self._call(peer, request)
        writer.close()
        return response

    async def notify(self, identity: str, request: Message) -> Message:
        return await self._message(self.book.lookup(identity), request)

    async def _open(self, peer: Peer, service: str) -> tuple[Stream, Message]:
        stream, response = await self._call(peer, {"op": "open", "service": service})
        if peer.id not in self.book.peers:
            stream[1].close()
            raise ValueError("machine was revoked while connecting")
        self.online.add(peer.id)
        return stream, response

    async def dial_voter(self, identity: str) -> Stream:
        if identity not in self.voters:
            raise ValueError("not an enrolled voter")
        stream, _ = await self._open(self.book.lookup(identity), "raft")
        return stream

    async def _proxy(self, peer: Peer, source: Stream, service: str) -> None:
        stream, response = await self._open(peer, service)
        self._track(peer.id, stream[1])
        try:
            send(source[1], {"ok": True, "home": response.get("home")})
            await bridge(*source, *stream)
        finally:
            self._forget(peer.id, stream[1])
            stream[1].close()

    async def _visit(
        self, peer: Peer, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        async def dial(service: str) -> Stream:
            stream, _ = await self._open(self.book.lookup(peer.id), service)
            return stream

        if peer.id in self.book.peers:
            await self.pipes.connect(peer.id, (reader, writer), dial)

    async def _voting(self) -> None:
        config = self.root / "voters.json"
        if not config.exists():
            return
        members = json.loads(config.read_bytes())
        if not isinstance(members, list) or len(members) != 3:
            raise ValueError("invalid voter configuration")
        if not set(members).issubset({self.book.me.id, *self.book.peers}):
            await self._stop_voting()
            return
        if self.quorum is None:
            self.voters = members
            group = Quorum(self.root, self.book.me.id, members, self.dial_voter, bridge)
            await group.start()
            self.quorum = group
            self.voter_exit = asyncio.create_task(group.wait())

    async def _stop_voting(self) -> None:
        group, self.quorum = self.quorum, None
        self.voters = []
        if group:
            await group.stop()
            if self.voter_exit:
                await self.voter_exit
                self.voter_exit = None

    async def _enable_voting(self, request: Message) -> Message:
        labels = request.get("peers")
        if not isinstance(labels, list) or len(labels) != 2:
            raise ValueError("choose two other machines")
        members = sorted({self.book.me.id, *(self.book.lookup(n).id for n in labels)})
        if len(members) != 3:
            raise ValueError("choose distinct machines")
        config = self.root / "voters.json"
        if config.exists() and json.loads(config.read_bytes()) != members:
            raise ValueError("this home already has a fixed voter set")
        save(config, json.dumps(members).encode())
        await self._voting()
        return {"voters": members}

    async def refresh(self) -> None:
        self.browsers.refresh()
        for identity in self.sockets.keys() - self.book.peers.keys():
            self.sockets.pop(identity).close()
            self.pipes.revoke(identity)
            self.online.discard(identity)
            for writer in self.channels.pop(identity, set()):
                writer.close()
        for peer in self.book.peers.values():
            if peer.id not in self.sockets:
                await self._listen_peer(peer)
        await self._voting()

    async def _listen_peer(self, peer: Peer) -> None:
        base = self.home / "iroh" / "peers"
        path = base / peer.name
        for directory in (base.parent, base, path):
            private(directory)
        marker = path / "id"
        if not marker.exists():
            save(marker, (peer.id + "\n").encode())

        async def handle(
            reader: asyncio.StreamReader, writer: asyncio.StreamWriter
        ) -> None:
            await self._visit(peer, reader, writer)

        self.sockets[peer.id] = await self.listeners.listen(path / "visit.sock", handle)

    async def _join(self, ticket: object) -> Message:
        peer, secret = decode_ticket(ticket, local=self.book.local)
        self.book.check(peer)
        nonce = secrets.token_hex(32)
        response = await self._message(
            peer,
            {
                "op": "redeem",
                "secret": secret,
                "nonce": nonce,
                "peer": self.book.me.record(),
            },
        )
        code = response.get("code")
        if not isinstance(code, str) or len(code) != 8:
            raise ValueError("invalid confirmation code")
        self.invitations.outgoing = Proposal(
            peer, code, time.monotonic() + LIFETIME, nonce
        )
        return {**peer.public(), "code": code}

    async def _accept(self, code: object) -> Message:
        pending = self.invitations.incoming
        if pending is None or not pending.active() or code != pending.code:
            raise ValueError(
                "no computer is waiting with that code; it may have expired"
            )
        peer = pending.peer
        mesh = self.book.mesh or secrets.token_hex(32)
        self.book.check(peer)
        await self._message(
            peer, {"op": "approved", "nonce": pending.nonce, "mesh": mesh}
        )
        self.book.add(peer, mesh)
        self.invitations.incoming = None
        self.changed.set()
        return {**peer.public()}

    def _approved(self, identity: str, request: Message) -> None:
        pending = self.invitations.outgoing
        if pending is None or not pending.active() or pending.peer.id != identity:
            raise ValueError("no matching join request")
        if not secrets.compare_digest(pending.nonce, key(request.get("nonce"))):
            raise ValueError("join request mismatch")
        self.book.add(pending.peer, key(request.get("mesh")))
        self.invitations.outgoing = None
        self.changed.set()

    def _listing(self) -> Message:
        pending = self.invitations.incoming
        peers = [
            {**p.public(), **self.browsers.route(p.id), "online": p.id in self.online}
            for p in self.book.peers.values()
        ]
        return {
            "mesh": self.book.mesh,
            "self": self.book.me.public(),
            "peers": peers,
            "pending": [{**pending.peer.public(), "code": pending.code}]
            if pending and pending.active()
            else [],
        }

    async def _admin(self, request: Message) -> Message:
        op = request.get("op")
        if isinstance(op, str) and op.startswith("failover-"):
            return await self.recovery.handle(request)
        if op in ("boards", "board", "board-save"):
            return await self.boards.handle(request)
        if op in ("replica", "replicas", "replicate"):
            return await self.replicas.handle(request)
        if isinstance(op, str) and op.startswith("quorum-"):
            return await self._journal(request)
        if isinstance(op, str) and op.startswith("git-"):
            return await self._git(request)
        return await self._membership(request)

    async def _git(self, request: Message) -> Message:
        op = request.get("op")
        if op == "git-copies":
            peers = [p for p in self.book.peers.values() if p.id in self.online]
            return await copies(request, self.home, peers, self.notify)
        if op in ("git-status", "git-checkpoint", "git-restore", "git-handoff"):
            return await checkpoint(request, self.book.lookup, self.notify)
        raise ValueError("unknown local mesh operation")

    async def _journal(self, request: Message) -> Message:
        if request.get("op") == "quorum-enable":
            async with self.lock:
                return await self._enable_voting(request)
        if not self.quorum:
            raise ValueError("no active voter group on this machine")
        return await self.quorum.handle(request)

    async def _membership(self, request: Message) -> Message:
        op = request.get("op")
        if op == "machines":
            return self._listing()
        async with self.lock:
            if op == "invite":
                return self.invitations.invite()
            if op == "join":
                return await self._join(request.get("ticket"))
            if op == "accept":
                result = await self._accept(request.get("code"))
            elif op == "revoke":
                peer = self.book.lookup(request.get("name"))
                self.book.revoke(peer)
                result = {**peer.public()}
                self.changed.set()
            else:
                raise ValueError("unknown local mesh operation")
            await self.refresh()
            return result

    async def _control(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        async with asyncio.timeout(10):
            request = await receive(reader, limit=DOCUMENT)
        if request.get("op") == "dial":
            service = request.get("service")
            if not isinstance(service, str) or service not in ("api", "kernel"):
                raise ValueError("unknown mesh service")
            peer = self.book.lookup(request.get("name"))
            await self._proxy(peer, (reader, writer), service)
            return
        if request.get("op") == "agents":
            response = await agent_directory.find(self.home, self.book, request)
            send(writer, {"ok": True, **response}, limit=agent_directory.MAX_REPLY)
            return
        response = await self._admin(request)
        send(writer, {"ok": True, **response}, limit=DOCUMENT)

    async def control(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        try:
            await self._control(reader, writer)
        except ReplicaMissing as error:
            send(writer, {"ok": False, "status": 404, "error": str(error)})
        except ERRORS as error:
            if not writer.is_closing():
                send(writer, {"ok": False, "error": str(error)[:500]})

    async def _remote(self, identity: str, request: Message) -> Message:
        op = request.get("op")
        if op in ("snapshot", "standby-check", "standby-witness"):
            self.book.lookup(identity)
            return await self.recovery.incoming(identity, request)
        if op in ("git-check", "git-find", "git-restore", "git-clone"):
            self.book.lookup(identity)
            return await checkpoint(request)
        if op in ("board", "boards"):
            self.book.lookup(identity)
            result = await self.boards.handle(request)
            self.book.lookup(identity)
            return result
        if op in ("replica_offer", "replica_index"):
            self.book.lookup(identity)
            return await self.replicas.incoming(identity, request)
        return await self._introduce(identity, request)

    async def _introduce(self, identity: str, request: Message) -> Message:
        op = request.get("op")
        async with self.lock:
            if op == "redeem":
                peer = Peer.parse(request.get("peer"), local=self.book.local)
                if peer.id != identity:
                    raise ValueError("invitation identity mismatch")
                return self.invitations.redeem(peer, request)
            if op == "approved":
                self._approved(identity, request)
                await self.refresh()
                return {}
            self.book.lookup(identity)
            if op == "sync":
                self.book.merge(request)
                self.online.add(identity)
                await self.refresh()
                return {**self.book.records(), "browser": self.browsers.announcement()}
        raise ValueError("unknown peer operation")

    async def _admit(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> tuple[str, str] | None:
        async with asyncio.timeout(10):
            identity = key((await receive(reader)).get("id"))
            request = await receive(reader, limit=DOCUMENT)
        if request.get("op") != "open":
            response = await self._remote(identity, request)
            limit = DOCUMENT if request["op"] in ("board", "boards") else LIMIT
            send(writer, {"ok": True, **response}, limit=limit)
            return None
        self.book.lookup(identity)
        service = request.get("service")
        if service == "raft" and (not self.quorum or identity not in self.voters):
            raise ValueError("not an enrolled voter")
        if not isinstance(service, str) or service not in (
            "api",
            "kernel",
            "reattach",
            "raft",
        ):
            raise ValueError("unknown service")
        return identity, service

    async def incoming(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        try:
            admitted = await self._admit(reader, writer)
        except ERRORS as error:
            send(writer, {"ok": False, "error": str(error)[:500]})
            return
        if admitted is None:
            return
        identity, service = admitted
        self._track(identity, writer)
        try:
            send(writer, {"ok": True, "home": str(self.home)})
            if service == "api":
                await api.forward(self.home, (reader, writer), identity)
            elif service == "reattach":
                await self.pipes.incoming(identity, (reader, writer))
            elif service == "raft":
                if self.quorum:
                    await self.quorum.incoming(identity, reader, writer)
            else:
                self.visits.accept(reader, writer, identity)
                await writer.wait_closed()
        finally:
            self._forget(identity, writer)

    async def _learn(self, peer: Peer, response: Message) -> None:
        async with self.lock:
            if peer.id in self.book.peers:
                self.book.merge(response)
                self.online.add(peer.id)
                if browser := response.get("browser"):
                    self.browsers.update(peer.id, browser)
                await self.refresh()

    async def _sync(self, peer: Peer) -> None:
        try:
            response = await self._message(peer, {"op": "sync", **self.book.records()})
            await self._learn(peer, response)
        except ERRORS:
            self.online.discard(peer.id)

    async def sync(self) -> None:
        while True:
            self.changed.clear()
            self.browsers.refresh()
            if self.voter_exit and self.voter_exit.done():
                async with self.lock:
                    await self._stop_voting()
                    await self._voting()
            await asyncio.gather(
                *(self._sync(p) for p in list(self.book.peers.values()))
            )
            with contextlib.suppress(TimeoutError):
                await asyncio.wait_for(self.changed.wait(), 5)

    async def _pull_boards(self, peer: str) -> None:
        with contextlib.suppress(*ERRORS, KeyError, RecursionError):
            await self.boards.pull(peer, self.notify)

    async def share_boards(self) -> None:
        while True:
            await asyncio.gather(
                *(self._pull_boards(peer) for peer in sorted(self.online))
            )
            await asyncio.sleep(3)

    async def replicate(self) -> None:
        while True:
            await self.replicas.sync()
            await asyncio.sleep(5)

    async def stop(self) -> None:
        self.browsers.stop()
        await self._stop_voting()
        for server in self.sockets.values():
            server.close()
        await self.listeners.stop()
        await self.pipes.stop()
        await self.visits.stop()
