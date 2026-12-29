"""Ask each enrolled home for its own session list, never its peers' lists."""

import asyncio
import http.client
import json
from pathlib import Path

from mesh import api
from mesh.membership import Peer, Roster
from mesh.wire import DOCUMENT, Message

MAX_REPLY = 8 * DOCUMENT
_PAGE = 100


def _encode(value: object) -> bytes:
    return json.dumps(
        value, ensure_ascii=False, separators=(",", ":"), allow_nan=False
    ).encode()


async def _read(home: Path, peer: Peer, search: Message) -> Message:
    offset, limit = search.get("offset"), search.get("limit")
    if type(offset) is not int or type(limit) is not int or offset < 0 or limit < 1:
        raise ValueError("invalid session window")
    sessions: list[object] = []
    remaining = DOCUMENT
    while len(sessions) < limit:
        count = min(_PAGE, limit - len(sessions))
        if remaining < 2:
            raise ValueError("session search exceeds page budget")
        body = _encode({**search, "offset": offset + len(sessions), "limit": count})
        status, data = await asyncio.to_thread(
            api.sessions, home, peer.id, body, remaining
        )
        if status != 200:
            raise ValueError(f"agent search on {peer.name} returned HTTP {status}")
        rows = json.loads(data)
        if not isinstance(rows, list) or len(rows) > count:
            raise ValueError("invalid session page")
        remaining -= len(data)
        sessions.extend(rows)
        if len(rows) < count:
            break
    return {"id": peer.id, "name": peer.name, "sessions": sessions}


async def _lookup(
    home: Path, peer: Peer, search: Message, *, required: bool
) -> Message | None:
    try:
        async with asyncio.timeout(3):
            return await _read(home, peer, search)
    except (OSError, ValueError, http.client.HTTPException, RecursionError) as exc:
        if required:
            raise ValueError(f"cannot list sessions on {peer.name}: {exc}") from exc
        return None


def _window(request: Message) -> Message:
    search = request.get("search")
    if not search or not isinstance(search, dict):
        raise ValueError("missing session search")
    limit = search.get("limit")
    if type(limit) is not int or not 1 <= limit <= 1000:
        raise ValueError("select a machine to search beyond the first 1000 sessions")
    return search


async def find(home: Path, book: Roster, request: Message) -> Message:
    search = _window(request)
    machine = request.get("machine")
    found: list[Message] = []
    result: Message = {"self": book.me.name, "self_id": book.me.id, "peers": found}
    if machine in (book.me.id, book.me.name):
        return result
    peers = list(book.peers.values()) if machine is None else [book.lookup(machine)]
    answers = await asyncio.gather(
        *(_lookup(home, p, search, required=machine is not None) for p in peers)
    )
    remaining = MAX_REPLY - 1024
    for peer, answer in zip(peers, answers, strict=True):
        if answer is None or peer.id not in book.peers:
            if machine is not None:
                raise ValueError("machine was revoked during search")
            continue
        size = len(_encode(answer)) + 1
        if size <= remaining:
            found.append(answer)
            remaining -= size
        elif machine is not None:
            raise ValueError("session list too large; request a smaller window")
    return result
