"""Python plugin boundary; imported without starting a kernel."""

import ast
import asyncio
import importlib
import importlib.util
import inspect
import keyword
import textwrap
from abc import ABC, abstractmethod
from collections.abc import Awaitable, Callable, Generator, Mapping, Sequence
from dataclasses import dataclass
from typing import Any, Protocol, Self, TypedDict, TypeVar, overload

from albedo_layout import ROOT, add_import_roots, import_roots
lazy from albedo_protocol import Event, JobList, JobRead


def _install_binding_roots() -> None:
    """Make the shipped albedo_plugins portions available before loading cells."""
    roots = (ROOT, *import_roots("bindings", namespace="albedo_plugins"))
    portions = [root / "albedo_plugins" for root in roots]
    portions = [portion for portion in portions if portion.is_dir()]
    if not portions:
        return

    add_import_roots(roots)
    spec = importlib.util.find_spec("albedo_plugins")
    if (
        spec is None
        or spec.origin is not None
        or spec.submodule_search_locations is None
    ):
        raise ImportError("albedo_plugins must be the shipped namespace package")

    # A namespace normally recalculates its search locations when sys.path
    # changes. Keep builtin imports rooted in the shipped tree after the
    # workspace enters sys.path, including bindings with lazy dependencies.
    namespace = importlib.import_module("albedo_plugins")
    namespace.__path__ = [str(portion) for portion in portions]
    if namespace.__spec__ is not None:
        namespace.__spec__.submodule_search_locations = namespace.__path__


_install_binding_roots()

RETAIN = 1024 * 1024  # output bytes kept per channel; a late pipe reads them
OUTPUT_PREVIEW = 64 * 1024


class HostError(Exception):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code


type HostFailure = HostError

type Host = Callable[[str, dict[str, object]], Awaitable[object]]
type HostNow = Callable[[str, dict[str, object]], object]


def scoped_host(host: Host, error_type: type[HostError]) -> Host:
    """Translate structured failures at a plugin's host boundary."""

    async def call(method: str, args: dict[str, object]) -> object:
        try:
            return await host(method, args)
        except HostError as error:
            raise error_type(error.code, str(error)) from error

    return call


@dataclass
class HostSlot:
    """A plugin's host, which its setup installs. Bound objects call through
    the slot rather than holding the host, so a saved namespace keeps them;
    the reply helpers raise TypeError when a reply has the wrong shape."""

    plugin: str
    host: Host | None = None

    def __call__(self, method: str, args: dict[str, object]) -> Awaitable[object]:
        if self.host is None:
            raise RuntimeError(f"{self.plugin} plugin not initialized")
        return self.host(method, args)

    async def dict_reply(
        self, method: str, args: dict[str, object]
    ) -> dict[str, object]:
        return reply_as(dict, await self(method, args), method)

    async def list_reply(self, method: str, args: dict[str, object]) -> list[object]:
        return reply_as(list, await self(method, args), method)

    async def records[R](
        self,
        method: str,
        args: dict[str, object],
        kind: Callable[[dict[str, object]], R],
    ) -> list[R]:
        return reply_records(await self(method, args), method, kind)


def reply_as[T](kind: type[T], reply: object, method: str) -> T:
    if not isinstance(reply, kind):
        raise TypeError(
            f"expected {kind.__name__} from {method}, got {type(reply).__name__}"
        )
    return reply


def reply_records[R](
    reply: object, method: str, kind: Callable[[dict[str, object]], R]
) -> list[R]:
    """A list of dicts from `method`, each made a `kind`."""
    entry = method + " entry"
    return [kind(reply_as(dict, item, entry)) for item in reply_as(list, reply, method)]


type Send = Callable[[dict[str, object]], None]
# Shutdown callbacks run while the loop can still run code; returning an
# awaitable lets a plugin clean up asynchronously.
type Cleanup = Callable[[], object]


_T = TypeVar("_T")


class Text(str):
    """A result that is ready now. Awaiting it is harmless, so a synchronous
    call reads the same with or without `await`. `.content` and `.text` are the
    text itself, for code written against a response object."""

    def __await__(self) -> Generator[None, None, Self]:
        yield from ()
        return self

    @property
    def content(self) -> str:
        return str(self)

    @property
    def text(self) -> str:
        return str(self)


