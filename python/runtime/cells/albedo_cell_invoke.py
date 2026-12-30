"""Remote owner tool invocation, live-reference retention, and output mirroring."""

import asyncio
import collections
import dataclasses
import functools
import inspect
import secrets
import traceback
from collections.abc import Callable, Coroutine, Iterable, Mapping, Sequence
from typing import NoReturn

import albedo_link
import albedo_protocol
from albedo_capture import PREVIEW, Capture
from albedo_values import Unencodable, decode, encode

LIVE_LIMIT = 64
MIRROR_INTERVAL = 0.15  # seconds between output-tail mirror frames while data flows
MIRROR_TAIL = PREVIEW  # the same bounded tail window as a local job
# One invoke reply's value, encoded. The frame guard is 8 MiB; the rest holds
# the envelope and a job's mirrored state (its escaped tail). A job's whole
# read is at most 1 MiB, which JSON escapes to at most 6 MiB (\u0000 for each
# control byte), so it crosses whole, as it reads locally.
MAX_RESULT_BYTES = albedo_link.MAX_FRAME - 1024 * 1024


def _raise_failed(value: object) -> NoReturn:
    if isinstance(value, BaseException):
        raise value
    raise RuntimeError(str(value))


def _mirror_state(obj: object, capture: object = None) -> dict[str, object] | None:
    """One snapshot of a captured object: what the owner's tail() and poll()
    answer from; None for an object without a capture."""
    if capture is None:
        capture = getattr(obj, "capture", None)
    if not isinstance(capture, Capture):
        return None
    tail = capture.tail(MIRROR_TAIL)
    return {
        "job": getattr(obj, "id", None),
        "seen": capture.seen,
        "tail": tail.decode("utf-8", errors="ignore"),
        "tail_bytes": len(tail),
        "exit_code": getattr(obj, "exit_code", None),
        "timed_out": getattr(obj, "timed_out", False),
        "duration": getattr(obj, "duration", None),
    }


def _path(name: str) -> list[str]:
    """The attribute names an owner invoke's dotted `name` addresses."""
    parts = name.split(".") if name else []
    if not all(part.isidentifier() and not part.startswith("_") for part in parts):
        raise ValueError(f"unaddressable owner invoke: {name!r}")
    return parts


def _method(base: object, name: str) -> object:
    """The attribute path `name` names on a live or pending object."""
    return functools.reduce(getattr, _path(name), base)


def _error_reply(
    call_id: str, ename: str, evalue: str, lines: list[str], **extra: object
) -> dict[str, object]:
    error = {"ename": ename, "evalue": evalue, "traceback": lines}
    return {"id": call_id, "ok": False, **extra, "error": error}


def _failed_reply(call_id: str, error: BaseException) -> dict[str, object]:
    if isinstance(error, asyncio.CancelledError):
        # The owner cancelled its wait; the remote effect may continue, and the
        # live reference (a running job, for instance) stays addressable.
        cancelled = (
            "the owner cancelled this wait; the remote effect "
            "may continue and its reference stays addressable"
        )
        return _error_reply(call_id, "CancelledError", cancelled, [], cancelled=True)
    ename, evalue = type(error).__name__, str(error)[:8192]
    lines = "".join(traceback.format_exception(error)).splitlines()[-8:]
    return _error_reply(call_id, ename, evalue, lines)


def _settle(
    future: asyncio.Future[tuple[bool, object]] | None,
    failure: BaseException | None,
    result: object,
) -> None:
    """Resolve a pending target with its call's result or failure."""
    if future is not None and not future.done():
        future.set_result((failure is None, failure if failure is not None else result))


def _make_chain(
    root_id: str,
    root: tuple[bool, object],
    chain: list[tuple[str, str, str, list[object], dict[str, object]]],
) -> list[tuple[str, bool, object, object]]:
    """Make each chained call on the result it names, in order and without
    yielding, so nothing the loop runs comes between them: a job's pipe is
    attached before the job's first output is read."""
    made = {root_id: root}
    outcomes: list[tuple[str, bool, object, object]] = []
    for call_id, target, name, args, kwargs in chain:
        ok, base = made[target]
        value = base
        if ok:
            try:
                call = _method(base, name)
                if not callable(call):
                    raise TypeError(f"owner invoke {name!r} is not callable")
                value = call(*args, **kwargs)
            except Exception as error:  # noqa: BLE001 -- capture chained owner-invoke error for its reply
                ok, value = False, error
        made[call_id] = (ok, value)
        outcomes.append((call_id, ok, value, base))
    return outcomes


