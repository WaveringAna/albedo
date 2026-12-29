"""Mesh agent pages and identity at the kernel binding boundary."""

import asyncio
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "python"))
from albedo_plugins import agents

DESK = "a" * 64
LAPTOP = "b" * 64


def row(session: str, when: int) -> dict[str, object]:
    return {"id": session, "name": "reader", "depth": 0, "last_active": when}


def test_discover_and_address_peer_session(monkeypatch: pytest.MonkeyPatch) -> None:
    parent = row("parent-id", 1)
    child = dict(row("same-id", 5), parent=parent, started_by="p", depth=1)
    local = [row("same-id", 6), row("another", 4)]

    async def host(method: str, args: dict[str, object]) -> object:
        assert method == "agents.sessions"
        selected = args["machine"]
        if selected == "local":
            return local
        start = 0 if selected is None else 1
        assert args["offset"] == 1
        peer = {"id": DESK, "name": "desk", "sessions": [child, parent][start:]}
        return {
            "local": local[start:] if selected in (None, LAPTOP) else [],
            "directory": {
                "self": "laptop",
                "self_id": LAPTOP,
                "peers": [peer] if selected in (None, "desk") else [],
            },
        }

    monkeypatch.setattr(agents._STATE, "host", host)
    sessions = agents.agents.sessions
    remote, here = asyncio.run(sessions(offset=1, limit=2))
    assert (here.id, here.machine) == ("another", "laptop")
    assert (remote.id, remote.machine) == (DESK + "~same-id", "desk")
    assert remote.started_by == DESK + "~p"
    assert remote.parent is not None
    assert remote.parent.id == DESK + "~parent-id"
    with pytest.raises(ValueError, match="mail only"):
        asyncio.run(remote.messages())
    with pytest.raises(ValueError, match="mail only"):
        asyncio.run(agents.agents.get(remote.id))

    assert asyncio.run(sessions(machine="desk", offset=1)) == [remote.parent]
    assert asyncio.run(sessions(machine=LAPTOP, offset=1)) == [here]
    first, _ = asyncio.run(sessions(machine="local"))
    assert first.id == "same-id"
