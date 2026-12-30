"""Python kernel runtime: link dispatch, cell execution loop, and startup."""

import ast
import asyncio
import codecs
import collections
import contextlib
import contextvars
import dataclasses
import faulthandler
import functools
import inspect
import io
import os
import pathlib
import secrets
import signal
import sys
import threading
import time
import traceback
import weakref
from collections.abc import Awaitable, Callable, Coroutine, Mapping, Sequence
from time import monotonic_ns
from types import CodeType, FrameType, ModuleType
from typing import NamedTuple, TypedDict, override
lazy import shutil
lazy import tempfile

import albedo_alarms
import albedo_api
import albedo_bundle
import albedo_capture
import albedo_cell_compile
import albedo_cell_jobs
import albedo_cell_memory
import albedo_cell_metrics
import albedo_cell_tools
import albedo_layout
import albedo_link
import albedo_memory
import albedo_notices
import albedo_proc
import albedo_protocol
import albedo_quiescence
import albedo_shell
import albedo_spill
import albedo_state
import albedo_trace
from albedo_capture import CELL_PREVIEW, MAX_CLIP_BYTES, PREVIEW, Capture
from albedo_cell_compile import (
    Bindings,
    Namespace,
    build_preloaded,
    cell_traceback,
    degenerate_reason,
    first_line,
    remember_source,
)
from albedo_cell_memory import fault_description
from albedo_cell_tools import Cells, CellsRuntime, Output, Stream, parallel, show
from albedo_protocol import parse_incoming
lazy import albedo_cell_invoke

CLEANUP_DEADLINE = (
    1.5  # seconds: plugins must finish cleanup inside the supervisor's patience
)
LIMITS = {"cell": 16, "job": 64, "native": 1}  # retained captures per kind
CELL: contextvars.ContextVar[Capture | None] = contextvars.ContextVar(
    "cell", default=None
)
FIRST_ATTACH_GRACE = 60.0  # seconds a detached kernel waits for its first attach
LOOP = asyncio.new_event_loop()
asyncio.set_event_loop(LOOP)

albedo_proc.reap_stopped_safely(LOOP)
QUEUE: asyncio.Queue[albedo_protocol.Execute | albedo_protocol.State] = asyncio.Queue()
PENDING: dict[str, asyncio.Future[albedo_protocol.HostReply]] = {}
# Host calls a synchronous API waits for; the reader thread hands their reply
# over directly, since the loop it would go through is the one waiting.
WAITING: dict[str, tuple[threading.Event, list[albedo_protocol.HostReply]]] = {}
HOST_NOW_TIMEOUT = 30.0
HOST_SLOTS = asyncio.Semaphore(32)
BACKGROUND_SECONDS = max(
    0.01, float(os.environ.get("ALBEDO_CELL_BACKGROUND_SECONDS", "60"))
)


class CellResult(TypedDict, extra_items=object):
    id: str
    status: str
    output: str
    value: str
    truncated: bool
    images: list[object]


CELL_TASKS: dict[str, asyncio.Task[CellResult]] = {}
CELL_CAPTURES: dict[str, Capture] = {}
CELL_INTERRUPTIONS: dict[str, str] = {}
CELL_STARTS: dict[
    str, tuple[int, float]
] = {}  # (footprint, monotonic) as each running cell began
BACKGROUNDED = albedo_cell_jobs.Backgrounded(LIMITS)
BACKGROUND_RESULTS: dict[str, dict[str, object]] = {}
# Running cells by id, each with how to claim it after a daemon restart: its
# done frame, after backgrounding it if it still runs (`CellTimers.claim`).
CLAIMS: dict[str, Callable[[], CellResult]] = {}
READ_CELLS: set[str] = set()
CELL_NOTICES = albedo_notices.Notices("cells")
NOTICED: set[str] = set()  # cells a stored notice names whose result is unread
ARCHIVES: collections.OrderedDict[str, Capture] = collections.OrderedDict()
# Finished executions by cell id: a replayed execute answers with its result
# instead of running the cell twice. Queued or running ones are in EXECUTING.
FINISHED: collections.OrderedDict[str, CellResult] = collections.OrderedDict()
FINISHED_LIMIT = 16
# Base64 image text kept across finished results; older results drop theirs first.
FINISHED_IMAGE_BYTES = 8 * 1024 * 1024
EXECUTING: set[str] = set()
# Interrupts that arrived while their cell was still queued, by cell id.
INTERRUPTS: dict[str, str] = {}
RESOURCE_OWNERS: list[Callable[[], bool]] = []
# Tasks whose bounded() deadline passed: SIGINT interrupts the one holding the
# loop, as it interrupts a cell.
EXPIRED_TASKS: set[asyncio.Task[object]] = set()
# Plugins naming the jobs a cell started that still run, for cells.cancel.
CELL_JOBS: list[Callable[[str], list[tuple[str, str]]]] = []
# Plugins' own saved state (the run plugin's job book), by plugin name.
STATE_HOOKS: dict[str, tuple[albedo_api.SaveState, albedo_api.RestoreState]] = {}


class SavedSnapshot(NamedTuple):
    path: str
    changes: int
    identity: tuple[int, int]
    report: dict[str, object]


@dataclasses.dataclass
class _State:
    link: albedo_link.StdioLink | albedo_link.SocketLink | None = None
    run_dir: str | None = None  # a detached kernel's run directory, None over stdio
    cell_announcer: asyncio.Task[None] | None = None
    interrupt_capture: Capture | None = None
    quiescence: albedo_quiescence.Quiescence | None = None
    last_work: tuple[int, bool, bool, tuple[tuple[str, str, int], ...]] | None = None
    # Bumped by every message that may change what a snapshot writes: anything the
    # owner sends but a snapshot, a read, or an interrupt (whose cell already
    # counted), and every job start and end. A snapshot at an unchanged count, to
    # an unchanged file, answers with the last one.
    changes: int = 0
    saved: SavedSnapshot | None = None
    native: Capture = dataclasses.field(
        default_factory=lambda: Capture("native", "native")
    )
    native_fd: int = -1
    death_fd: int | None = None
    rebinding: bool = False
    shutting_down: bool = False


STATE = _State()


def _link() -> albedo_link.StdioLink | albedo_link.SocketLink:
    assert STATE.link is not None
    return STATE.link


UNCHANGING = frozenset(
    {"snapshot", "interrupt", "introspect", "job_list", "job_read", "event"}
)
READY = threading.Event()
INJECTED: set[str] = {"__name__", "__builtins__", "_"}
NAMESPACE = Namespace({"__name__": "__main__"}, injected=INJECTED)
DEFINITIONS: collections.OrderedDict[str, str] = collections.OrderedDict()
# Dotted imports can have several replay entries for one Python binding.
DEFINITION_ALIASES: dict[str, set[str]] = {}
CLEANUP: list[albedo_api.Cleanup] = []
STOP_HANDLERS: list[Callable[[str], Awaitable[dict[str, object] | None]]] = []
JOB_VIEWS: list[albedo_api.JobViewHandler] = []
BACKGROUND_TASKS: set[asyncio.Task[None]] = set()
# Plugins' handlers for daemon events, by the event name they registered for.
EVENT_HANDLERS: dict[str, list[albedo_api.EventHandler]] = {}
HANDLES: list[type[object]] = [asyncio.Task]
WITHHELD: dict[str, object] = {}
OWNER_HOOKS: list[Callable[[], Awaitable[None]]] = []
# Plugins' coroutines for each attach of a daemon (api.on_attach).
ATTACH_HOOKS: list[Callable[[], Awaitable[None]]] = []
NATIVE_LOCK = threading.RLock()
DECODER = codecs.getincrementaldecoder("utf-8")("replace")
NATIVE_SINKS: dict[asyncio.Task[object], Capture] = {}
ACTIVE_CAPTURES: set[str] = set()
READ_WATCHERS: dict[
    str, Callable[[], None] | weakref.WeakMethod[Callable[[], None]]
] = {}


def _spawn_task(coro: Coroutine[object, object, None]) -> asyncio.Task[None]:
    task = LOOP.create_task(coro)
    BACKGROUND_TASKS.add(task)
    task.add_done_callback(BACKGROUND_TASKS.discard)
    return task


def forget_output(id: str) -> None:
    ARCHIVES.pop(id, None)
    READ_WATCHERS.pop(id, None)
    BACKGROUNDED.forget(id)


def send(value: Mapping[str, object]) -> None:
    if value.get("type") in ("job_start", "job", "jobs"):
        STATE.changes += 1
    with albedo_trace.undiffed():
        _link().send(value)