class OutputPage(Text):
    """A text page with the byte offset at which to resume reading."""

    __slots__ = ("next_offset",)
    next_offset: int

    def __new__(cls, text: str, next_offset: int) -> Self:
        page = super().__new__(cls, text)
        page.next_offset = next_offset
        return page

    def __getnewargs_ex__(self) -> tuple[tuple[str, int], dict[str, object]]:
        return (str(self), self.next_offset), {}


class ReadyList(list[_T]):
    """A list result that is ready now; like Text, it may be awaited."""

    def __await__(self) -> Generator[None, None, Self]:
        yield from ()
        return self


class Record(dict[str, Any]):
    """A result record: `item["id"]` and `item.id` both work, it prints and
    serializes as the plain dict it is, and it may be awaited like Text."""

    __slots__ = ()

    def __getattr__(self, name: str) -> object:
        try:
            return self[name]
        except KeyError:
            raise AttributeError(
                f"{type(self).__name__} has no field {name!r}; "
                f"its fields are {', '.join(self) or 'none'}"
            ) from None

    def __await__(self) -> Generator[None, None, Self]:
        yield from ()
        return self


@overload
def nested_record[T](value: dict[str, T]) -> Record: ...


@overload
def nested_record[T](value: list[T]) -> list[object]: ...


@overload
def nested_record(value: object) -> object: ...


def nested_record(value: object) -> object:
    """Convert dictionaries inside lists and records to attribute-accessible records."""
    if isinstance(value, dict):
        return Record({key: nested_record(item) for key, item in value.items()})
    if isinstance(value, list):
        return [nested_record(item) for item in value]
    return value


def saved_source(fn: object) -> str | None:
    """The source of a plain module-level `def` or `async def` without
    closures, which `rebuilt` can turn back into the function after a kernel
    restart; None for any other callable, or one Python cannot quote."""
    if not inspect.isfunction(fn):
        return None
    if fn.__name__ == "<lambda>" or fn.__qualname__ != fn.__name__:
        return None
    if fn.__closure__ is not None:
        return None
    try:
        return textwrap.dedent(inspect.getsource(fn))
    except OSError, TypeError:
        return None


def rebuilt(
    source: str, namespace: dict[str, object], filename: str
) -> Callable[[object], object] | None:
    """The function `source` defines, compiled in the session's namespace so
    the names it uses resolve there; None when it defines none. Only for
    source the session's own code saved with `saved_source`."""
    definition = next(
        (
            node
            for node in ast.parse(source).body
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))
        ),
        None,
    )
    if definition is None:
        return None
    scratch: dict[str, object] = {}
    exec(compile(source, filename, "exec"), namespace, scratch)  # noqa: S102
    fn = scratch.get(definition.name)
    return fn if callable(fn) else None


MAX_JOB_SECONDS = 86400  # a day: long builds fit, a deadline in ms does not


def check_timeout(timeout: float) -> None:
    """Raise unless a job timeout is within 0 < timeout <= MAX_JOB_SECONDS."""
    if not 0 < timeout <= MAX_JOB_SECONDS:
        raise ValueError(
            f"timeout is in seconds: 0 < timeout <= {MAX_JOB_SECONDS} required,"
            f" got {timeout:g}"
            + (" (milliseconds?)" if timeout > MAX_JOB_SECONDS else "")
        )


def _excerpt_chars(
    text: str, chars: int, *, end: bool, clipped: bool, recovery: str
) -> Text:
    if not 0 <= chars <= OUTPUT_PREVIEW:
        raise ValueError(f"0 <= n <= {OUTPUT_PREVIEW} for previews; {recovery}")
    if clipped and chars > len(text):
        raise ValueError(
            f"the retained preview cannot supply {chars} characters; {recovery}"
        )
    return Text((text[-chars:] if end else text[:chars]) if chars else "")


