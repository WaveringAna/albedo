"""Bind authenticated mesh streams to the hidden Raft VM."""

import asyncio
import contextlib
import hashlib
import json
import os
import re
import secrets
from collections.abc import Awaitable, Callable
from pathlib import Path

from mesh import membership, wire

_NODES = ("a@mesh", "b@mesh", "c@mesh")
type Dial = Callable[[str], Awaitable[wire.Stream]]
type Bridge = Callable[
    [
        asyncio.StreamReader,
        asyncio.StreamWriter,
        asyncio.StreamReader,
        asyncio.StreamWriter,
    ],
    Awaitable[None],
]


def _pin(root: Path, local: str, members: list[str]) -> None:
    membership.private(root)
    group = ("\n".join(members) + "\n").encode()
    expected = local.encode() + b"\n" + group
    pin = root / "members"
    if pin.exists() != (root / "state").is_dir():
        raise ValueError("raft data or membership missing")
    if not pin.exists():
        membership.save(pin, expected)
    elif pin.read_bytes() != expected:
        raise ValueError("raft membership changed")
    # Iroh authenticates both endpoints. The OTP handshake also has to agree
    # on the same mapping of the three machine ids to a, b and c.
    cookie = root / ".erlang.cookie"
    membership.save(cookie, hashlib.sha256(group).hexdigest().encode())


def _command(node: str) -> list[str]:
    erl = os.environ.get("ALBEDO_ERL")
    ebin = os.environ.get("ALBEDO_EBIN")
    if not erl or not ebin:
        raise ValueError("missing raft runtime")
    # OTP releases may suffix application directories with a version.
    paths = sorted(Path(ebin).parent.parent.glob("*/ebin"))
    return [
        erl,
        "+S",
        "2:2",
        "+A",
        "2",
        "+sbwt",
        "none",
        "-noshell",
        "-pa",
        *map(str, paths),
        "-proto_dist",
        "albedo_mesh",
        "-no_epmd",
        "-start_epmd",
        "false",
        "-hidden",
        "-sname",
        node,
        "-connect_all",
        "false",
        "-kernel",
        "dist_auto_connect",
        "never",
        "net_ticktime",
        "6",
        "logger",
        "[{handler,default,logger_std_h,#{config=>#{type=>standard_error}}}]",
        "-s",
        "albedo_mesh_ra",
        "start",
    ]


async def _read(vm: asyncio.subprocess.Process) -> object:
    if vm.stdout is None:
        raise ValueError("missing raft reply pipe")
    return json.loads(await vm.stdout.readline())