@functools.cache
def _invoker() -> albedo_cell_invoke.OwnerInvoker:
    """Only kernels handling remote owner requests need a live reference table."""
    return albedo_cell_invoke.OwnerInvoker(
        namespace=NAMESPACE,
        handles=HANDLES,
        spawn=_spawn_task,
        send_invoked=lambda body: send({"type": "invoked", **body}),
        send_mirror=lambda handle, state: send(
            {"type": "mirror", "handle": handle, **state}
        ),
    )


async def cleanup() -> None:
    """Run plugin cleanup; a callback may return an awaitable to clean up
    asynchronously."""
    for close in reversed(CLEANUP):
        try:
            result = close()
            if inspect.isawaitable(result):
                await result
        except BaseException as error:  # noqa: BLE001 -- one cleanup callback failure must not skip remaining callbacks
            # a disconnected owner must not prevent other cleanup callbacks
            with contextlib.suppress(OSError, ValueError):
                send(
                    {
                        "type": "cleanup",
                        "module": getattr(close, "__module__", "plugin"),
                        "failures": [f"{type(error).__name__}: {error}"],
                    }
                )


def record_death(reason: str) -> None:
    if STATE.death_fd is not None:
        with contextlib.suppress(OSError):
            _ = os.write(
                STATE.death_fd, (reason.strip() + "\n").encode("utf-8", "replace")
            )


def fatal_signal(signum: int, _frame: FrameType | None) -> None:
    if STATE.shutting_down:
        return
    try:
        name = signal.Signals(signum).name
    except ValueError:
        name = f"signal {signum}"
    record_death(f"received {name}")
    if STATE.run_dir is not None:
        with contextlib.suppress(OSError):
            (pathlib.Path(STATE.run_dir) / "kernel.sock").unlink()
    os.killpg(os.getpid(), signal.SIGKILL)


def die() -> None:
    """Leave the session: clean up while the loop can still run it, then kill our group.

    Called from the reader thread and from the main thread, never from a loop
    callback, so cleanup may await without deadlocking the interpreter.
    """
    STATE.shutting_down = True
    failure = None
    try:
        if LOOP.is_running():
            asyncio.run_coroutine_threadsafe(cleanup(), LOOP).result(CLEANUP_DEADLINE)
        else:
            LOOP.run_until_complete(asyncio.wait_for(cleanup(), CLEANUP_DEADLINE))
    except TimeoutError:
        # cleanup() catches each callback's own errors, so this is the
        # deadline: a callback ran long, or a cell held the loop throughout.
        failure = f"plugin cleanup did not finish within {CLEANUP_DEADLINE} s"
    except BaseException as error:  # noqa: BLE001 -- report any cleanup failure to owner before shutdown
        failure = f"{type(error).__name__}: {error}"
    if failure is not None:
        # the owner disconnected; it independently tracks our groups
        with contextlib.suppress(OSError, ValueError):
            send(
                {
                    "type": "cleanup",
                    "module": "kernel",
                    "failures": [f"cleanup incomplete: {failure}"],
                }
            )
    if STATE.run_dir is not None:
        # No socket left behind: an attach from now on learns we are gone.
        shutil.rmtree(STATE.run_dir, ignore_errors=True)
    # The interpreter and its subprocesses own a separate process group.
    os.killpg(os.getpid(), signal.SIGKILL)


def receive(frame: object) -> None:
    """Act on one frame from the owner, on the link's reader thread."""
    try:
        message = parse_incoming(frame)
    except ValueError:
        die()
        return
    if message["type"] == "shutdown" or (
        STATE.rebinding and message["type"] != "reply"
    ):
        die()
        return
    if message["type"] == "hook_scope":
        link = STATE.link
        ok = isinstance(link, albedo_link.SocketLink) and link.configure_hooks(
            message["epoch"], message["names"]
        )
        send({"type": "hook_scope", "id": message["id"], "ok": ok})
    elif message["type"] == "interrupt":
        cell_id = message["id"]
        capture = CELL_CAPTURES.get(cell_id)
        if capture is not None:
            STATE.interrupt_capture = capture
            CELL_INTERRUPTIONS[cell_id] = message.get("reason", "cancelled")
            os.kill(os.getpid(), signal.SIGINT)
            _ = LOOP.call_soon_threadsafe(interrupt_queued, message)
        else:
            # The loop takes it after the execute it may name, not started yet.
            _ = LOOP.call_soon_threadsafe(deliver, message)
    elif message["type"] == "reply" and message["id"] in WAITING:
        arrived, answer = WAITING[message["id"]]
        answer.append(message["value"])
        arrived.set()
    elif message["type"] == "cell_claim":
        # off the loop, which a cell's code may hold, and off this reader, which
        # must keep reading while the claim's clips go out.
        threading.Thread(target=answer_claim, args=(message,), daemon=True).start()
    else:
        _ = LOOP.call_soon_threadsafe(deliver, message)


def answer_claim(message: albedo_protocol.CellClaim) -> None:
    reply: dict[str, object] = {"type": "cell_claim", "id": message["id"], "ok": True}
    # The claim first: a cell leaves CLAIMS only once FINISHED has it.
    claim = CLAIMS.get(message["cell"])
    done = claim() if claim is not None else FINISHED.get(message["cell"])
    if done is not None:
        reply["done"] = done
        resend_clips(done)
    send(reply)


async def _rebind() -> None:
    try:
        async with asyncio.timeout(FIRST_ATTACH_GRACE):
            for hook in OWNER_HOOKS:
                await hook()
            NAMESPACE.inject(WITHHELD)
    except BaseException as error:  # noqa: BLE001 -- never serve partially rebound plugins
        try:
            send({"type": "startup_error", "message": str(error)})
        finally:
            threading.Thread(target=die, daemon=True).start()
        return
    STATE.rebinding = False
    READY.set()
    send({"type": "ready", **_identity()})
    refresh_work()


def _promote(directory: str, token: str) -> bool:
    link = _link()
    assert isinstance(link, albedo_link.StdioLink)
    if not READY.is_set() or PENDING or WAITING or EXECUTING or _cells_busy():
        return False
    if WITHHELD.keys() & NAMESPACE.keys():
        return False
    if link.jobs.live() or STATE.quiescence is None or not STATE.quiescence.ready():
        return False
    detached = link.detach(directory, token, _socket_link)
    if detached is None:
        return False
    READY.clear()
    STATE.rebinding = True
    STATE.link = detached
    STATE.run_dir = directory
    _invoker.cache_clear()
    detached.watch(_cells_busy, die)
    _spawn_task(_rebind())
    return True


def reader() -> None:
    with contextlib.suppress(Exception):  # noqa: AL010 -- any link serve failure exits through die()
        link = _link()
        if isinstance(link, albedo_link.StdioLink):
            link.serve(receive, LOOP, _promote)
            link = _link()
            assert isinstance(link, albedo_link.SocketLink)
        link.serve(receive)
    die()


def _cells_busy() -> bool:
    return bool(CELL_TASKS) or not QUEUE.empty()


def _link_descriptors() -> tuple[int, ...] | set[int]:
    link = STATE.link
    return link.resources()[1] if isinstance(link, albedo_link.SocketLink) else ()


def attached() -> None:
    """Starts the plugins' attach hooks on the loop; called on the link's thread."""

    async def run(hook: Callable[[], Awaitable[None]]) -> None:
        try:
            await hook()
        except Exception:  # noqa: BLE001 -- isolate plugin attach failures
            traceback.print_exc(file=sys.stderr)

    def start() -> None:
        for hook in list(ATTACH_HOOKS):
            _spawn_task(run(hook))

    LOOP.call_soon_threadsafe(start)


def _identity() -> dict[str, object]:
    """Our pid, and our process group if we lead it: a group we do not lead
    is never the supervisor's target."""
    pid, pgid = os.getpid(), os.getpgid(0)
    leader = albedo_proc.leader_token(pid)
    return {"pid": pid, "pgid": pgid if pgid == pid else None, "leader": leader}


def hello() -> dict[str, object]:
    """What a detached kernel tells each attach about itself."""
    return {
        **_identity(),
        "hook_scope": True,
        "ready": READY.is_set(),
        "cells": len(CELL_TASKS),
        "background_cells": BACKGROUNDED.live(),
        "quiescent": STATE.last_work[1] if STATE.last_work is not None else False,
        "bloated": STATE.last_work[2] if STATE.last_work is not None else False,
    }


