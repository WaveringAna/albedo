"""Running an MCP event subscription's filter: rebuilding it from its saved
source after a kernel restart, and deciding a batch.

`mcp` loads this with the first batch. The binding keeps the installed
filters and in-flight nonces and supplies the execution deadline.
"""

import inspect
from collections.abc import Callable

from albedo_api import Bounded, Host, Record, rebuilt
from albedo_protocol import Event

NO_FILTER = "no filter installed in this kernel (lost after a kernel restart?)"


def _batch(message: Event) -> tuple[str, str, str, list[object]]:
    payload = message["payload"]
    id, nonce, events = payload["id"], payload["nonce"], payload["events"]
    if (
        not isinstance(id, str)
        or not isinstance(nonce, str)
        or not isinstance(events, list)
    ):
        raise TypeError("malformed mcp_event_batch payload")
    route = "editor_mcp_events" if payload.get("origin") == "editor" else "mcp_events"
    return route, id, nonce, events


async def _kept(fn: Callable[[object], object], events: list[object]) -> list[str]:
    """The ids of the occurrences `fn` accepts, in the batch's order."""
    keep: list[str] = []
    for ev in events:
        if not isinstance(ev, dict):
            raise TypeError(f"expected event dict, got {type(ev).__name__}")
        result = fn(Record(ev))
        if inspect.isawaitable(result):
            result = await result
        if type(result) is not bool:
            raise TypeError(f"filter returned {type(result).__name__}, not bool")
        if result:
            event_id = ev["eventId"]
            if not isinstance(event_id, str):
                raise TypeError("eventId must be str")
            keep.append(event_id)
    return keep


async def _reinstall(
    host: Host, route: str, id: str, namespace: dict[str, object]
) -> Callable[[object], object] | None:
    """The subscription's filter rebuilt from the source the daemon saved, as
    after a kernel restart; None when it saved none. The source is what this
    session's own set_filter sent, never occurrence data, so it runs in the
    session's namespace, where the names it uses live."""
    subs = await host(f"{route}.subscriptions", {})
    if not isinstance(subs, list):
        return None
    saved = next(
        (s.get("filter") for s in subs if isinstance(s, dict) and s.get("id") == id),
        None,
    )
    if not isinstance(saved, str):
        return None
    return rebuilt(saved, namespace, f"<mcp filter {id}>")


async def decide(
    host: Host,
    message: Event,
    *,
    registry: dict[str, Callable[[object], object]],
    inflight: set[str],
    namespace: dict[str, object],
    bounded: Bounded,
    timeout: float,
) -> None:
    """Run one `mcp_event_batch` frame's occurrences through its subscription's
    filter and tell the daemon which ones to notify the agent about.

    The daemon posts a batch without waiting for an answer, so every outcome
    is a host call: `decide` with the kept ids, or `filter_lost` when the
    filter is missing (a kernel restart) or fails, which pauses the
    subscription and notifies the agent. A batch is known by its nonce, so a
    resend of one still being decided is dropped instead of run twice.
    """
    route, id, nonce, events = _batch(message)

    async def lost(reason: str) -> None:
        await host(f"{route}.filter_lost", {"id": id, "reason": reason[:500]})
        registry.pop(id, None)

    if nonce in inflight:
        return
    inflight.add(nonce)
    try:
        fn = registry.get(id)
        if fn is None:
            try:
                fn = await bounded(
                    lambda: _reinstall(host, route, id, namespace), timeout
                )
                if fn is not None:
                    registry[id] = fn
            except Exception as error:  # noqa: BLE001 -- user filter rebuild boundary reports lost filter
                detail = str(error) or type(error).__name__
                reason = f"reinstalling the saved filter failed: {detail}"
                await lost(reason)
                return
        if fn is None:
            await lost(NO_FILTER)
            return
        try:
            keep = await bounded(lambda: _kept(fn, events), timeout)
        except Exception as error:  # noqa: BLE001 -- user filter execution boundary reports lost filter
            reason = f"filter failed: {str(error) or type(error).__name__}"
            await lost(reason)
            return
        await host(f"{route}.decide", {"id": id, "nonce": nonce, "keep": keep})
    finally:
        inflight.discard(nonce)
