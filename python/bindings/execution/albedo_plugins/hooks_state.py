"""Session hook registrations shared with the lazily loaded executor."""

import contextvars
import re
from collections.abc import Callable
from dataclasses import dataclass, field

from albedo_api import Bounded, HostError, HostNow, HostSlot, Record


class Hook(Record):
    name: str
    event: str
    matcher: str
    source: str


class HooksError(HostError):
    pass


@dataclass
class State(HostSlot):
    plugin: str = "hooks"
    host_now: HostNow = field(init=False)
    bounded: Bounded = field(init=False)
    namespace: dict[str, object] = field(init=False)  # noqa: AL026 -- live Python REPL namespace.
    # The hooks the daemon saved, once this kernel has read them.
    saved: list[Hook] | None = None
    # The daemon saves source. Only this kernel has the original functions.
    live: dict[str, tuple[str, Callable[[object], object]]] = field(
        default_factory=dict
    )


state = State()
# Calls made by a hook must not run the session's hooks again.
running = contextvars.ContextVar("albedo_session_hook", default=False)


def matches(matcher: str, subject: str) -> bool:
    """A matcher as hooks.json's: empty or `*` matches every subject."""
    return matcher in ("", "*") or re.search(matcher, subject) is not None