class Quorum:
    def __init__(
        self,
        mesh_dir: Path,
        local_id: str,
        members: list[str],
        dial: Dial,
        bridge: Bridge,
    ) -> None:
        ordered = sorted({membership.key(member) for member in members})
        if len(ordered) != 3 or len(members) != 3 or local_id not in ordered:
            raise ValueError("expected three distinct voters including this machine")
        self._root = mesh_dir / "raft"
        self._local = local_id
        self._nodes = dict(zip(ordered, _NODES, strict=True))
        self._ids = dict(zip(_NODES, ordered, strict=True))
        self._dial = dial
        self._bridge = bridge
        self._listeners = wire.Listeners()
        self._server: asyncio.Server | None = None
        self._vm: asyncio.subprocess.Process | None = None
        self._lock = asyncio.Lock()

    async def start(self) -> None:
        cmd = _command(self._nodes[self._local])
        env = {
            "HOME": str(self._root),
            "PATH": os.environ.get("PATH", os.defpath),
            "ERL_CRASH_DUMP_SECONDS": "0",
            "ALBEDO_MESH_CREATION": str(4 + secrets.randbelow(2**32 - 4)),
        }
        _pin(self._root, self._local, list(self._nodes))
        (self._root / "in").unlink(missing_ok=True)
        self._server = await self._listeners.listen(self._root / "out", self._outgoing)
        try:
            self._vm = await asyncio.create_subprocess_exec(
                *cmd,
                env=env,
                cwd=self._root,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                limit=wire.LIMIT * 2,
            )
            async with asyncio.timeout(20):
                if await _read(self._vm) != "ready":
                    raise ValueError("raft VM failed to start")
        except BaseException:
            await self.stop()
            raise

    async def wait(self) -> None:
        if self._vm:
            await self._vm.wait()

    async def stop(self) -> None:
        vm, self._vm = self._vm, None
        if vm:
            if vm.stdin is not None:
                vm.stdin.close()
            try:
                await asyncio.wait_for(vm.wait(), timeout=4)
            except TimeoutError:
                with contextlib.suppress(ProcessLookupError):
                    vm.kill()
                await vm.wait()
        if self._server:
            self._server.close()
            await self._listeners.stop()
            await self._server.wait_closed()

    async def _outgoing(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        async with asyncio.timeout(8):
            size = int.from_bytes(await reader.readexactly(2))
            if size != len(_NODES[0]):
                raise ValueError("invalid raft member")
            destination = self._ids.get((await reader.readexactly(size)).decode())
            if not destination or destination == self._local:
                raise ValueError("invalid raft member")
            peer = await self._dial(destination)
        await self._bridge(reader, writer, *peer)

    async def incoming(
        self, peer: str, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        if peer not in self._nodes or peer == self._local or not self._vm:
            raise ValueError("not a raft member")
        local = await asyncio.open_unix_connection(self._root / "in")
        label = self._nodes[peer].encode()
        local[1].write(len(label).to_bytes(2) + label)
        await self._bridge(reader, writer, *local)

    async def _rpc(self, *parts: str | int) -> wire.Message:
        vm = self._vm
        if not vm or not vm.stdin or vm.stdin.is_closing():
            raise ValueError("raft VM unavailable")
        raw = json.dumps(parts).encode()
        try:
            async with asyncio.timeout(6):
                vm.stdin.write(raw + b"\n")
                await vm.stdin.drain()
                reply = await _read(vm)
        except BaseException:
            # A lost reply must never get paired with the next caller.
            vm.stdin.close()
            raise
        if isinstance(reply, dict):
            return reply
        raise ValueError("quorum unavailable; query before retrying")

    async def authority(
        self,
        session: str,
        expected: int | None = None,
        value: wire.Message | None = None,
    ) -> wire.Message:
        """Private to the controller, which validates authority transitions."""
        return await self._locked(lambda: self._authority(session, expected, value))

    async def _authority(
        self, session: str, expected: int | None, value: wire.Message | None
    ) -> wire.Message:
        _label({"session": session}, "session")
        if expected is None and value is None:
            reply = await self._rpc("authority", session)
            data = str(reply["value"])
        else:
            if type(expected) is not int or expected < 0:
                raise ValueError("invalid authority revision")
            data = _payload(value)
            reply = await self._rpc("authority", session, expected, data)
            if reply["status"] != "committed":
                raise ValueError(str(reply["status"]))
        return {"ok": True, "revision": reply["revision"], "value": json.loads(data)}

    async def _query(self, session: str, key: str) -> wire.Message:
        view = await self._rpc("query", session, key)
        view["ok"] = True
        view["leader"] = self._ids[str(view["leader"])]
        view["pending"] = view["pending"] or None
        if isinstance(entry := view.get("entry"), dict):
            entry["payload"] = json.loads(entry["payload"])
        view["checkpoint"] = json.loads(str(view["checkpoint"]) or "null")
        return view

    async def _append(
        self, req: wire.Message, session: str, epoch: int
    ) -> wire.Message:
        key = _label(req, "key")
        kind = _label(req, "kind")
        effect = _label(req, "effect") if kind == "receipt" else ""
        data = _payload(req.get("payload"))
        reply = await self._rpc("append", epoch, session, key, kind, data, effect)
        status = reply["status"]
        if status not in ("committed", "duplicate"):
            raise ValueError(str(status))
        return {
            "ok": True,
            "leader": self._local,
            "epoch": epoch,
            "revision": reply["revision"],
            "duplicate": status == "duplicate",
        }

    async def _transfer(self, target: str, session: str, epoch: int) -> wire.Message:
        if target not in self._nodes or target == self._local:
            raise ValueError("expected another raft member")
        await self._rpc("transfer", self._nodes[target])
        for _ in range(20):
            await asyncio.sleep(0.1)
            view = await self._query(session, "")
            if view["leader"] == target and view["epoch"] != epoch:
                return view
        raise ValueError("handoff not confirmed; query current leader")

    async def _handle(self, req: wire.Message) -> wire.Message:
        session = _label(req, "session")
        op = req.get("op")
        key = _label(req, "key") if op == "quorum-query" and "key" in req else ""
        view = await self._query(session, key)
        if op == "quorum-query":
            return view
        if view["leader"] != self._local:
            raise ValueError("not leader")
        if op == "quorum-acquire":
            if view["pending"]:
                raise ValueError("receipt required")
            return view
        epoch = req.get("epoch")
        if type(epoch) is not int or epoch != view["epoch"]:
            raise ValueError("stale epoch")
        if op == "quorum-append":
            return await self._append(req, session, epoch)
        if op == "quorum-handoff":
            if view["pending_count"]:
                raise ValueError("receipt required")
            return await self._transfer(
                membership.key(req.get("target")), session, epoch
            )
        raise ValueError("unknown quorum operation")

    async def handle(self, req: wire.Message) -> wire.Message:
        return await self._locked(lambda: self._handle(req))

    async def _locked(
        self, operation: Callable[[], Awaitable[wire.Message]]
    ) -> wire.Message:
        try:
            async with self._lock:
                return await operation()
        except (OSError, TypeError, ValueError, asyncio.IncompleteReadError) as exc:
            return {"ok": False, "error": str(exc) or "quorum unavailable"}


def _payload(value: object) -> str:
    if isinstance(value, dict):
        data = json.dumps(value, allow_nan=False, sort_keys=True, separators=(",", ":"))
        if len(data) > 16384:
            raise ValueError("proposal exceeds 16 KiB")
        return data
    raise ValueError("expected a proposal payload object")


def _label(req: wire.Message, key: str) -> str:
    text = req.get(key)
    if not isinstance(text, str) or not re.fullmatch(r"[!-~]{1,128}", text):
        raise ValueError(f"invalid {key}")
    return text