def _deliver_queued(message: albedo_protocol.Incoming) -> None:
    if message["type"] == "snapshot":
        if _cells_busy():
            # A namespace mid-cell is no state to carry: the owner tries again later.
            send(state_reply(message, {"error": "a cell is still running"}))
        else:
            QUEUE.put_nowait(message)
    elif message["type"] == "restore":
        QUEUE.put_nowait(message)
    elif message["type"] == "execute":
        if message["id"] in FINISHED:
            resend_clips(FINISHED[message["id"]])
            send(FINISHED[message["id"]])
        elif message["id"] not in EXECUTING:
            EXECUTING.add(message["id"])
            QUEUE.put_nowait(message)


def _deliver_introspect(message_id: str) -> None:
    send(
        {
            "type": "introspected",
            "id": message_id,
            "names": sorted(
                name
                for name in NAMESPACE
                if name.isidentifier() and not name.startswith("_")
            ),
            "handles": _invoker().handles(show),
        }
    )


def _deliver_reply(message: albedo_protocol.Reply) -> None:
    future = PENDING.pop(message["id"], None)
    if future is not None and not future.done():
        future.set_result(message["value"])


def deliver(message: albedo_protocol.Incoming) -> None:
    if message["type"] not in UNCHANGING:
        STATE.changes += 1
    if message["type"] == "interrupt":
        interrupt_queued(message)
    elif message["type"] == "reply":
        _deliver_reply(message)
    elif message["type"] == "invoke":
        _spawn_task(_invoker().serve(message))
    elif message["type"] == "introspect":
        _deliver_introspect(message["id"])
    elif message["type"] == "release":
        _invoker().release(message["handle"])
    elif message["type"] == "job_stop":
        _spawn_task(serve_job_stop(message["id"]))
    elif message["type"] == "job_list" or message["type"] == "job_read":
        _spawn_task(serve_job_view(message))
    elif message["type"] == "event":
        serve_event(message)
    else:
        _deliver_queued(message)


def interrupt_queued(message: albedo_protocol.Interrupt) -> None:
    """An interrupt the reader thread found no running cell for. Here on the
    loop, the cell it names is still queued, or has started since and waits
    at an await, where cancelling reaches it."""
    reason = message.get("reason", "cancelled")
    cell_id = message["id"]
    if _invoker().cancel(cell_id):
        return
    if cell_id in CELL_CAPTURES:
        CELL_INTERRUPTIONS[cell_id] = reason
        _ = CELL_TASKS[cell_id].cancel()
    elif cell_id in EXECUTING:
        INTERRUPTS[cell_id] = reason


class WorkError(albedo_api.HostError):
    pass


def unobserved_hook(method: str, args: dict[str, object]) -> bool:
    link = STATE.link
    if method not in ("hook.call", "hook.called") or not isinstance(
        link, albedo_link.SocketLink
    ):
        return False
    names = link.inner_hooks
    if names is None:
        return False
    call = args if method == "hook.call" else args.get("call")
    return (
        isinstance(call, dict)
        and isinstance(name := call.get("name"), str)
        and name not in names
    )


async def host(method: str, args: dict[str, object]) -> object:
    if unobserved_hook(method, args):
        return {}
    async with HOST_SLOTS:
        return await _host(method, args)


DELIVERY_BYTES = 8192
_DELIVERY_METHODS = frozenset(
    {
        "discord.send",
        "discord.dm",
        "discord.history",
        "agents.spawn",
        "agents.start",
        "agents.get",
        "agents.children",
        "agents.sessions",
    }
)


def _delivery_start(method: str) -> int | None:
    if albedo_cell_metrics.current.get() is None:
        return None
    if method in _DELIVERY_METHODS:
        return monotonic_ns()
    return None


async def _host(method: str, args: dict[str, object]) -> object:
    key = secrets.token_hex(16)
    future: asyncio.Future[albedo_protocol.HostReply] = LOOP.create_future()
    PENDING[key] = future
    try:
        started = _delivery_start(method)
        # Arguments the daemon could not read raise ValueError here.
        send({"type": "call", "id": key, "method": method, "args": args})
        answer = await future
        if started is not None:
            kernel_us = (monotonic_ns() - started) // 1000
            capture = CELL.get()
            if capture is not None:
                with contextlib.suppress(MemoryError):
                    capture.trace.delivered(
                        method, kernel_us, answer.get("delivery_v1"), ok=answer["ok"]
                    )
    finally:
        _ = PENDING.pop(key, None)
    if answer["ok"]:
        return answer["value"]
    raise WorkError(answer["code"], answer["message"])


def host_now(method: str, args: dict[str, object]) -> object:
    """A host call for a synchronous API: blocks the calling thread, the
    loop's included, until the reply. Only for calls the host answers at
    once; an interrupt still ends the wait."""
    if unobserved_hook(method, args):
        return {}
    key = secrets.token_hex(16)
    arrived = threading.Event()
    answers: list[albedo_protocol.HostReply] = []
    WAITING[key] = (arrived, answers)
    try:
        send({"type": "call", "id": key, "method": method, "args": args})
        if not arrived.wait(HOST_NOW_TIMEOUT):
            raise WorkError(
                "timeout", f"{method} had no answer within {HOST_NOW_TIMEOUT:.0f}s"
            )
    finally:
        _ = WAITING.pop(key, None)
    answer = answers[0]
    if answer["ok"]:
        return answer["value"]
    raise WorkError(answer["code"], answer["message"])


def result_images(capture: Capture) -> list[object]:
    """A result's images, each clip's bytes sent beside it where the link
    carries raw parts."""
    link = STATE.link
    ship = link.send_blob if isinstance(link, albedo_link.SocketLink) else None
    with albedo_trace.undiffed():
        return capture.encoded_images(ship)


def resend_clips(done: CellResult) -> None:
    """Send again the parts of the clips a kept result names, which the
    owner may have lost since they first went out."""
    link = STATE.link
    if not isinstance(link, albedo_link.SocketLink):
        return
    for image in done["images"]:
        if isinstance(image, dict) and isinstance(digest := image.get("clip"), str):
            link.resend_blob(done["id"], digest)


def attach_media(data: bytes, fps: float | None = None) -> str:
    """Attach a picture's or clip's bytes, a video sampled at `fps` frames a
    second when given, to the running cell; plugins reach this as
    api.attach_media."""
    return _image_capture().attach(bytes(data), fps)


def require_images() -> None:
    """Raise before costly work when the running cell cannot return images."""
    _image_capture().accept_images()


def _image_capture() -> Capture:
    capture = CELL.get()
    # Spawned tasks inherit context even after their creating cell finishes.
    if capture is None or capture.kind != "cell" or capture.id not in ACTIVE_CAPTURES:
        raise RuntimeError(
            "images attach to a running cell; "
            "background work has no result to carry them"
        )
    return capture


def active_media_cell() -> str:
    return _image_capture().id


def attach_host_media(
    cell_id: str, media: albedo_api.HostMedia, fps: float | None
) -> str:
    capture = _image_capture()
    if capture.id != cell_id:
        raise RuntimeError("this attachment belongs to a different cell")
    return capture.attach_host(media, fps)


def show_media(
    source: bytes | bytearray | memoryview | str | os.PathLike[str],
    *sources: bytes | bytearray | memoryview | str | os.PathLike[str],
    fps: float | None = None,
) -> albedo_api.Text:
    """Show images and audio or video clips, as bytes or paths, several at
    once, after the cell finishes.

    Images are PNG, JPEG or WebP, 5 MiB together. The daemon fits them to
    the model's edge limit on send. A clip is a whole WAV, MP3, AAC, FLAC,
    Ogg, MP4 or WebM file of a type the model reads, up to 20 MiB, and a
    cell's clips 40 MiB together. At
    most 4 attachments per cell; overflow is saved to paths named in the
    result. A single image over 5 MiB or clip over 20 MiB raises.

    fps asks the model to sample the videos of this call at that many frames
    a second, above 0 and within what the model takes; it raises for a model
    that takes none, or when any item is not a video.
    """
    return albedo_cell_tools.show_media_on(_image_capture(), (source, *sources), fps)


show_image = show_media


def display(
    content: str,
    title: str = "",
    description: str = "",
) -> albedo_api.Text:
    """Display text, code, or a diff directly to the user in the transcript,
    with an optional title and description, instead of repeating it in your
    reply."""
    capture = CELL.get()
    return albedo_cell_tools.display_on(
        capture,
        active=capture is not None and capture.id in ACTIVE_CAPTURES,
        content=content,
        title=title,
        description=description,
    )


