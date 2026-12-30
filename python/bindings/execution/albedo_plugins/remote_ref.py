"""Remote references, call construction, and argument encoding."""

import asyncio
import base64
import json
from collections.abc import Callable, Coroutine, Generator, Iterator
from typing import Any, Protocol, override

from albedo_api import Text, excerpt
from albedo_plugins.remote_errors import RemoteError, RemoteLost
from albedo_protocol import MirrorState
from albedo_values import InvalidValue, decode

_UNSET = sentinel("_UNSET")


class CallChannel(Protocol):
    """What a remote reference needs from its open connection."""

    @property
    def host(self) -> str: ...

    @property
    def closed(self) -> bool: ...

    @property
    def lost(self) -> str | None: ...

    def mirror_for(self, handle: str) -> MirrorState | None: ...

    def notify_read(self, handle: str) -> None: ...

    async def await_ref(self, handle: str) -> None: ...

    async def invoke_release(self, handle: str) -> None: ...

    def start(
        self,
        name: str,
        args: tuple[object, ...],
        kwargs: dict[str, object],
        *,
        handle: str | None = None,
        pending: str | None = None,
        label: str = "",
    ) -> RemoteRef: ...


def _revive[T](value: T) -> T:
    """Pickle hook target: a reference with a crossed value saves as its value."""
    return value


def decode_result(value: object) -> object:
    """Decode one successful result's inline value."""
    try:
        return decode(value)
    except InvalidValue as error:
        raise RemoteError(str(error)) from error


