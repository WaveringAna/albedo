"""A session's own Python hooks (robot-docs/hooks.md). `hooks.set` saves a
function's source with the daemon, which runs it around the session's turns
and folds by posting a `session_hook` frame to this kernel. A call a cell
makes holds the kernel's loop while it waits on its hooks, so the hooks on
those calls run here instead, before the daemon is asked (`albedo_hook`).
The code that runs a hook loads with the first one that runs."""

import builtins
import re
from collections.abc import Awaitable, Callable

import albedo_hook
from albedo_api import PythonApi, resolved, saved_source, scoped_host
from albedo_plugins.hooks_state import Hook, HooksError, matches, running, state
from albedo_protocol import Event
lazy from albedo_plugins import hooks_runtime


class Hooks:
    async def set(
        self,
        name: str,
        event: str,
        fn: Callable[[object], object],
        matcher: str = "",
    ) -> Hook:
        """Add or replace this session's hook called `name`: `fn(event)` runs
        on `event`, for subjects `matcher` matches."""
        source = saved_source(fn)
        if source is None:
            raise TypeError(
                "a hook is a plain module-level def or async def without "
                "closures, so a restarted kernel can rebuild it from its source"
            )
        re.compile(matcher)
        arguments: dict[str, object] = {
            "name": name,
            "event": event,
            "matcher": matcher,
            "source": source,
        }
        hook = Hook(await state.dict_reply("hooks.set", arguments))
        state.live[hook.name] = (source, fn)
        if state.saved is not None:
            state.saved = [
                *(h for h in state.saved if h.get("name") != hook.name),
                hook,
            ]
        return hook

    async def list(self) -> builtins.list[Hook]:
        """The hooks this session set, by name."""
        return await state.records("hooks.list", {}, Hook)

    async def remove(self, name: str) -> bool:
        """Drop one hook; False when the session had none by that name."""
        removed = bool(await state("hooks.remove", {"name": name}))
        state.live.pop(name, None)
        if state.saved is not None:
            state.saved = [h for h in state.saved if h.get("name") != name]
        return removed

    async def clear(self) -> None:
        """Drop every hook this session set."""
        await state("hooks.clear", {})
        state.live.clear()
        state.saved = []


def _local(event: str, subject: str, given: dict[str, object]) -> dict[str, object]:
    """The verdict of the session's hooks on a call this kernel reports. The
    first call reads which hooks the session set; one without any matching
    loads nothing more."""
    if running.get():
        return {}
    if state.saved is None:
        try:
            listed = state.host_now("hooks.list", {})
        except Exception as error:  # noqa: BLE001 -- session hook listing fails open with a note
            return {"notes": [f"session hooks failed open: {error}"]}
        listed = listed if isinstance(listed, builtins.list) else []
        state.saved = [Hook(hook) for hook in listed if isinstance(hook, dict)]
    hooks = [
        hook
        for hook in state.saved
        if hook.get("event") == event and matches(str(hook.get("matcher")), subject)
    ]
    if not hooks:
        return {}
    return hooks_runtime.run_now(event, given, hooks)


async def _answer(message: Event) -> None:
    await hooks_runtime.answer(message)


def _forget_owner() -> Awaitable[None]:
    state.saved = None
    state.live.clear()
    return resolved(None)


def setup(api: PythonApi) -> dict[str, object]:
    state.host = scoped_host(api.host, HooksError)
    state.host_now = api.host_now
    state.bounded = api.bounded
    state.namespace = api.namespace
    api.on_event("session_hook", _answer)
    if api.on_owner_change is not None:
        api.on_owner_change(_forget_owner)
    albedo_hook.local = _local
    return {"hooks": Hooks()}