async def end_turn(reason: str = "", *, force: bool = False) -> None:  # noqa: ARG001  # kept for compatibility; not sent anywhere
    """End the turn that ran this cell, without user-facing output. It takes
    effect after the current step, once the step's other tool calls finish, and
    steering that arrives before then cancels it, so the turn goes on. The turn
    also goes on when another cell of the same step printed, attached media or
    failed, so that result is read first. Raises if that turn has already
    ended, as it may have for a backgrounded cell, and leaves a later turn
    alone. Refuses if the current cell has stdout/stderr output or attached
    media, unless `force=True`. `reason` is not sent anywhere."""
    await albedo_cell_tools.end_turn_call(
        host=host,
        drain_final=lambda: drain(final=True),
        capture=CELL.get(),
        force=force,
    )


async def no_reply(reason: str = "", *, force: bool = False) -> None:
    """Backwards-compatible alias for `end_turn`."""
    await end_turn(reason, force=force)


# Named module functions, not partials: bindings hold them, so a saved alias
# such as `read = output.read` pickles them by name and restores against the
# live tables.
def retained(id: str) -> Capture:
    return albedo_cell_tools.retained(ARCHIVES, id)


def watch_output(id: str, notify: Callable[[], None]) -> None:
    albedo_cell_tools.watch_output(READ_WATCHERS, id, notify)


def _notify_output_read(id: str) -> None:
    albedo_cell_tools.notify_output_read(READ_WATCHERS, id)


def drain(*, final: bool = False) -> bool:
    return albedo_cell_tools.drain_native(
        lock=NATIVE_LOCK,
        native_fd=STATE.native_fd,
        decoder=DECODER,
        sinks=NATIVE_SINKS,
        native=STATE.native,
        final=final,
    )


def signal_if_active(capture: Capture) -> None:
    if capture is STATE.interrupt_capture and capture.id in ACTIVE_CAPTURES:
        os.kill(os.getpid(), signal.SIGINT)


def _finish_namespace_write(frame: FrameType) -> None:
    ns = frame.f_locals.get("self")
    key = frame.f_locals.get("key")
    if (
        isinstance(ns, Namespace)
        and isinstance(key, str)
        and not ns.is_protected(key)
        and "value" in frame.f_locals
    ):
        dict.update(ns, {key: frame.f_locals["value"]})


def _defer_namespace_interrupt(frame: FrameType | None, capture: Capture) -> bool:
    cur = frame
    while cur is not None:
        if cur.f_code is Namespace.__delitem__.__code__ and cur.f_back:
            # DELETE_NAME turns exceptions here into NameError. Deliver
            # SIGINT outside the delete. A Python trace hook can stall
            # on 3.11 while a blocked worker has a pending exception.
            albedo_alarms.deadlines.after(0.001, lambda: signal_if_active(capture))
            return True
        if cur.f_code is Namespace.__setitem__.__code__:
            _finish_namespace_write(cur)
            return False
        cur = cur.f_back
    return False


def interrupt(_signal: int, _frame: FrameType | None) -> None:
    with contextlib.suppress(RuntimeError):  # no running loop: not a bounded task
        if asyncio.current_task() in EXPIRED_TASKS:
            raise KeyboardInterrupt
    # A job's supervising task inherits the cell's context; the interrupt is
    # for the cell, which the queued cancellation reaches either way.
    if albedo_proc.SUPERVISING.get():
        return
    capture = CELL.get()
    # Only while its code runs: a SIGINT that lands after evaluate returns
    # would escape execute_cell's cleanup and end the kernel.
    if (
        capture is None
        or capture is not STATE.interrupt_capture
        or capture.id not in ACTIVE_CAPTURES
    ):
        return
    task = asyncio.current_task()
    # The queued cancellation already reached this cell. A delayed SIGINT
    # must not interrupt its cleanup, including the still-running job note.
    if task is None or task.cancelling():
        return
    if _defer_namespace_interrupt(_frame, capture):
        return
    raise KeyboardInterrupt


async def bounded[T](call: Callable[[], Awaitable[T]], timeout: float) -> T:
    """`await call()`, ended with TimeoutError after `timeout` seconds even
    while it holds the loop. The deadline fires on the alarm thread that ends
    cells: an awaiting call is cancelled, and synchronous code is interrupted
    with SIGINT the way a cell's is, raised only in this task."""
    me = asyncio.current_task()
    assert me is not None

    def expire() -> None:
        if not me.done():
            EXPIRED_TASKS.add(me)
            os.kill(os.getpid(), signal.SIGINT)

            def cancel_if_expired() -> None:
                if me in EXPIRED_TASKS and not me.done():
                    me.cancel()

            _ = LOOP.call_soon_threadsafe(cancel_if_expired)

    alarm = albedo_alarms.deadlines.after(timeout, expire)
    expired = False

    def finish_alarm() -> bool:
        alarm.cancel()
        was_expired = me in EXPIRED_TASKS
        EXPIRED_TASKS.discard(me)
        return was_expired

    try:
        try:
            return await call()
        finally:
            expired = finish_alarm()
    except KeyboardInterrupt, asyncio.CancelledError:
        # The outer handler also covers a SIGINT landing in the finally above.
        if expired or me in EXPIRED_TASKS:
            EXPIRED_TASKS.discard(me)
            if me.cancelling():
                _ = me.uncancel()
            raise TimeoutError(f"timed out after {timeout:g} s") from None
        raise


def compile_cell(
    source: str, filename: str
) -> tuple[CodeType, CodeType | None, ast.Module]:
    return albedo_cell_compile.compile_cell(
        source, filename, NAMESPACE.protected_names()
    )


def capture_definitions(
    source: str, tree: ast.Module, upto_line: int | None = None
) -> None:
    albedo_cell_compile.capture_definitions(
        source, tree, DEFINITIONS, DEFINITION_ALIASES, upto_line
    )


async def _run_compiled_cell(
    prefix: CodeType,
    suffix: CodeType | None,
    *,
    cell_id: str,
    durable: bool,
    on_started: Callable[[], None] | None,
) -> object:
    if durable:
        _ = await host("cells.started", {"id": cell_id})
    if on_started is not None:
        on_started()
    with NAMESPACE.running_cell(prefix, suffix):
        ran: object = eval(prefix, NAMESPACE)  # noqa: S307  # executes compiled kernel cell bytecode
        if inspect.isawaitable(ran):
            _ = await ran
        if suffix is None:
            return None
        value: object = eval(suffix, NAMESPACE)  # noqa: S307  # executes compiled kernel cell bytecode
        if inspect.isawaitable(value) and not isinstance(value, tuple(HANDLES)):
            value = await value
        NAMESPACE["_"] = value
        return value


async def evaluate(
    source: str,
    cell_id: str,
    *,
    durable: bool = False,
    on_started: Callable[[], None] | None = None,
    observation: albedo_cell_metrics.Observation | None = None,
) -> object:
    ACTIVE_CAPTURES.add(cell_id)
    prefix: CodeType | None = None
    tree: ast.Module | None = None
    try:
        prefix, suffix, tree = compile_cell(source, "<albedo:" + cell_id + ">")
        albedo_cell_metrics.compiled(observation)
        remember_source(source, "<albedo:" + cell_id + ">")
        value = await _run_compiled_cell(
            prefix,
            suffix,
            cell_id=cell_id,
            durable=durable,
            on_started=on_started,
        )
        capture_definitions(source, tree)
    except BaseException as error:
        filename = "<albedo:" + cell_id + ">"
        line = next(
            (
                lineno
                for frame, lineno in traceback.walk_tb(error.__traceback__)
                if frame.f_code.co_filename == filename
            ),
            None,
        )
        if tree is not None and line is not None:
            capture_definitions(source, tree, line)
        if prefix is None:
            error.__dict__["_albedo_unstarted"] = True
        if "_albedo_cell_id" not in error.__dict__:
            error.__dict__["_albedo_cell_id"] = cell_id
        raise
    else:
        return value
    finally:
        NAMESPACE.reconcile()
        ACTIVE_CAPTURES.discard(cell_id)


def swap_sink(capture: Capture | None) -> Capture | None:
    task = asyncio.current_task()
    assert task is not None
    with NATIVE_LOCK:
        _ = drain(final=True)
        previous = NATIVE_SINKS.pop(task, None)
        if capture is not None:
            NATIVE_SINKS[task] = capture
        return previous


def current_cell() -> str | None:
    capture = CELL.get()
    return capture.id if capture is not None else None


def cell_ended() -> bool:
    """Whether this task outlived the cell that started it."""
    cell_id = current_cell()
    return cell_id is not None and cell_id not in ACTIVE_CAPTURES


