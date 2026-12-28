"""Kernel callbacks the browser modules read once something imports them."""

import asyncio
import math
import weakref
from collections.abc import Awaitable, Callable
from contextlib import AbstractContextManager, nullcontext
from typing import Protocol
lazy import uuid
lazy from urllib.parse import urlsplit

from albedo_api import HostError


class _Viewable(Protocol):
    endpoint: str
    view_id: str | None


class _Watched(Protocol):
    view_id: str | None


type Host = Callable[[str, dict[str, object]], Awaitable[object]]

attach_media: Callable[[bytes], str] | None = None
# Keeps the browser's own bookkeeping (profile locks, auto-named screenshots)
# out of a cell's file-change trace, where it is not the cell's work.
unobserved: Callable[[], AbstractContextManager[None]] = nullcontext
# The kernel's host calls, set by `browser.setup`; a kernel that never loaded
# the plugin leaves it None and registers nothing.
host: Host | None = None

# Viewers the daemon may open for these browsers, by the id it registered.
_viewable: weakref.WeakValueDictionary[str, _Viewable] = weakref.WeakValueDictionary()
# What each registration said, so it can be said again to a restarted daemon.
_announced: dict[str, dict[str, object]] = {}

# The host answers at once; this only bounds a daemon that has stopped.
CALL_TIMEOUT = 5

LOOPBACK = ("127.0.0.1", "localhost", "::1")


def streamable(endpoint: str) -> bool:
    """Whether a browser-level endpoint is a loopback WebSocket URL.

    A browser on another machine is not the daemon's to open a socket to, and
    `register` refuses one whose kernel runs elsewhere.
    """
    try:
        parts = urlsplit(endpoint)
    except ValueError:
        return False
    return parts.scheme == "ws" and (parts.hostname or "") in LOOPBACK


async def register(browser: _Viewable, *, owned: bool, headless: bool | None) -> None:
    """Tell the daemon this browser can be streamed into the web client.

    Best effort: a daemon that cannot take the registration (an older daemon,
    a remote session, a full registry) simply has no view of this browser, and
    nothing about the browser API changes.
    """
    call = host
    view_id = browser.view_id
    if call is None or view_id is not None or not streamable(browser.endpoint):
        return
    view_id = uuid.uuid4().hex
    arguments: dict[str, object] = {
        "id": view_id,
        "endpoint": browser.endpoint,
        "owned": owned,
        "headless": headless,
    }
    if not await _announce(arguments):
        return
    browser.view_id = view_id
    _viewable[view_id] = browser
    _announced[view_id] = arguments


async def _announce(arguments: dict[str, object]) -> bool:
    call = host
    if call is None:
        return False
    try:
        await asyncio.wait_for(call("browser.register", arguments), CALL_TIMEOUT)
    except HostError, OSError, RuntimeError, TimeoutError:
        return False
    return True


async def register_again() -> None:
    """Repeat every live registration after the kernel attaches to a daemon.

    The daemon keeps registrations in memory, and a detached kernel outlives a
    daemon restart with its browsers still running; the daemon that reattaches
    would otherwise show none of them. Registering a held id again replaces it.
    """
    for view_id, browser in list(_viewable.items()):
        arguments = _announced.get(view_id)
        if arguments is not None and browser.view_id == view_id:
            await _announce(arguments)


async def input_age(browser: _Watched) -> float:
    """Seconds since a person last gave input in this browser's view.

    Infinite when nobody has, or nobody can: a browser the daemon never took
    has no view. Raises HostError, OSError, RuntimeError or TimeoutError when
    the daemon does not answer, and ValueError when it answers something else,
    so a caller can tell unknown from never.
    """
    call = host
    view_id = browser.view_id
    if call is None or view_id is None:
        return math.inf
    reply = await asyncio.wait_for(
        call("browser.activity", {"id": view_id}), CALL_TIMEOUT
    )
    if not isinstance(reply, dict) or "input_ms_ago" not in reply:
        raise ValueError(f"browser.activity answered {reply!r}")
    ago = reply["input_ms_ago"]
    if ago is None:
        return math.inf
    if isinstance(ago, bool) or not isinstance(ago, int) or ago < 0:
        raise ValueError(f"browser.activity answered {reply!r}")
    return ago / 1000


async def unregister(browser: _Viewable) -> None:
    """Withdraw a browser's view registration; safe to repeat."""
    view_id = browser.view_id
    browser.view_id = None
    if view_id is None:
        return
    _viewable.pop(view_id, None)
    _announced.pop(view_id, None)
    call = host
    if call is None:
        return
    try:
        await asyncio.wait_for(
            call("browser.unregister", {"id": view_id}), CALL_TIMEOUT
        )
    except HostError, OSError, RuntimeError, TimeoutError:
        return


async def unregister_all() -> None:
    """Withdraw every registration this kernel still holds, at shutdown."""
    for browser in list(_viewable.values()):
        await unregister(browser)