class RemoteRef:
    """One remote reference: pending, live, or settled into its value.

    A call returns this immediately -- the invoke is already in flight, no
    round trip blocks the call -- and the reference settles on first await.
    Methods called before the reply lands target the pending call, so
    `rem.run(program, ...)` behaves like local run: the handle exists now, `await`
    waits for the object, and mirrored job state answers tail() and poll()
    locally, with no round trip. A result whose value crossed reads and
    iterates like that value; its local methods run locally, and attributes
    that only exist remotely are remote calls.
    """

    def __init__(
        self,
        connection: CallChannel,
        *,
        handle: str | None = None,
        value: object = None,
        task: asyncio.Future[object] | None = None,
        call_id: str | None = None,
        label: str = "",
        cell: str | None = None,
    ) -> None:
        self._connection = connection
        self._handle = handle
        self._value = value
        self._task = task
        self._call_id = call_id
        self._label = label
        self._settled: object = _UNSET
        self._withdrawn: bool = False
        self._awaited = False  # an await here returned, so its result reached this cell
        self._waiters = 0  # awaits here still waiting on it
        self._cell = cell  # the cell that made it

    # --- mirrored job state: sync, like the local handle ---

    def tail(self, n: int = 4000, *, lines: int | None = None) -> Text:
        """The recent output of the remote job this reference holds: the last
        n characters, or its last `lines` lines."""
        state = self._mirror(read=False)
        text = state.get("tail", "")
        size = state.get("tail_bytes")
        if size is None:
            size = len(text.encode())
        seen = state.get("seen", 0)
        result = excerpt(
            text,
            n,
            lines,
            end=True,
            clipped=seen > size,
        )
        self._mirror()
        return result

    def poll(self) -> int | None:
        """The remote job's exit status so far, from the mirrored stream. A job
        whose connection died says so instead of running forever."""
        code = self._mirror().get("exit_code")
        if code is None and (lost := self._connection.lost):
            raise RemoteLost(lost)
        return code

    @property
    def exit_code(self) -> int | None:
        """The remote job's exit status; the mirror keeps it current."""
        return self.poll()

    @property
    def returncode(self) -> int | None:
        """`exit_code` under subprocess's name; both spellings answer."""
        return self.poll()

    @property
    def timed_out(self) -> bool:
        """Whether the remote job lost its deadline."""
        return self._mirror().get("timed_out", False)

    @property
    def duration(self) -> float | None:
        """The seconds the remote job ran, known once it ended."""
        return self._mirror().get("duration")

    @property
    def id(self) -> str | None:
        """The remote job's id, for output.read on the remote side."""
        return self._mirror().get("job")

    def _mirror(self, *, read: bool = True) -> MirrorState:
        if (failure := self._failure()) is not None:
            raise failure
        if self._handle is None:
            return {}
        state: MirrorState = self._connection.mirror_for(self._handle) or {}
        # A finished job read through its mirror is consumed on the remote side
        # too, or its kernel would keep retrying a wake this read satisfies.
        if read and state.get("exit_code") is not None and not self._withdrawn:
            self._withdrawn = True
            self._connection.notify_read(self._handle)
        return state

    def _failure(self) -> BaseException | None:
        """The error of a call that failed before anything awaited it. A ref
        nobody awaits (a long build left to wake the session) has no other way
        to say it never started."""
        task = self._task
        if task is None or not task.done() or task.cancelled():
            return None
        return task.exception()

    @property
    def is_claimed(self) -> bool:
        """Its result reached this side, or an await here is about to take it,
        so the job's wake is not owed."""
        return self._awaited or self._waiters > 0 or self._withdrawn

    @property
    def owner_cell(self) -> str | None:
        """The local cell that created this reference, if known."""
        return self._cell

    def bind_handle(self, handle: str) -> None:
        """Attach the remote handle once the invoke reply carries one."""
        self._handle = handle

    def accept_result(self, handle: str, encoded: object) -> None:
        """Decode and adopt the result of a successful invoke."""
        self._value = decode_result(encoded)
        self._handle = handle

    def launch(
        self,
        loop: asyncio.AbstractEventLoop,
        exchange: Coroutine[object, object, object],
        *,
        on_done: Callable[[], None] | None = None,
    ) -> None:
        """Own the invoke task until the reference is awaited or released."""
        task = loop.create_task(exchange)
        self._task = task
        if on_done is not None:
            task.add_done_callback(lambda _: on_done())

    def reject(self, loop: asyncio.AbstractEventLoop, error: Exception) -> None:
        """Settle a call that could not be sent as an awaitable failure."""
        failed: asyncio.Future[object] = loop.create_future()
        failed.set_exception(error)
        self._task = failed

    def wire_arg(self) -> object:
        """Encode this reference as an argument to another remote call."""
        if self._connection.closed:
            raise RemoteLost("cannot pass a reference from a closed connection")
        if self._handle is not None:
            return {"__ref__": self._handle}
        if self._task is not None:
            return {"pending": self._call_id}
        if self._settled is not _UNSET:
            return _encode_arg(self._settled)
        raise RemoteError("cannot pass an unusable remote reference")

    # --- the value surface: identical output to the local tool ---

    @override
    def __repr__(self) -> str:
        if (failure := self._failure()) is not None:
            return f"<failed remote {self._label or 'call'}: {failure}>"
        if self._value is not None:
            return repr(self._value)
        if self._handle is not None:
            return f"<remote reference {self._handle[:8]} on {self._connection.host}>"
        return f"<pending remote {self._label or 'call'}; await it>"

    __str__ = __repr__

    def _wanted(self) -> Any:  # noqa: ANN401
        if self._value is None and self._handle is None:
            raise TypeError(
                f"the remote {self._label or 'result'} is still pending; await it first"
            )
        if self._value is None:
            raise TypeError(
                "a live remote reference is not a value; await it or call its methods"
            )
        return self._value

    def __iter__(self) -> Iterator[object]:
        return iter(self._wanted())

    def __len__(self) -> int:
        return len(self._wanted())

    def __getitem__(self, key: object) -> Any:  # noqa: ANN401
        return self._wanted()[key]

    def __contains__(self, key: object) -> bool:
        return key in self._wanted()

    @override
    def __eq__(self, other: object) -> bool:
        return self._value == other if self._value is not None else self is other

    @override
    def __dir__(self) -> list[str]:
        return sorted(
            set(dir(type(self)))
            | (set(dir(self._value)) if self._value is not None else set())
        )

    @override
    def __reduce__(self) -> tuple[Callable[[object], object], tuple[object]]:
        if self._value is None:
            raise TypeError(
                "a live remote reference cannot be saved; await or release it first"
            )
        return _revive, (self._value,)

    # --- the remote surface ---

    def __getattr__(self, name: str) -> Any:  # noqa: ANN401
        if name.startswith("_"):
            raise AttributeError(name)
        if (failure := self._failure()) is not None:
            raise failure
        if self._value is not None and hasattr(self._value, name):
            return getattr(self._value, name)
        if self._connection.closed:
            raise RemoteLost(
                f"the connection for reference {self._label or '?'} is closed"
            )
        if self._handle is not None:
            return RemoteCall(self._connection, self._handle, name)
        return RemoteCall(
            self._connection,
            None,
            name,
            pending=self._call_id,
            label=f"{self._label}.{name}" if self._label else name,
        )

    def __await__(self) -> Generator[object, None, object]:
        return self._wait().__await__()

    async def _wait(self) -> object:
        # Counted now, like a local job: the await crosses the connection only
        # after the reply to the call, and a quick job is done before that. An
        # await cut short interrupts the remote one too, so the remote job owes
        # its wake again and this reference no longer claims it.
        self._waiters += 1
        try:
            result = await self._settle()
            self._awaited = True
        finally:
            self._waiters -= 1
        return result

    async def _settle(self) -> object:
        """Resolve the in-flight call; awaiting a live object awaits the object."""
        if self._task is not None:
            task, self._task = self._task, None
            result = await task
            if result is not self:
                self._settled = result
                return result
        if self._settled is not _UNSET:
            return self._settled
        if self._handle is not None and self._value is None:
            await self._connection.await_ref(self._handle)
        return self

    async def release(self) -> None:
        """Drop the live reference; the object itself is the remote plugin's to keep."""
        if self._task is not None:
            self._task.cancel()
            self._task = None
            return
        if self._handle is not None:
            await self._connection.invoke_release(self._handle)
        self._value = None