def background_capture(id: str) -> Capture:
    """A retained channel for a plugin's background work, addressable through
    `output`."""
    capture = Capture(id, "job")
    remember(capture)
    return capture


def remember(capture: Capture) -> None:
    """Keep the newest captures of each kind, so a flood of jobs never evicts
    cell output."""
    ARCHIVES[capture.id] = capture
    ARCHIVES.move_to_end(capture.id)
    counts = collections.Counter(held.kind for held in ARCHIVES.values())
    for key, held in list(ARCHIVES.items()):
        if counts[held.kind] > LIMITS[held.kind] and key not in EXECUTING:
            forget_output(key)
            counts[held.kind] -= 1


def _set_native_capture(capture: Capture) -> None:
    with NATIVE_LOCK:
        STATE.native = capture
        remember(capture)


def save_kernel(path: str) -> dict[str, object]:
    return albedo_cell_jobs.save_kernel(
        path,
        archives=ARCHIVES,
        state_hooks=STATE_HOOKS,
        backgrounded=BACKGROUNDED,
    )


def restore_kernel(saved: object) -> list[str]:
    return albedo_cell_jobs.restore_kernel(
        saved,
        archives=ARCHIVES,
        state_hooks=STATE_HOOKS,
        backgrounded=BACKGROUNDED,
        remember=remember,
        set_native=_set_native_capture,
    )


def snapshot(path: str) -> dict[str, object]:
    """Save the namespace to `path`, unless nothing changed since the last save
    there: an idle kernel kept for names it cannot save writes nothing."""
    if (
        STATE.saved is not None
        and STATE.saved.path == path
        and STATE.saved.changes == STATE.changes
        and albedo_cell_jobs.file_id(path) == STATE.saved.identity
    ):
        return STATE.saved.report
    changes = STATE.changes
    kernel = save_kernel(path)
    state = albedo_state.save_state(
        path, NAMESPACE, DEFINITIONS, INJECTED, kernel, log=record_death
    )
    state["output_lost"] = kernel["lost"]
    written = albedo_cell_jobs.file_id(path)
    STATE.saved = (
        None
        if "error" in state or written is None
        else SavedSnapshot(path, changes, written, state)
    )
    return state


MEMORY_GUARD = albedo_cell_memory.MemoryGuard(
    get_loop=lambda: LOOP,
    cell_starts=CELL_STARTS,
    cell_captures=CELL_CAPTURES,
    cell_interruptions=CELL_INTERRUPTIONS,
    interrupt_cell=lambda cell_id: receive(
        {"type": "interrupt", "id": cell_id, "reason": "memory"}
    ),
    link_descriptors=_link_descriptors,
    host=host,
    snapshot=snapshot,
)


def state_reply(
    message: albedo_protocol.State, state: dict[str, object] | None = None
) -> dict[str, object]:
    if state is None:
        path = message["path"]
        state = (
            snapshot(path)
            if message["type"] == "snapshot"
            else albedo_state.load_state(
                path,
                NAMESPACE,
                DEFINITIONS,
                restore_kernel,
                archive=message.get("originals"),
                log=record_death,
            )
        )
        if message["type"] != "snapshot":
            albedo_cell_compile.reindex_definitions(DEFINITIONS, DEFINITION_ALIASES)
        if "lazy" in state and "error" not in state:
            identity = albedo_cell_jobs.file_id(path)
            if identity is not None:
                report = dict(state)
                report["saved"] = report.pop("restored", [])
                STATE.saved = SavedSnapshot(path, STATE.changes, identity, report)
    return {
        "type": "done",
        "id": message["id"],
        "status": "error" if "error" in state else "ok",
        "output": "",
        "value": "",
        "truncated": False,
        "state": state,
    }


def cancel_cell(id: str, *, quiet: bool = False) -> bool:
    task = CELL_TASKS.get(id)
    if task is None or task.done():
        cell_read(id)
        return False
    READ_CELLS.add(id)
    CELL_INTERRUPTIONS[id] = "cancelled"
    if not quiet:
        running = [*named(id) for named in CELL_JOBS]
        if running:
            listed = "; ".join(f"{job} ({command[:200]})" for job, command in running)
            print(
                f"[cell {id} started jobs that the cancel leaves running, each "
                f"waking the session when it ends: {listed}. stop one through its "
                "handle (await job.stop()), or a local one with await jobs[id].stop()]"
            )
    if task is asyncio.current_task():
        # task.cancel() would land only once the cell returns, ending the
        # task cancelled instead of interrupted, and serve() with it.
        raise asyncio.CancelledError
    return task.cancel()


async def serve_job_stop(job_id: str) -> None:
    """Stop a background job or backgrounded cell on behalf of the port owner."""
    if BACKGROUNDED.knows(job_id):
        ok = cancel_cell(job_id, quiet=True)
        err = {} if ok else {"error": "cell already finished"}
        send({"type": "job_stop", "id": job_id, "ok": ok, **err})
        return
    answer: dict[str, object] = {
        "type": "job_stop",
        "id": job_id,
        "ok": False,
        "error": "job not found",
        "code": "not_found",
    }
    for handler in reversed(STOP_HANDLERS):
        try:
            res = await handler(job_id)
            if res is not None:
                answer = {"type": "job_stop", "id": job_id, **res}
                break
        except Exception as error:  # noqa: BLE001 -- translate stop handler failure into job_stop error reply
            answer = {
                "type": "job_stop",
                "id": job_id,
                "ok": False,
                "error": str(error).lower() or "could not stop job",
            }
            break
    send(answer)


async def serve_job_view(
    message: albedo_protocol.JobList | albedo_protocol.JobRead,
) -> None:
    answer = await albedo_cell_jobs.collect_job_view(
        message, backgrounded=BACKGROUNDED, job_views=JOB_VIEWS
    )
    send({**answer, "type": message["type"], "id": message["id"]})


def serve_event(message: albedo_protocol.Event) -> None:
    """Run every handler a plugin registered for one daemon event, each in its
    own task: a handler that fails or hangs never holds up another, and the
    daemon gets no answer at all, since a handler reports back by host route."""
    for handler in list(EVENT_HANDLERS.get(message["name"], ())):
        _spawn_task(serve_event_handler(handler, message))


async def serve_event_handler(
    handler: albedo_api.EventHandler,
    message: albedo_protocol.Event,
) -> None:
    """One event handler; its failure is logged here, off the loop and off the
    other handlers, which keeps an event frame's mistake from ending a cell."""
    try:
        await handler(message)
    except Exception as error:  # noqa: BLE001 -- isolate event handler failure from loop and other handlers
        name = getattr(handler, "__qualname__", repr(handler))
        print(
            f"[event {message.get('name')!r} handler {name} failed: "
            f"{type(error).__name__}: {error}]",
            file=sys.stderr,
        )


def deliver_trace(capture: Capture, source: str | None = None) -> None:
    payload = capture.finish_trace()
    if source is not None:
        payload["calls"] = albedo_cell_compile.called_bindings(source, INJECTED)
    frame: dict[str, object] = {"type": "trace", "id": capture.id, "trace": payload}
    # Older drivers persist `trace` verbatim but ignore unknown siblings.
    if report := capture.trace.delivery_report():
        encoded = albedo_link.encode(report)
        if len(encoded) <= DELIVERY_BYTES:
            frame["delivery_json_v1"] = encoded.decode()
    send(frame)
    capture.release_trace()


def cell_read(id: str) -> None:
    task = CELL_TASKS.get(id)
    if id in BACKGROUND_RESULTS or (task is not None and task.done()):
        READ_CELLS.add(id)
    BACKGROUND_RESULTS.pop(id, None)
    if id in NOTICED:
        NOTICED.discard(id)
        CELL_NOTICES.poke()


async def announce_cells() -> None:
    await albedo_cell_jobs.announce_cells(
        background_results=BACKGROUND_RESULTS,
        archives=ARCHIVES,
        noticed=NOTICED,
        cell_notices=CELL_NOTICES,
        host=host,
    )


def _record_cell_error(
    error: BaseException,
    capture: Capture,
    code: str,
    tail: contextlib.ExitStack,
) -> str:
    raw_failed = getattr(error, "_albedo_cell_id", capture.id)
    failed = raw_failed if isinstance(raw_failed, str) else capture.id
    if isinstance(error, MemoryError):
        # The kernel must still be able to report: room above the limit
        # until the result is built.
        _ = tail.enter_context(albedo_memory.headroom())
    capture.write(cell_traceback(error))
    if getattr(error, "_albedo_unstarted", False):
        reason = degenerate_reason(code)
        if reason is not None:
            capture.write(
                "\n[albedo: this cell failed to compile before any code ran, "
                "so no files or variables were changed. The cell source "
                f"contains corrupted output ({reason}). "
                "Do not repair this cell in place or patch string literals "
                "with regexes inside the cell; write a new, short cell "
                "(<40 lines) and verify the result.]\n"
            )
    return failed


