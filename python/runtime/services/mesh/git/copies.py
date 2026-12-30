"""Which linked computers already have the session's repository."""

import asyncio
import http.client
from pathlib import Path

from pydantic import BaseModel

from mesh import api
from mesh.git.checkpoint import Notify, Refused, remote_id
from mesh.membership import Peer
from mesh.wire import Message

_FOLDERS = 60


class _Folder(BaseModel):
    location: str


class _Page(BaseModel):
    items: list[_Folder]


async def _folders(home: Path, peer: Peer) -> list[str]:
    """Where sessions have worked on that computer, most used first."""
    status, data = await asyncio.to_thread(api.workspaces, home, peer.id)
    if status != 200:
        raise ValueError(f"cannot list folders on {peer.name}")
    page = _Page.model_validate_json(data)
    local = [row.location for row in page.items if row.location.startswith("/")]
    return local[:_FOLDERS]


async def _ask(home: Path, peer: Peer, notify: Notify, find: Message) -> Message | None:
    """One computer's answer, or None when it did not give one."""
    try:
        async with asyncio.timeout(12):
            folders = await _folders(home, peer)
            answer = await notify(peer.id, {**find, "folders": folders})
    except OSError, ValueError, EOFError, http.client.HTTPException:
        return None
    return {"id": peer.id, "copy": answer.get("copy"), "parent": answer.get("parent")}


async def copies(
    request: Message, home: Path, peers: list[Peer], notify: Notify
) -> Message:
    """Computers that do not answer are left out, so nobody mistakes one for
    a computer without the repository."""
    try:
        remote, url_id = await remote_id(request)
    except (Refused, OSError, ValueError) as error:
        return {"ok": False, "status": 400, "error": str(error)[:500]}
    find: Message = {"op": "git-find", "remote": remote, "url_id": url_id}
    answers = await asyncio.gather(*(_ask(home, peer, notify, find) for peer in peers))
    return {"remote": remote, "computers": [row for row in answers if row]}