class RemoteCall:
    """A method of the remote namespace, of one live reference, or of a pending call."""

    def __init__(
        self,
        connection: CallChannel,
        handle: str | None,
        name: str,
        pending: str | None = None,
        label: str | None = None,
    ) -> None:
        self._connection = connection
        self._handle = handle
        self._name = name
        self._pending = pending
        self._label = label or name

    def __call__(self, *args: object, **kwargs: object) -> RemoteRef:
        """Start the call now; the reference it produces settles on first await."""
        return self._connection.start(
            self._name,
            args,
            kwargs,
            handle=self._handle,
            pending=self._pending,
            label=self._label,
        )

    def __await__(self) -> Generator[object, None, object]:
        """Awaiting an uncalled method runs it with no arguments, like a property."""
        return self().__await__()

    def __getattr__(self, name: str) -> RemoteCall:
        if name.startswith("_"):
            raise AttributeError(name)
        return RemoteCall(
            self._connection,
            self._handle,
            f"{self._name}.{name}",
            pending=self._pending,
        )

    @override
    def __repr__(self) -> str:
        where = (
            self._handle[:8]
            if self._handle
            else (self._pending[:8] if self._pending else "namespace")
        )
        return f"<remote call {self._name} on {where}>"


# The key sets the remote's argument reader takes for something else.
_ARG_MARKERS = {
    frozenset(keys) for keys in (["__ref__"], ["pending"], ["__bytes__"], ["__dict__"])
}


def _encode_dict_arg(value: dict[object, object]) -> dict[str, object]:
    if all(isinstance(key, str) for key in value) and (
        frozenset(value) not in _ARG_MARKERS
    ):
        return {str(key): _encode_arg(item) for key, item in value.items()}
    # Keys a JSON object cannot hold, or a key set the remote reads as a
    # reference, a pending call or bytes: the pairs.
    pairs = []
    for key, item in value.items():
        if not (isinstance(key, (str, int, float, bytes)) or key is None):
            raise RemoteError(
                f"cannot pass a dict keyed by {type(key).__name__} to a remote call"
            )
        pairs.append([_encode_arg(key), _encode_arg(item)])
    return {"__dict__": pairs}


def _encode_arg(value: object) -> object:
    """References pass as references; everything else must already be wire data."""
    if isinstance(value, RemoteRef):
        return value.wire_arg()
    if isinstance(value, (str, int, float, bool)) or value is None:
        return value
    if isinstance(value, (bytes, bytearray)):
        return {"__bytes__": base64.b64encode(bytes(value)).decode("ascii")}
    if isinstance(value, list):
        return [_encode_arg(item) for item in value]
    if isinstance(value, dict) and type(value) is dict:
        return _encode_dict_arg(value)
    try:
        json.dumps(value)
    except (TypeError, ValueError) as error:
        raise RemoteError(
            f"cannot pass {type(value).__name__} to a remote call: only wire data "
            "and remote references cross"
        ) from error
    else:
        return value