def _bookkeep_after_cell(capture: Capture, code: str, *, stuck: bool) -> None:
    try:
        moved = albedo_spill.relieve(NAMESPACE, INJECTED)
    except BaseException as error:  # noqa: BLE001 -- spill relief failure must not lose cell output
        moved = f"[large values were not moved to disk: {fault_description(error)}]\n"
    if moved:
        capture.write("\n" + moved)
    elif CELL_INTERRUPTIONS.get(capture.id) != "memory":
        # The cap's own note, or the move's, already says where memory stands.
        with contextlib.suppress(BaseException):  # noqa: AL010 -- near-cap memory note is best effort
            began_at = CELL_STARTS.get(capture.id, (0, 0.0))[0]
            near = albedo_spill.near_cap(NAMESPACE, INJECTED, began_at)
            if near:
                capture.write("\n" + near)
    MEMORY_GUARD.record_stuck(capture.id, stuck=stuck)
    try:
        deliver_trace(capture, code)
    except BaseException as error:  # noqa: BLE001 -- trace delivery failure must not abort cell finalization
        capture.write(
            f"\n[file-change trace not delivered: {fault_description(error)}]\n"
        )


async def execute_cell(
    message: albedo_protocol.Execute,
    capture: Capture,
    on_started: Callable[[], None] | None = None,
) -> CellResult:
    observation = (
        albedo_cell_metrics.Observation()
        if message.get("cell_metrics_v1") is True
        else None
    )
    token = CELL.set(capture)
    observed = albedo_cell_metrics.current.set(observation)
    status, value, failed = "ok", "", None
    stuck = False
    tail = contextlib.ExitStack()
    began = LOOP.time()
    _ = swap_sink(capture)
    try:
        if CELL_INTERRUPTIONS.get(capture.id):
            raise asyncio.CancelledError
        result = await evaluate(
            message["code"],
            capture.id,
            durable=message.get("durable", False),
            observation=observation,
            on_started=on_started,
        )
        if result is not None:
            value = show(result)
    except KeyboardInterrupt, asyncio.CancelledError, albedo_memory.CellMemoryCap:
        status = "interrupted"
        reason = CELL_INTERRUPTIONS.get(capture.id, "")
        report = albedo_cell_metrics.finish(observation, status, reason)
        if reason == "deadline":
            capture.write("\n[cell deadline exceeded; execution interrupted]\n")
        elif reason == "memory":
            stuck = await MEMORY_GUARD.on_memory_interrupt(capture)
    except BaseException as error:  # noqa: BLE001 -- record any user cell failure as cell error outcome
        status = "error"
        failed = _record_cell_error(error, capture, message["code"], tail)
        report = albedo_cell_metrics.finish(observation, status)
    else:
        report = albedo_cell_metrics.finish(observation, status)
    finally:
        _ = swap_sink(None)
        albedo_cell_metrics.current.reset(observed)
        CELL.reset(token)
    try:
        # The cell's code has finished; what follows is optional bookkeeping, and
        # its failure (even an interrupt arriving now) must not replace the
        # cell's status or end the kernel.
        _bookkeep_after_cell(capture, message["code"], stuck=stuck)
        # A notice this cell made old news is withdrawn before its result goes.
        await albedo_notices.settle()
        done: CellResult = {
            "type": "done",
            "id": capture.id,
            "status": status,
            "duration": round(LOOP.time() - began, 3),
            "output": capture.preview(status) + capture.spill_note(),
            "value": value,
            "truncated": capture.seen > CELL_PREVIEW,
            "images": result_images(capture),
            "failed": failed,
            **report,
        }
        tail.close()
    except BaseException as error:  # noqa: BLE001 -- fall back to failed_outcome if result assembly fails
        return failed_outcome(capture, error)
    else:
        return done


def _append_background_notes(cell_id: str, done: CellResult, capture: Capture) -> None:
    if done["value"]:
        capture.write("\n[result]\n" + str(done["value"]) + "\n")
        reread_output(done, capture)
    if MEMORY_GUARD.note_background_held(cell_id, capture):
        reread_output(done, capture)


def _note_formatting_failed(done: CellResult, error: BaseException) -> None:
    note = "\n[background result formatting failed: " + fault_description(error)
    done["output"] = str(done.get("output", "")) + (note + "]\n")


async def finish_background(
    message: albedo_protocol.Execute, task: asyncio.Task[CellResult]
) -> None:
    _ = await asyncio.wait({task})
    capture = ARCHIVES[message["id"]]
    done = cell_outcome(task, capture)
    try:
        _append_background_notes(message["id"], done, capture)
    except BaseException as error:  # noqa: BLE001 -- keep background result if note formatting fails
        _note_formatting_failed(done, error)
    # Commit before the wake, so cells.info/read see the terminal outcome.
    journaled = True
    if message.get("durable", False):
        failure = await journal_result(message["id"], done)
        if failure is not None:
            journaled = False
            warning = (
                f"\n[cell result could not be journaled: {failure}. Its durable "
                "outcome is unconfirmed; this result lives only in this kernel, "
                "so a kernel restart may lose it]\n"
            )
            try:
                capture.write(warning)
                reread_output(done, capture)
            except BaseException as error:  # noqa: BLE001 -- keep background result if warning append fails
                _note_formatting_failed(done, error)
            if warning not in str(done["output"]):
                done["output"] = str(done["output"]) + warning
    else:
        send(done)
    retain_cell_result(message["id"], done)
    if message["id"] in READ_CELLS:
        READ_CELLS.discard(message["id"])
        return
    BACKGROUND_RESULTS[message["id"]] = {
        **done,
        "summary": first_line(message["code"]),
        "journaled": journaled,
    }
    if STATE.cell_announcer is None or STATE.cell_announcer.done():
        STATE.cell_announcer = LOOP.create_task(announce_cells())


async def journal_result(id: str, done: CellResult) -> str | None:
    """Record a durable cell's result through `cells.finish`: None once the
    journal holds an outcome for the cell, this one or one recorded earlier,
    else why it does not. A call the daemon restarted under may or may not
    have committed, so it is sent once more, which commits or finds it did."""
    retried = False
    while True:
        try:
            _ = await host("cells.finish", {"id": id, "outcome": done})
        except WorkError as error:
            if error.code == "finished":
                return None
            if error.code != "unknown" or retried:
                return str(error)
            retried = True
            resend_clips(done)
        except Exception as error:  # noqa: BLE001 -- return host RPC error text when journaling fails
            return str(error)
        else:
            return None


def reread_output(done: CellResult, capture: Capture) -> None:
    """Refresh a finished result's output after more was written to its capture."""
    done["output"] = capture.preview(str(done["status"])) + capture.spill_note()
    done["truncated"] = capture.seen > CELL_PREVIEW


def own_resources() -> tuple[set[threading.Thread], set[int]]:
    """Threads and descriptors that are the kernel's own, not work it holds."""
    threads: set[threading.Thread] = set()
    descriptors: set[int] = set()
    link = STATE.link
    if isinstance(link, albedo_link.SocketLink):
        threads, descriptors = link.resources()
    threads |= albedo_quiescence.idle_pool_threads(LOOP)
    # A snapshot stays open while values in it are unread.
    return threads, descriptors | NAMESPACE.descriptors()


def publish_work() -> None:
    quiet = STATE.quiescence is not None and STATE.quiescence.ready()
    bg_cells = BACKGROUNDED.live()
    bg_key = tuple(
        (
            str(e["id"]),
            str(e["command"]),
            albedo_cell_jobs.int_field(e, "started_at"),
        )
        for e in bg_cells
    )
    observation = (len(CELL_TASKS), quiet, albedo_memory.bloated(), bg_key)
    if observation != STATE.last_work:
        STATE.last_work = observation
        send(
            {
                "type": "cells",
                "live": observation[0],
                "background_cells": bg_cells,
                "quiescent": quiet,
                "bloated": observation[2],
            }
        )


def refresh_work() -> None:
    publish_work()
    LOOP.call_later(1.0, refresh_work)


