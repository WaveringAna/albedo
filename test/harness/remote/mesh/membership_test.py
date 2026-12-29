"""Trust is granted by approval and revoked by identity, never by address."""

from pathlib import Path
from unittest.mock import patch

import pytest

from mesh import api
from mesh.membership import Invitations, Peer, Roster, decode_ticket, private

ME = Peer("a" * 64, "a", "127.0.0.1:1")
PEER = Peer("b" * 64, "b", "127.0.0.1:2")
OTHER = Peer("c" * 64, "c", "127.0.0.1:3")
GROUP = "d" * 64


def test_invites_expire_are_single_use_and_grant_no_access(tmp_path: Path) -> None:
    book = Roster(tmp_path, ME, local=True)
    invites = Invitations(book)
    ticket = invites.invite()["ticket"]
    machine, secret = decode_ticket(ticket, local=True)
    assert machine == ME
    request: dict[str, object] = {"secret": secret, "nonce": "e" * 64}
    response = invites.redeem(PEER, request)
    assert invites.incoming and invites.incoming.code == response["code"]
    assert book.peers == {}
    with pytest.raises(ValueError, match="used"):
        invites.redeem(PEER, request)
    with patch("mesh.membership.time.monotonic", return_value=123):
        _, secret = decode_ticket(invites.invite()["ticket"], local=True)
    with (
        patch("mesh.membership.time.monotonic", return_value=424),
        pytest.raises(ValueError, match="expired"),
    ):
        invites.redeem(OTHER, {**request, "secret": secret})
    with pytest.raises(ValueError, match="route"):
        decode_ticket(ticket, local=False)


def test_revocation_beats_stale_introduction_after_restart(tmp_path: Path) -> None:
    book = Roster(tmp_path, ME, local=True)
    book.add(PEER, GROUP)
    book.add(OTHER, GROUP)
    old = book.records()
    book.revoke(PEER)
    restored = Roster(tmp_path, ME, local=True)
    restored.merge(old)
    assert restored.peers == {OTHER.id: OTHER}
    with pytest.raises(ValueError, match="revoked"):
        restored.lookup(PEER.name)
    with pytest.raises(ValueError, match="removed"):
        restored.add(PEER, GROUP)
    with pytest.raises(ValueError, match="identity"):
        Roster(tmp_path, OTHER, local=True)


def test_distinct_identities_cannot_share_a_name(tmp_path: Path) -> None:
    mesh = tmp_path / "mesh"
    private(mesh)
    book = Roster(mesh, ME, local=True)
    book.add(PEER, GROUP)
    with pytest.raises(ValueError, match="name"):
        book.add(Peer(OTHER.id, "B", OTHER.route), GROUP)
    marker = tmp_path / "iroh/peers/b"
    marker.mkdir(parents=True)
    (marker / "id").write_text(PEER.id + "\n")
    book.revoke(PEER)
    with pytest.raises(ValueError, match="pinned"):
        book.add(Peer(OTHER.id, "b", OTHER.route), GROUP)
    assert not book.peers


def test_api_uses_only_local_authorization_and_preserves_attachment() -> None:
    request = (
        b"GET /events HTTP/1.1\r\nHost: mesh.invalid\r\nCookie: private\r\n"
        b"authorization: wrong\r\nConnection: keep-alive\r\nUpgrade: websocket\r\n"
        b"X-Albedo-Mesh-Peer: wrong\r\n"
        b"Albedo-Attachment-Token: visit\r\n\r\n"
    )
    forwarded = api._headers(request, 4000, "local", PEER.id)
    assert b"wrong" not in forwarded and b"private" not in forwarded
    assert b"Authorization: Bearer local\r\n" in forwarded
    assert forwarded.count(f"X-Albedo-Mesh-Peer: {PEER.id}\r\n".encode()) == 1
    assert b"Albedo-Attachment-Token: visit\r\n" in forwarded
    assert forwarded.endswith(b"Connection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
    with pytest.raises(ValueError, match="ambiguous"):
        api._headers(
            b"POST / HTTP/1.1\r\nContent-Length: 1\r\n"
            b"Transfer-Encoding: chunked\r\n\r\n",
            4000,
            "local",
            PEER.id,
        )