def _excerpt_lines(
    text: str, lines: int, *, end: bool, clipped: bool, recovery: str
) -> Text:
    if lines < 0:
        raise ValueError("lines must be nonnegative")
    kept = text.splitlines(keepends=True)
    # A window cut through a line cannot count that fragment as a whole line.
    if clipped and kept:
        if end:
            kept = kept[1:]
        elif not kept[-1].endswith(("\n", "\r")):
            kept = kept[:-1]
    if clipped and lines > len(kept):
        raise ValueError(
            f"the retained preview cannot supply {lines} lines; {recovery}"
        )
    return Text("".join(kept[-lines:] if end else kept[:lines]) if lines else "")


def excerpt(
    text: str, chars: int, lines: int | None, *, end: bool, clipped: bool = False
) -> Text:
    """A requested preview, never silently reduced to the retained window."""
    recovery = "use job.read() for complete text or job.save(path) for exact bytes"
    if lines is None:
        return _excerpt_chars(text, chars, end=end, clipped=clipped, recovery=recovery)
    return _excerpt_lines(text, lines, end=end, clipped=clipped, recovery=recovery)


class AttachMedia(Protocol):
    def __call__(self, data: bytes, fps: float | None = None, /) -> str: ...


class HostMedia(TypedDict):
    receipt: str
    mime_type: str
    width: int
    height: int
    bytes: int


class OutputCapture(Protocol):
    data: bytearray  # the retained start of the output, as written
    seen: int  # bytes written, retained or not
    finished: bool

    @property
    def retained(self) -> int: ...

    def read_bytes(self, offset: int, limit: int) -> bytes: ...

    def finish(self) -> None: ...

    def write(self, text: str) -> None: ...

    def write_bytes(self, data: bytes | bytearray | memoryview) -> None: ...

    def tail(self, limit: int = 65536) -> bytes: ...

    def read(self, offset: int = 0, limit: int = 4000) -> str: ...

    def persist(self) -> dict[str, object] | None: ...


type SaveState = Callable[[str], object]


class PartialSave(Exception):
    """Raised by a state hook that kept `state` but could not keep the parts
    `lost` names, so a restore brings back the rest and reports the loss."""

    def __init__(self, state: object, lost: list[str]) -> None:
        super().__init__(", ".join(lost))
        self.state, self.lost = state, lost


type RestoreState = Callable[[object, Mapping[str, OutputCapture]], None]
type StopJobHandler = Callable[[str], Awaitable[dict[str, object] | None]]
type EventHandler = Callable[[Event], Awaitable[None]]
type JobViewHandler = Callable[
    [JobList | JobRead],
    dict[str, object] | None | Awaitable[dict[str, object] | None],
]


class Bounded(Protocol):
    def __call__[T](
        self, call: Callable[[], Awaitable[T]], seconds: float, /
    ) -> Awaitable[T]: ...


class KernelVisit(ABC):
    @abstractmethod
    async def _handoff(
        self, spawn: Callable[[str, str], Awaitable[object]]
    ) -> object: ...


@dataclass(frozen=True)
class PythonApi:
    loop: asyncio.AbstractEventLoop
    host: Host
    HostError: type[HostFailure]
    # Retain an output channel under the background job ID for later reads.
    capture: Callable[[str], OutputCapture]
    preview: int
    send: Send
    on_shutdown: Callable[[Cleanup], None]
    background_handle: Callable[[type[object]], None]
    # Notify the job on read so it can withdraw an outstanding completion wake.
    watch_output: Callable[[str, Callable[[], None]], None]
    # Drop internal job output from retention.
    forget_output: Callable[[str], None]
    # bad bytes raise ValueError, and overflow comes back as a file path
    attach_media: AttachMedia
    attach_image: AttachMedia
    # Check image support before rendering.
    require_images: Callable[[], None]
    # Block for a synchronous host route that answers immediately.
    host_now: HostNow
    # A stop handler returns an ok/error reply, or None for an unknown job.
    on_stop_job: Callable[[StopJobHandler], None]
    # ID of the running cell, or None outside a cell.
    cell: Callable[[], str | None]
    # True when the caller outlived its cell and no one will see its reads.
    cell_ended: Callable[[], bool]
    # List (id, command) for jobs that outlive a cancelled cell.
    on_cell_jobs: Callable[[Callable[[str], list[tuple[str, str]]]], None]
    # Run each named event handler in its own task and log failures.
    # Events have no reply frame. Handlers answer through host routes.
    on_event: Callable[[str, EventHandler], None]
    # Answer job_list with {"ok": True, "jobs": [...]}, or job_read with
    # the reply fields. Return None for another plugin's job.
    on_job_view: Callable[[JobViewHandler], None]
    # Repeat daemon registrations after each attach.
    on_attach: Callable[[Callable[[], Awaitable[None]]], None]
    # A resource that cannot survive a namespace save keeps this kernel alive.
    owns_resources: Callable[[Callable[[], bool]], None]
    # Rebuild session-authored functions in their original namespace.
    namespace: dict[str, object]  # noqa: AL026 -- live Python REPL namespace.
    # Interrupt plugin user code at its deadline, including synchronous code.
    bounded: Bounded
    # Save a picklable value under the plugin name. Restore it with revived
    # captures indexed by ID before the kernel unpickles the namespace.
    on_state: Callable[[str, SaveState, RestoreState], None]
    # Recheck the active cell after fetching media.
    active_media_cell: Callable[[], str]
    attach_host_media: Callable[[str, HostMedia, float | None], str]
    version: int = 1
    # Remote kernels boot the same binding selection as their owner.
    modules: Sequence[str] = ()
    # the first cell must see the new owner even if a plugin takes time to switch
    on_owner_change: Callable[[Callable[[], Awaitable[None]]], None] | None = None