class OwnerInvoker:
    """Serve remote owner invoke requests over the kernel namespace and handles."""

    def __init__(
        self,
        *,
        namespace: Mapping[str, object],
        handles: Sequence[type[object]],
        spawn: Callable[[Coroutine[object, object, None]], asyncio.Task[None]],
        send_invoked: Callable[[dict[str, object]], None],
        send_mirror: Callable[[str, dict[str, object]], None],
    ) -> None:
        self._namespace = namespace
        self._handles = handles
        self._spawn = spawn
        self._send_invoked = send_invoked
        self._send_mirror = send_mirror
        self._calls = asyncio.Semaphore(32)
        self._tasks: dict[str, asyncio.Task[object]] = {}
        self._live: collections.OrderedDict[str, object] = collections.OrderedDict()
        self._pending: collections.OrderedDict[
            str, asyncio.Future[tuple[bool, object]]
        ] = collections.OrderedDict()

    def cancel(self, call_id: str) -> bool:
        task = self._tasks.get(call_id)
        if task is None:
            return False
        _ = task.cancel()
        return True

    def release(self, handle: str) -> None:
        self._live.pop(handle, None)

    def handles(self, show: Callable[[object], str]) -> list[dict[str, str]]:
        return [{"id": key, "repr": show(value)} for key, value in self._live.items()]

    def _retain(self, value: object) -> str:
        """Reuse live identities and evict settled references before running jobs."""
        for key, held in self._live.items():
            if held is value:
                self._live.move_to_end(key)
                return key
        if len(self._live) >= LIVE_LIMIT:
            handles = tuple(self._handles)
            settled = (
                key
                for key, obj in self._live.items()
                if not isinstance(obj, handles)
                or getattr(obj, "exit_code", -1) is not None
            )
            del self._live[next(settled, next(iter(self._live)))]
        key = secrets.token_hex(16)
        self._live[key] = value
        if isinstance(capture := getattr(value, "capture", None), Capture):
            _ = self._spawn(self._mirror(key, value, capture))
        return key

    async def _mirror(self, key: str, obj: object, capture: Capture) -> None:
        """Stream one live reference's output tail, so the owner reads it without a
        round trip.

        Frames are coalesced to the mirror interval; the final frame carries the
        completion state, and the pump ends once the object has settled and quieted.
        """
        seen, quiet = -1, 0
        while self._live.get(key) is obj:
            await asyncio.sleep(MIRROR_INTERVAL)
            changed = capture.seen != seen
            if changed:
                seen, quiet = capture.seen, 0
            else:
                quiet += 1
            finished = getattr(obj, "exit_code", None)
            if (changed or (finished is not None and quiet <= 1)) and (
                state := _mirror_state(obj, capture)
            ) is not None:
                self._send_mirror(key, state)
            if finished is not None and quiet >= 3:
                return

    def _invoke_reply(
        self,
        call_id: str,
        result: object,
        state: dict[str, object] | None = None,
    ) -> dict[str, object]:
        """One reference per result: inline the value when it can cross, retain it live.

        Typed composites (dataclasses, list subclasses) get both, so the owner can
        read them as values and still call methods on the live remote object. Plain
        data crosses raw: its methods are pure and its state already crossed, so a
        remote call would be the same computation plus a network fee, and retaining
        it would evict live references worth keeping.
        """
        reply: dict[str, object] = {"id": call_id, "ok": True}
        try:
            wire = encode(result)
            # As the link writes it, so a value that passes here is one it sends.
            encoded = albedo_link.encode(wire)
        except Unencodable, TypeError, ValueError, RecursionError:
            reply["handle"] = self._retain(result)
            return reply if state is None else {**reply, "state": state}
        if len(encoded) > MAX_RESULT_BYTES:
            limit = f"{MAX_RESULT_BYTES}-byte ceiling"
            evalue = f"result is {len(encoded)} bytes, over the {limit}"
            return _error_reply(call_id, "RemoteValueError", evalue, [])
        typed = (isinstance(result, list) and type(result) is not list) or (
            dataclasses.is_dataclass(result) and not isinstance(result, type)
        )
        if typed or state is not None:
            reply["handle"] = self._retain(result)
        if not typed and state is not None:
            return {**reply, "state": state}
        return {**reply, "value": wire}

    def _resolve_owner_ref(self, ref: str) -> object:
        obj = self._live.get(ref)
        if obj is None:
            raise LookupError(f"live reference {ref!r} is gone")
        return obj

    async def _resolve_owner_pending(self, pending: str) -> object:
        future = self._pending.get(pending)
        if future is None:
            raise LookupError(f"pending call {pending!r} is gone")
        ok, resolved = await future
        if not ok:
            _raise_failed(resolved)
        return resolved

    async def _resolve_owner_encoded_dict(
        self, pairs: list[object]
    ) -> dict[object, object]:
        # A dict whose keys JSON cannot hold, or shaped like a marker.
        entries: list[tuple[object, object]] = []
        for pair in pairs:
            if not isinstance(pair, list) or len(pair) != 2:
                raise ValueError("invalid owner dict argument")
            entries.append((pair[0], pair[1]))
        return {
            await self._owner_args(key): await self._owner_args(item)
            for key, item in entries
        }

    async def _owner_dict_arg(self, value: dict[object, object]) -> object:
        if set(value) == {"__ref__"} and isinstance(ref := value.get("__ref__"), str):
            return self._resolve_owner_ref(ref)
        if set(value) == {"pending"} and isinstance(
            pending := value.get("pending"), str
        ):
            return await self._resolve_owner_pending(pending)
        if set(value) == {"__bytes__"} and isinstance(value.get("__bytes__"), str):
            return decode(value)
        if set(value) == {"__dict__"} and isinstance(pairs := value["__dict__"], list):
            return await self._resolve_owner_encoded_dict(pairs)
        return {key: await self._owner_args(item) for key, item in value.items()}

    async def _owner_args(self, value: object) -> object:
        """Resolve owner argument markers back to what the call expects.

        `{"__ref__": id}` names a live reference and `{"pending": id}` a call whose
        result this argument uses, resolved in order like a pending target, so an
        argument raced ahead of its own reply still lands. `{"__bytes__": b64}` is
        byte data, the same marker a reply value uses, decoded by albedo_values.
        """
        if isinstance(value, dict):
            return await self._owner_dict_arg(value)
        if isinstance(value, list):
            return [await self._owner_args(item) for item in value]
        return value

    def _resolve(self, name: str) -> object:
        """The callable a namespace-path invoke addresses; handles resolve first."""
        parts = _path(name)
        obj = self._namespace.get(parts[0]) if parts else None
        if obj is None:
            raise LookupError(
                "no remote binding "
                + repr(parts[0] if parts else name)
                + "; rem.tools() lists what exists"
            )
        return functools.reduce(getattr, parts[1:], obj)

    async def _target_object(self, target: object) -> object | None:
        """The object a target names: a live reference, pending result, or nothing.

        A `{"pending": id}` target waits for the call that produced the object, so
        method calls raced ahead of their own reply still resolve in order.
        """
        if not isinstance(target, dict):
            return None
        key = target.get("handle")
        if isinstance(key, str):
            return self._resolve_owner_ref(key)
        pending = target.get("pending")
        if isinstance(pending, str):
            return await self._resolve_owner_pending(pending)
        return None

    def _mirror_base(self, base: object) -> None:
        """A call such as text() can see its job end, and the owner reads
        exit_code from the mirror, so the job's state goes ahead of the reply."""
        if isinstance(capture := getattr(base, "capture", None), Capture):
            key = next((key for key, held in self._live.items() if held is base), None)
            if key is not None and (state := _mirror_state(base, capture)) is not None:
                self._send_mirror(key, state)

    async def _resolve_chained(
        self, call_id: str, *, ok: bool, value: object, base: object
    ) -> tuple[object, dict[str, object]]:
        if not ok:
            _raise_failed(value)
        result = value
        if inspect.isawaitable(result) and not isinstance(result, tuple(self._handles)):
            result = await result
        self._mirror_base(base)
        return result, self._invoke_reply(call_id, result, _mirror_state(result))

    async def _finish_chained(
        self, call_id: str, *, ok: bool, value: object, base: object
    ) -> None:
        """Settle and answer one chained call, the way serve answers its own."""
        future = self._pending.get(call_id)
        failure: BaseException | None = None
        result: object = None
        try:
            result, reply = await self._resolve_chained(
                call_id, ok=ok, value=value, base=base
            )
        except BaseException as error:  # noqa: BLE001 -- settle pending future and return error reply for chained call
            failure = error
            reply = _failed_reply(call_id, error)
        finally:
            _settle(future, failure, result)
        self._send_invoked(reply)

    async def _call_args(
        self, args: Iterable[object], kwargs: Mapping[str, object]
    ) -> tuple[list[object], dict[str, object]]:
        """An invoke's or a chained call's arguments, resolved."""
        return [await self._owner_args(item) for item in args], {
            key: await self._owner_args(item) for key, item in kwargs.items()
        }

    async def _resolve_chain_entries(
        self, message: albedo_protocol.Invoke
    ) -> list[tuple[str, str, str, list[object], dict[str, object]]]:
        chain: list[tuple[str, str, str, list[object], dict[str, object]]] = []
        for entry in message.get("then", []):
            head = (entry["id"], entry["target"]["pending"], entry["name"])
            args, kwargs = await self._call_args(
                entry.get("args", ()), entry.get("kwargs", {})
            )
            chain.append((*head, args, kwargs))
        return chain

    async def _execute_owner_invoke(
        self,
        call_id: str,
        message: albedo_protocol.Invoke,
    ) -> tuple[
        object,
        dict[str, object] | None,
        list[tuple[str, bool, object, object]] | None,
    ]:
        async with self._calls:
            base = await self._target_object(message.get("target"))
            chained: list[tuple[str, bool, object, object]] | None = None
            if message.get("await") is True:
                if base is None:
                    raise ValueError("await needs a live or pending reference target")
                # A settled object that cannot be awaited (a spawned Browser) is
                # the result itself; the reply retains it as the same live
                # reference, so nothing is orphaned.
                result: object = await base if inspect.isawaitable(base) else base
            else:
                name = message.get("name", "")
                call = self._resolve(name) if base is None else _method(base, name)
                args, kwargs = await self._call_args(
                    message.get("args", []), message.get("kwargs", {})
                )
                # Chained arguments resolve first: once the call is made, its
                # chain must follow with nothing awaited in between.
                chain = await self._resolve_chain_entries(message)
                if not callable(call):
                    raise TypeError(f"owner invoke {name!r} is not callable")
                result = call(*args, **kwargs)
                if inspect.isawaitable(result) and not isinstance(
                    result, tuple(self._handles)
                ):
                    result = await result
                self._mirror_base(base)
                chained = _make_chain(call_id, (True, result), chain)
            return result, _mirror_state(result), chained

    async def serve(self, message: albedo_protocol.Invoke) -> None:
        """One owner tool call: resolve, call, await by the cell rule, reply once.

        The reply inlines the value when it can cross and otherwise retains the
        object as a live reference; `value` and `handle` are one concept. Awaitables
        run to completion unless their class is a registered handle, the same rule
        the local evaluator applies, so a tool's remote shape matches its local one.
        An explicit await of a live reference awaits it only when the object is
        awaitable (a job); otherwise the object is the answer, as a reference, so
        awaiting a call whose result is a plain live object (a spawned Browser)
        settles into that reference instead of raising.
        A job's reply carries its state, final when awaited, so the owner's poll() is
        never racy and the owner can match the job's wake to its reference before
        any mirror frame arrives. Every call's result object is retained briefly as
        a pending target for method calls that raced ahead of the reply.
        """
        call_id = message["id"]
        task = asyncio.current_task()
        assert task is not None
        loop = asyncio.get_running_loop()
        self._tasks[call_id] = task
        future: asyncio.Future[tuple[bool, object]] = loop.create_future()
        self._pending[call_id] = future
        self._pending.move_to_end(call_id)
        entries = message.get("then", [])
        for entry in entries:
            self._pending[entry["id"]] = loop.create_future()
        while len(self._pending) > LIVE_LIMIT:
            self._pending.popitem(last=False)
        chained: list[tuple[str, bool, object, object]] | None = None
        reply: dict[str, object]
        result: object = None
        state: dict[str, object] | None = None
        failure: BaseException | None = None
        try:
            result, state, chained = await self._execute_owner_invoke(call_id, message)
        except BaseException as error:  # noqa: BLE001 -- translate any owner-invoke failure into an error reply
            failure = error
            reply = _failed_reply(call_id, error)
        else:
            reply = self._invoke_reply(call_id, result, state)
        finally:
            self._tasks.pop(call_id, None)
            _settle(future, failure, result)
        self._send_invoked(reply)
        if chained is None:
            # The call failed before its chain was made: each chained call fails
            # with it, since what it was to be made on never existed.
            chained = [(entry["id"], False, failure, None) for entry in entries]
        for chained_id, ok, value, base in chained:
            _ = self._spawn(
                self._finish_chained(chained_id, ok=ok, value=value, base=base)
            )
