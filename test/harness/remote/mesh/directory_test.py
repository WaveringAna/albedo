"""One failing home must not hide reachable sessions or impersonate their sender."""

import asyncio
import json
from pathlib import Path
from unittest.mock import patch

import pytest

from mesh import api, directory
from mesh.membership import Peer, Roster
from mesh.wire import Message


def test_agent_windows_and_failed_peer(tmp_path: Path) -> None:
    book = Roster(tmp_path, Peer("a" * 64, "first", "127.0.0.1:1"), local=True)
    desk = Peer("b" * 64, "desk", "127.0.0.1:2")
    other = Peer("c" * 64, "other", "127.0.0.1:3")
    book.add(desk, "d" * 64)
    book.add(other, "d" * 64)
    pages: list[tuple[int, int]] = []

    def fetch(home: Path, machine: str, data: bytes, limit: int) -> tuple[int, bytes]:
        assert home == tmp_path
        if machine == other.id:
            raise TimeoutError("unreachable")
        assert machine == desk.id
        question = json.loads(data)
        assert question["query"] == "orchid"
        start, count = question["offset"], question["limit"]
        pages.append((start, count))
        rows = [{"id": str(i)} for i in range(start, start + count)]
        return 200, json.dumps(rows).encode()

    request: Message = {"search": {"offset": 0, "limit": 117, "query": "orchid"}}
    with patch.object(api, "sessions", fetch):
        result = asyncio.run(directory.find(tmp_path, book, request))
        assert pages == [(0, 100), (100, 17)]
        assert result["peers"] == [
            {
                "name": "desk",
                "id": desk.id,
                "sessions": [{"id": str(i)} for i in range(117)],
            }
        ]
        request["machine"] = "other"
        with pytest.raises(ValueError, match="unreachable"):
            asyncio.run(directory.find(tmp_path, book, request))
        request["machine"] = book.me.id
        assert asyncio.run(directory.find(tmp_path, book, request))["peers"] == []
        request["machine"] = desk.id
        book.revoke(desk)
        with pytest.raises(ValueError, match="revoked"):
            asyncio.run(directory.find(tmp_path, book, request))