class _Ready[T]:
    def __init__(self, value: T) -> None:
        self._value = value

    def __await__(self) -> Generator[None, None, T]:
        yield from ()
        return self._value


def resolved[T](value: T) -> Awaitable[T]:
    """Return an awaitable that resolves synchronously to `value`."""
    return _Ready(value)


class PythonPlugin(Protocol):
    def setup(
        self, api: PythonApi
    ) -> dict[str, object] | Awaitable[dict[str, object]]: ...


def plugin_module(name: object) -> str:
    """The importable module for a declared plugin name: a dotted name as given,
    a bare one under `albedo_plugins`. Session loading and spare preloading
    share it, so both accept exactly the same declarations."""
    if not isinstance(name, str) or not all(
        part.isidentifier() and not keyword.iskeyword(part) for part in name.split(".")
    ):
        raise ValueError(f"invalid Python plugin module: {name!r}")
    if name in ("hook", "albedo_hook", "albedo_plugins.hook"):
        return "albedo_hook"
    return name if "." in name else "albedo_plugins." + name


async def _load_plugin_module(
    module: str, api: PythonApi, namespace: dict[str, object]
) -> None:
    loaded = importlib.import_module(module)
    setup = getattr(loaded, "setup", None)
    if not callable(setup):
        raise ValueError(  # noqa: TRY004 -- plugin validation contract
            "plugin module must define setup(api)"
        )
    exports: object = setup(api)
    if inspect.isawaitable(exports):
        exports = await exports
    if not isinstance(exports, dict) or not all(
        isinstance(name, str)
        and name.isidentifier()
        and not name.startswith("_")
        and not keyword.iskeyword(name)
        for name in exports
    ):
        raise ValueError("setup(api) must return a dict of public Python bindings")
    collisions = namespace.keys() & exports.keys()
    if collisions:
        raise ValueError(
            f"duplicate or reserved bindings: {', '.join(sorted(collisions))}"
        )
    namespace.update(exports)


async def load_plugins(
    names: Sequence[str], api: PythonApi, namespace: dict[str, object]
) -> None:
    """Load explicitly trusted modules before the workspace enters sys.path.

    setup(api) returns public REPL bindings, or an awaitable that resolves them,
    so a plugin may call api.host while the kernel boots. Plugins use api.host
    for host RPC, api.on_shutdown for cleanup, and api.background_handle for
    nonblocking jobs. This is composition, not isolation: installed plugins
    execute trusted code.
    """
    modules: dict[str, None] = {}
    for name in names:
        module = plugin_module(name)
        if module in modules:
            raise ValueError(f"duplicate Python plugin module: {module}")
        modules[module] = None
    for module in modules:
        try:
            await _load_plugin_module(module, api, namespace)
        except Exception as error:
            raise RuntimeError(f"Python plugin {module}: {error}") from error