def cell_outcome(task: asyncio.Task[CellResult], capture: Capture) -> CellResult:
    """The finished cell task's done frame. A task that raised anyway still
    ends its cell, as an error naming the fault, so the cell's bookkeeping
    clears and the kernel goes on serving."""
    try:
        return task.result()
    except BaseException as error:  # noqa: BLE001 -- convert unexpected cell task exception into failed_outcome
        return failed_outcome(capture, error)


def failed_outcome(capture: Capture, error: BaseException) -> CellResult:
    started = CELL_STARTS.get(capture.id)
    return {
        "type": "done",
        "id": capture.id,
        "status": "error",
        "duration": round(time.monotonic() - started[1], 3) if started else 0.0,
        "output": (
            f"[the kernel could not finish cell {capture.id}: "
            f"{fault_description(error)}; "
            f"output.read({capture.id!r}) reads what it printed]\n"
        ),
        "value": "",
        "truncated": False,
        "images": [],
        "failed": capture.id,
    }


def _trim_finished_images() -> None:
    budget = FINISHED_IMAGE_BYTES
    for result in reversed(FINISHED.values()):
        images = result["images"]
        budget -= sum(len(image) for image in images if isinstance(image, str))
        if budget < 0 and images:
            result["images"] = []
            result["output"] = (
                f"{result['output']}\n"
                f"[{len(images)} image(s) not kept for a replayed result]"
            )


def retain_cell_result(id: str, done: CellResult) -> None:
    FINISHED[id] = done
    _ = CLAIMS.pop(id, None)
    while len(FINISHED) > FINISHED_LIMIT:
        old, _ = FINISHED.popitem(last=False)
        BACKGROUND_RESULTS.pop(old, None)
        READ_CELLS.discard(old)
    _trim_finished_images()
    EXECUTING.discard(id)
    CELL_TASKS.pop(id, None)
    CELL_CAPTURES.pop(id, None)
    CELL_STARTS.pop(id, None)
    interruption = CELL_INTERRUPTIONS.pop(id, "")
    capture = ARCHIVES.get(id)
    if capture is not None:
        capture.finish()
        capture.clear_images()
        remember(capture)
    BACKGROUNDED.exited(id, done, timed_out=interruption == "deadline")
    publish_work()


class CellTimers:
    """A running cell's deadline, and its move to the background: past
    BACKGROUND_SECONDS, or when a daemon that lost its call claims it."""

    def __init__(
        self,
        capture: Capture,
        code: str,
        task: asyncio.Task[CellResult],
        timeout_ms: int,
    ) -> None:
        self.capture, self.code, self.task = capture, code, task
        self.began, self.started_wall = time.monotonic(), int(time.time() * 1000)
        self.detached = threading.Event()
        self.settled = threading.Event()
        self.lock = threading.Lock()
        self.released: asyncio.Future[None] = LOOP.create_future()
        CLAIMS[capture.id] = self.claim
        # Alarms also fire while synchronous cell code occupies the asyncio loop.
        self.alarm = albedo_alarms.Alarm(self.background)
        deadline = albedo_alarms.deadlines.after(
            timeout_ms / 1000,
            lambda: receive(
                {"type": "interrupt", "id": capture.id, "reason": "deadline"}
            ),
        )
        task.add_done_callback(lambda _: deadline.cancel())

    def _detach(self) -> None:
        self.detached.set()
        BACKGROUNDED.record(self.capture, self.code, self.started_wall)

    def _release(self) -> None:
        LOOP.call_soon_threadsafe(publish_work)
        LOOP.call_soon_threadsafe(self.released.set_result, None)

    def background(self) -> None:
        with self.lock:
            if self.settled.is_set() or self.task.done() or self.detached.is_set():
                return
            self._detach()
            send(background_reply(self.capture))
        self._release()

    def claim(self) -> CellResult:
        """The cell's done frame for a daemon that lost its call; one still
        running goes on in the background, as if past BACKGROUND_SECONDS."""
        ran = time.monotonic() - self.began
        with self.lock:
            if self.detached.is_set():
                return background_reply(self.capture, ran)
            if self.settled.is_set() or self.task.done():
                return cell_outcome(self.task, self.capture)
            self._detach()
        self._release()
        return background_reply(self.capture, ran)

    def arm(self) -> None:
        with self.lock:
            if not self.settled.is_set() and not self.task.done():
                _ = albedo_alarms.backgrounds.arm(self.alarm, BACKGROUND_SECONDS)

    def settle(self) -> bool:
        """Ends the background timer's race with the result: whether the
        cell went to the background first."""
        with self.lock:
            self.settled.set()
            self.alarm.cancel()
            return self.detached.is_set()


def _cell_limit_reply(cell_id: str) -> CellResult:
    return {
        "type": "done",
        "id": cell_id,
        "status": "error",
        "duration": 0,
        "output": (
            "16 cells are still running; cancel an unused cell with "
            "await cells.cancel(id), or end your turn and wait for "
            "completion."
        ),
        "value": "",
        "truncated": False,
        "images": [],
    }


async def _finish_foreground_cell(
    capture: Capture, task: asyncio.Task[CellResult]
) -> None:
    done = cell_outcome(task, capture)
    if await MEMORY_GUARD.prepare_restart(capture):
        reread_output(done, capture)
        done["restart"] = True
    retain_cell_result(capture.id, done)
    READ_CELLS.discard(capture.id)
    send(done)


async def _serve_execute(message: albedo_protocol.Execute) -> None:
    capture = Capture(
        message["id"],
        turn=message.get("turn"),
        text_only=message.get("text_only", False),
        media=tuple(message.get("media", [])),
        max_fps=message.get("max_fps"),
        clip_room=message.get("clip_room"),
        max_clip_bytes=message.get("max_clip_bytes", MAX_CLIP_BYTES),
        snapshots=message.get("snapshots", False),
    )
    remember(capture)
    interrupted = INTERRUPTS.pop(capture.id, None)
    if len(CELL_TASKS) >= LIMITS["cell"]:
        done = _cell_limit_reply(capture.id)
        retain_cell_result(capture.id, done)
        send(done)
        return
    timers: CellTimers | None = None

    def arm() -> None:
        if timers is not None:
            timers.arm()

    CELL_INTERRUPTIONS[capture.id] = interrupted or ""
    task = LOOP.create_task(execute_cell(message, capture, arm))
    CELL_TASKS[capture.id] = task
    CELL_CAPTURES[capture.id] = capture
    CELL_STARTS[capture.id] = (albedo_memory.footprint() or 0, time.monotonic())
    publish_work()
    timeout_ms = message.get("timeout_ms", 300_000)
    timers = CellTimers(capture, message["code"], task, timeout_ms)
    _ = await asyncio.wait({task, timers.released}, return_when=asyncio.FIRST_COMPLETED)
    if timers.settle():
        watch_output(capture.id, lambda id=capture.id: cell_read(id))
        _spawn_task(finish_background(message, task))
    else:
        await _finish_foreground_cell(capture, task)


async def serve() -> None:
    while True:
        message = await QUEUE.get()
        if message["type"] != "execute":
            send(state_reply(message))
            continue
        await _serve_execute(message)


def background_reply(capture: Capture, ran: float = BACKGROUND_SECONDS) -> CellResult:
    return {
        "type": "done",
        "id": capture.id,
        "status": "backgrounded",
        "duration": round(ran, 3),
        "output": capture.preview("ok")
        + capture.spill_note()
        + (
            f"\n[cell {capture.id} is still running in the background. "
            "the session will wake automatically when it finishes; give the user a "
            "short status report and end your turn instead of polling or sleeping, "
            "or do other work without changing variables this cell uses.]\n"
        ),
        "value": "",
        "truncated": capture.seen > CELL_PREVIEW,
        # The daemon reads these receipts when the cell finishes, not when it
        # backgrounds.
        "images": [
            image
            for image in result_images(capture)
            if not (isinstance(image, dict) and "host_media" in image)
        ],
    }


def flush(timeout: float) -> None:
    """Give the owner a moment to attach and take what we sent, before a
    detached kernel that failed to start leaves."""
    link = STATE.link
    if isinstance(link, albedo_link.SocketLink):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline and (
            not link.attached() or link.outbox.entries
        ):
            time.sleep(0.02)


def open_link(argv: list[str]) -> list[str]:
    STATE.link, modules = albedo_link.open_link(argv, _socket_link)
    STATE.run_dir = STATE.link.run_dir
    return modules


def _socket_link(directory: str, token: str) -> albedo_link.SocketLink:
    return albedo_link.SocketLink(
        directory,
        token,
        hello,
        bundle=albedo_bundle.digest(),
        grace=FIRST_ATTACH_GRACE,
        attached=attached,
    )


class CellMain(ModuleType):
    """`sys.modules['__main__']` over the cell namespace, so `import __main__`
    and `pickle` resolve cell definitions instead of the harness module."""

    @property
    @override
    def __dict__(self) -> dict[str, object]:  # type: ignore[override]
        return NAMESPACE

    @override
    def __getattr__(self, name: str) -> object:
        try:
            return NAMESPACE[name]
        except KeyError:
            raise AttributeError(
                f"module '__main__' has no attribute {name!r}"
            ) from None

    @override
    def __setattr__(self, name: str, value: object) -> None:
        NAMESPACE[name] = value

    @override
    def __delattr__(self, name: str) -> None:
        try:
            del NAMESPACE[name]
        except KeyError:
            raise AttributeError(
                f"module '__main__' has no attribute {name!r}"
            ) from None

    @override
    def __dir__(self) -> list[str]:
        return sorted(NAMESPACE)


def _configure_runtime() -> None:
    # Beside the run directories: $ALBEDO_HOME/output, ~/.albedo-remote/output.
    # A shared /tmp directory another user created would refuse every spill.
    albedo_capture.prune_spills(
        str(pathlib.Path(STATE.run_dir).parent.parent / "output")
        if STATE.run_dir is not None
        else str(pathlib.Path.home() / ".albedo-remote" / "output")
        if os.environ.get("ALBEDO_REMOTE_TARGET")
        else str(pathlib.Path(tempfile.gettempdir()) / "albedo-output")
    )
    null_fd = os.open(os.devnull, os.O_RDONLY)
    try:
        _ = os.dup2(null_fd, 0)
    finally:
        if null_fd != 0:
            os.close(null_fd)
    read_fd, write_fd = os.pipe()
    _ = os.dup2(write_fd, 1)
    _ = os.dup2(write_fd, 2)
    os.close(write_fd)
    os.set_blocking(read_fd, False)
    STATE.native_fd = read_fd
    remember(STATE.native)
    sys.stdin = io.TextIOWrapper(io.FileIO(0, closefd=False))
    sys.stdout = sys.stderr = Stream(
        lock=NATIVE_LOCK,
        drain_fn=drain,
        current_target=lambda: CELL.get() or STATE.native,
    )
    native = albedo_cell_tools.native_output
    threading.Thread(target=native, args=(read_fd, drain), daemon=True).start()
    threading.Thread(target=reader, daemon=True).start()
    if isinstance(link := _link(), albedo_link.SocketLink):
        link.watch(_cells_busy, die)
    threading.Thread(target=MEMORY_GUARD.run, daemon=True).start()
    albedo_alarms.start()
    if STATE.run_dir is not None:
        with contextlib.suppress(OSError):
            STATE.death_fd = os.open(
                pathlib.Path(STATE.run_dir) / "kernel.log",
                os.O_WRONLY | os.O_CREAT | os.O_APPEND,
                0o600,
            )
            faulthandler.enable(STATE.death_fd)
    _ = signal.signal(signal.SIGINT, interrupt)
    _ = signal.signal(signal.SIGTERM, fatal_signal)
    _ = signal.signal(signal.SIGHUP, fatal_signal)
    albedo_shell.install()  # refusals precede observational audit hooks
    albedo_trace.install(CELL.get)


def _build_python_api(modules: Sequence[str]) -> albedo_api.PythonApi:
    return albedo_api.PythonApi(
        version=2,
        loop=LOOP,
        host=host,
        host_now=host_now,
        HostError=WorkError,
        forget_output=forget_output,
        capture=background_capture,
        preview=PREVIEW,
        send=send,
        on_shutdown=CLEANUP.append,
        background_handle=HANDLES.append,
        modules=modules,
        watch_output=watch_output,
        attach_media=attach_media,
        attach_image=attach_media,
        require_images=require_images,
        active_media_cell=active_media_cell,
        attach_host_media=attach_host_media,
        on_stop_job=STOP_HANDLERS.append,
        cell=current_cell,
        cell_ended=cell_ended,
        on_cell_jobs=CELL_JOBS.append,
        on_job_view=JOB_VIEWS.append,
        on_event=lambda name, handler: EVENT_HANDLERS.setdefault(name, []).append(
            handler
        ),
        owns_resources=RESOURCE_OWNERS.append,
        bounded=bounded,
        namespace=NAMESPACE,
        on_attach=ATTACH_HOOKS.append,
        on_owner_change=OWNER_HOOKS.append,
        on_state=lambda name, save, restore: STATE_HOOKS.update(
            {name: (save, restore)}
        ),
    )


def _build_cells_binding() -> Cells:
    return Cells(
        CellsRuntime(
            host=host,
            usage=lambda limit: albedo_spill.usage(NAMESPACE, INJECTED, limit),
            discard_unused=lambda through, keep: albedo_spill.discard_unused(
                NAMESPACE, INJECTED, through, keep, busy=len(CELL_TASKS) > 1
            ),
            cold_values=lambda names: NAMESPACE.cold_values(DEFINITIONS, discard=names),
            compile_cell=compile_cell,
            evaluate=evaluate,
            cell_read=cell_read,
            cancel_cell=lambda cell_id: cancel_cell(cell_id, quiet=False),
            current_capture=CELL.get,
            set_capture=CELL.set,
            reset_capture=CELL.reset,
            remember=remember,
            swap_sink=swap_sink,
            deliver_trace=deliver_trace,
            result_images=result_images,
            cell_traceback=cell_traceback,
        )
    )


def _build_output_binding() -> Output:
    return Output(
        host=host,
        retained=retained,
        notify_read=_notify_output_read,
        list_archives=ARCHIVES.values,
    )


PRELOADED = build_preloaded({"shutil": globals()["shutil"]})


def _finalize_startup() -> None:
    # Set the allocation limit only now: it is measured from the current
    # address space, and plugin imports grow that space after startup.
    # Measured earlier, the limit left a cell no room for its own imports
    # and a worker thread's stack on top of the memory it allocates.
    _ = albedo_memory.install()
    # Match an interactive Python session only after loading trusted plugins.
    albedo_layout.enter_workspace()
    # Plugin bindings and session objects are rebuilt on every start, never saved.
    INJECTED.update(NAMESPACE)
    bindings = {
        name: value for name, value in NAMESPACE.items() if not name.startswith("_")
    }
    NAMESPACE["__builtins__"] = albedo_cell_compile.session_builtins(
        PRELOADED, bindings
    )
    NAMESPACE.protect(bindings)
    sys.modules["albedo_cells"] = sys.modules[__name__]
    sys.modules["__main__"] = CellMain("__main__")
    sys.modules["albedo"] = Bindings(bindings)
    send({"type": "ready", **_identity()})
    READY.set()


def _track_resources(link: albedo_link.StdioLink | albedo_link.SocketLink) -> None:
    if isinstance(link, albedo_link.StdioLink) and link.supervisor is None:
        return
    STATE.quiescence = albedo_quiescence.Quiescence(
        LOOP, RESOURCE_OWNERS, own_resources
    )
    if STATE.run_dir is not None:
        LOOP.call_soon(refresh_work)


async def _load_modules(modules: list[str], api: albedo_api.PythonApi) -> None:
    await albedo_api.load_plugins(modules, api, NAMESPACE)
    link = _link()
    if isinstance(link, albedo_link.StdioLink) and link.supervisor is not None:
        # load before the workspace enters sys.path. visits can't nest
        await albedo_api.load_plugins(["remote"], api, WITHHELD)


def main() -> None:
    if os.getpgrp() != os.getpid():
        os.setsid()
    modules = open_link(sys.argv)
    _configure_runtime()
    api = _build_python_api(modules)
    NAMESPACE.update(
        cells=_build_cells_binding(),
        output=_build_output_binding(),
        show_image=show_image,
        show_media=show_media,
        display=display,
        parallel=parallel,
        end_turn=end_turn,
        no_reply=no_reply,
    )
    try:
        LOOP.run_until_complete(_load_modules(modules, api))
    except Exception as error:  # noqa: BLE001 -- report plugin load failure as startup_error before exiting
        send({"type": "startup_error", "message": str(error)})
        flush(5.0)
        die()
        return
    _finalize_startup()
    task = LOOP.create_task(serve())
    _track_resources(_link())
    while not task.done():
        try:
            LOOP.run_until_complete(task)
        except KeyboardInterrupt:
            if STATE.interrupt_capture is not None:
                running = CELL_TASKS.get(STATE.interrupt_capture.id)
                if running is not None:
                    _ = running.cancel()
    die()


if __name__ == "__main__":
    main()
