"""The web client's event socket, through the real daemon's listener.

One socket follows several sessions and the session list under their own
keys; stopping one key or deleting its session ends only that key. A
property over the upgrade handshake checks that the daemon upgrades exactly
the requests its documented contract admits, and refuses every other one
with the status the contract names. The command parser is checked in process
by apps/albedo/test/albedo/http/event_command_test.gleam, replay from a cursor
by apps/albedo/test/albedo/session/history/stream_replay_test.gleam, and which routes
a paired app reaches by apps/albedo/test/albedo/http/iroh_routes_test.gleam
and apps/albedo/test/albedo/lifecycle/pairing/iroh_actor_test.gleam.
"""

import base64
import binascii
import contextlib
import json
import re
import socket
import urllib.parse
from collections import Counter
from collections.abc import Callable, Container
from dataclasses import dataclass, replace
from typing import Any, BinaryIO

import pytest
from hypothesis import example, given, settings
from hypothesis import strategies as st

import hypothesis_profiles
from harness import Albedo, Provider, text
from scenario_support._ws_support import WebSocketClient, accept_key
from wait import Deadline

# The operator's exact allowed browser origins (ALBEDO_HTTP_ORIGINS) on the
# property's daemon.
ALLOWED_ORIGINS = ("https://app.example", "http://127.0.0.1:5173")
# Near misses of the allowed origins: each differs in case, port, scheme,
# path, or host, or is no serialized origin at all.
OTHER_ORIGINS = (
    "https://evil.example",
    "https://APP.example",
    "HTTPS://app.example",
    "https://app.example:443",
    "https://app.example:8443",
    "http://app.example",
    "https://app.example/",
    "http://127.0.0.1:5174",
    "http://localhost:5173",
    "null",
    "*",
    "not an origin",
    "",
)
# Placeholders a request names before the daemon's token is known.
AUTHORIZATIONS = (
    None,
    "Bearer {token}",
    "bearer {token}",
    "BEARER {token}",
    "Bearer  {token}",
    "Bearer {token_prefix}",
    "Bearer {token}x",
    "Bearer {token_swapped}",
    "Bearer {other}",
    "Bearer",
    "{token}",
    "Basic {token_basic}",
    "Token {token}",
)
QUERIES = ("", "?token={token}", "?access_token={token}", "?x=1")
METHODS = ("GET", "HEAD", "POST", "PUT", "PATCH", "DELETE")
UPGRADES = (None, "websocket", "WebSocket", "WEBSOCKET", "websockets", "h2c", "")
CONNECTIONS = (
    None,
    "Upgrade",
    "upgrade",
    "keep-alive, Upgrade",
    "Upgrade, keep-alive",
    "keep-alive,upgrade",
    "keep-alive",
    "close",
    "Upgrade-Insecure-Requests",
)
VERSIONS = (None, "13", "8", "12", "14", "")
# A valid key, base64 of 16 zero bytes.
NONCE = "AAAAAAAAAAAAAAAAAAAAAA=="
# RFC 4648 alphabet plus characters outside it, for keys that are not base64.
KEY_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=-_!."


@dataclass(frozen=True)
class Handshake:
    """One upgrade request to /events; ``None`` leaves a header out."""

    method: str = "GET"
    query: str = ""
    authorization: str | None = "Bearer {token}"
    origins: tuple[str, ...] = ()
    upgrade: str | None = "websocket"
    connection: str | None = "Upgrade"
    version: str | None = "13"
    key: str | None = "dGhlIHNhbXBsZSBub25jZQ=="

    def resolve(self, token: str) -> Handshake:
        """Return the request with the daemon's ``token`` in its placeholders."""
        values = {
            "token": token,
            "token_prefix": token[:-1],
            "token_swapped": token.swapcase(),
            "token_basic": base64.b64encode(f"albedo:{token}".encode()).decode(),
            "other": "0" * len(token),
        }
        return replace(
            self,
            query=self.query.format(**values),
            authorization=(
                None
                if self.authorization is None
                else self.authorization.format(**values)
            ),
        )


def valid_keys() -> st.SearchStrategy[str]:
    return st.binary(min_size=16, max_size=16).map(
        lambda nonce: base64.b64encode(nonce).decode()
    )


def keys() -> st.SearchStrategy[str | None]:
    return st.one_of(
        valid_keys(),
        st.sampled_from([None, ""]),
        st.binary(max_size=24)
        .filter(lambda nonce: len(nonce) != 16)
        .map(lambda nonce: base64.b64encode(nonce).decode()),
        st.text(alphabet=KEY_ALPHABET, min_size=1, max_size=32),
    )


FIELDS: dict[str, st.SearchStrategy[Any]] = {
    "method": st.sampled_from(METHODS),
    "query": st.sampled_from(QUERIES),
    "authorization": st.sampled_from(AUTHORIZATIONS),
    "origins": st.one_of(
        st.just(()),
        st.tuples(st.sampled_from(ALLOWED_ORIGINS + OTHER_ORIGINS)),
        st.tuples(
            st.sampled_from(ALLOWED_ORIGINS + OTHER_ORIGINS),
            st.sampled_from(ALLOWED_ORIGINS),
        ),
    ),
    "upgrade": st.sampled_from(UPGRADES),
    "connection": st.sampled_from(CONNECTIONS),
    "version": st.sampled_from(VERSIONS),
    "key": keys(),
}


@st.composite
def handshakes(draw: st.DrawFn) -> Handshake:
    """A valid upgrade with up to three fields redrawn from all their forms,
    valid and invalid, so most requests break one rule at a time."""
    request = Handshake(
        origins=draw(st.sampled_from([(), *((origin,) for origin in ALLOWED_ORIGINS)])),
        key=draw(valid_keys()),
    )
    changed = draw(st.sets(st.sampled_from(sorted(FIELDS)), min_size=1, max_size=3))
    return replace(request, **{name: draw(FIELDS[name]) for name in sorted(changed)})


# The acceptance rule, from the documented contract:
# - docs/http-api-design.md, "Addressing and authentication": browser access
#   uses an operator-configured list of exact allowed origins, validated
#   before routing; every platform request presents
#   `Authorization: Bearer <daemon-token>`; tokens never appear in URLs.
# - docs/openapi.yaml, GET /events: 101 on upgrade; 400 (empty body) for an
#   invalid handshake; 401 with `WWW-Authenticate: Bearer`; 403 for a
#   disallowed origin; 405 with `Allow` for another method.
# - RFC 9110 section 11.1: the authentication scheme is a case-insensitive
#   token followed by one or more spaces.
# - RFC 6454 section 7: a request carries at most one Origin.
# - RFC 6455 section 4.2.1: a GET with `Upgrade` equal to "websocket" and a
#   `Connection` token "Upgrade" (both ASCII case-insensitive), version 13,
#   and a key that is base64 of 16 bytes; otherwise 400.
AUTH_SCHEME = re.compile(r"([!#$%&'*+.^_`|~0-9A-Za-z-]+) +(\S.*)")


def authenticated(authorization: str | None, token: str) -> bool:
    if authorization is None:
        return False
    credentials = AUTH_SCHEME.fullmatch(authorization)
    return (
        credentials is not None
        and credentials[1].lower() == "bearer"
        and credentials[2] == token
    )


def websocket_key(key: str | None) -> bool:
    if key is None:
        return False
    try:
        return len(base64.b64decode(key, validate=True)) == 16
    except binascii.Error:
        return False


def websocket_request(request: Handshake) -> bool:
    return (
        request.upgrade is not None
        and request.upgrade.lower() == "websocket"
        and request.connection is not None
        and any(
            option.strip().lower() == "upgrade"
            for option in request.connection.split(",")
        )
        and request.version == "13"
        and websocket_key(request.key)
    )


def expected_statuses(request: Handshake, token: str) -> frozenset[int]:
    """{101} when the contract admits the upgrade, else the refusals it
    allows; it does not order 400, 401 and 405 against each other."""
    if request.origins and (
        len(request.origins) != 1 or request.origins[0] not in ALLOWED_ORIGINS
    ):
        return frozenset({403})
    refusals = set()
    if not authenticated(request.authorization, token):
        refusals.add(401)
    if request.method != "GET":
        refusals.add(405)
    elif not websocket_request(request):
        refusals.add(400)
    return frozenset(refusals or {101})


def send_handshake(
    app: Albedo, request: Handshake
) -> tuple[int, dict[str, str], socket.socket, BinaryIO]:
    address = urllib.parse.urlsplit(app.base)
    assert address.hostname is not None and address.port is not None
    lines = [f"{request.method} /events{request.query} HTTP/1.1"]
    lines.append(f"Host: {address.netloc}")
    for name, value in [
        ("Authorization", request.authorization),
        *(("Origin", origin) for origin in request.origins),
        ("Upgrade", request.upgrade),
        ("Connection", request.connection),
        ("Sec-WebSocket-Version", request.version),
        ("Sec-WebSocket-Key", request.key),
    ]:
        if value is not None:
            lines.append(f"{name}: {value}")
    if request.method in ("POST", "PUT", "PATCH"):
        lines.append("Content-Length: 0")
    connection = socket.create_connection((address.hostname, address.port), 20)
    reader = connection.makefile("rb")
    try:
        connection.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
        status_line = reader.readline().decode("latin-1")
        status = int(status_line.split(" ", 2)[1])
        headers: dict[str, str] = {}
        while (line := reader.readline()) not in (b"\r\n", b""):
            name, value = line.decode("latin-1").split(":", 1)
            name = name.strip().lower()
            headers[name] = ", ".join(filter(None, [headers.get(name), value.strip()]))
    except BaseException:
        reader.close()
        connection.close()
        raise
    return status, headers, connection, reader


def check_handshake(app: Albedo, request: Handshake) -> int:
    token = app.connection["token"]
    allowed = expected_statuses(request, token)
    status, headers, connection, reader = send_handshake(app, request)
    with WebSocketClient.adopt(connection, reader) as client:
        assert status in allowed, request
        if status == 101:
            assert request.key is not None
            assert headers.get("sec-websocket-accept") == accept_key(request.key)
            assert headers.get("upgrade", "").lower() == "websocket"
            client.send_json(type="ping")
            assert client.receive_json(timeout=20) == {"type": "pong"}
        else:
            assert "sec-websocket-accept" not in headers, request
        if status == 401:
            assert re.search(r"^Bearer", headers.get("www-authenticate", ""))
        if status == 405:
            assert "GET" in headers.get("allow", "")
    return status


class WebSocket(WebSocketClient):
    """A masked stdlib client for the daemon's JSON event socket."""

    def __init__(self, app: Albedo) -> None:
        super().__init__(app, "/events")

    def send(self, **message: Any) -> None:
        self.send_json(**message)

    def receive(self, timeout: Deadline | None = None) -> dict[str, Any]:
        return self.receive_json(timeout=timeout)


def user_texts(app: Albedo, session: str, batch: dict[str, Any]) -> list[str]:
    notices = [
        event["data"]
        for event in batch["events"]
        if event["type"] == "message" and event["data"]["kind"] == "user"
    ]
    if not notices:
        return []
    min_pos = min(notice["position"] for notice in notices)
    with app.api(
        f"/sessions/{session}/history?after={min_pos - 1}&limit=200"
    ) as response:
        items = json.load(response)["items"]
    fetched = {entry["id"]: entry for entry in items}
    return [
        part["text"]
        for notice in notices
        for part in fetched[notice["entry_id"]]["content"]
        if part["kind"] == "text"
    ]


def until(
    connection: WebSocket,
    predicate: Callable[[dict[str, Any]], Any],
    *,
    reject: Container[str | None] = (),
) -> dict[str, Any]:
    deadline = Deadline(20)
    while deadline.remaining():
        try:
            reply = connection.receive(timeout=deadline)
        except TimeoutError:
            break
        assert "failure" not in reply, reply
        assert reply.get("key") not in reject, reply
        if predicate(reply):
            return reply
    pytest.fail("event socket did not deliver the expected reply")


def _record_multiplex_reply(
    app: Albedo,
    reply: dict[str, Any],
    sessions: dict[str, str],
    observed: dict[str, list[str]],
    completed: set[str],
    listed: set[str],
) -> bool:
    key = reply["key"]
    if key in sessions:
        batch = reply["batch"]
        observed[key].extend(user_texts(app, sessions[key], batch))
        if any(e["type"] == "turn_completed" for e in batch["events"]):
            completed.add(key)
    elif key == "roots":
        for event in reply["batch"]["events"]:
            if event["type"] == "activity":
                listed.add(event["data"]["session_id"])
            elif event["type"] == "invalidate":
                listed.update(event["data"]["session_ids"])
    return len(completed) == 2 and listed.issuperset(sessions.values())


def test_multiplexes_sessions_and_list_and_ends_only_the_deleted_subscription() -> None:
    with (
        Provider(lambda _: text("socket answer")) as provider,
        Albedo(provider) as app,
        contextlib.closing(WebSocket(app)) as connection,
    ):
        sessions = {"left": app.session(), "right": app.session()}
        for key, session in sessions.items():
            connection.send(key=key, type="session", session_id=session, tail=0)
        connection.send(key="roots", type="sessions")
        initial = {}
        while len(initial) < 3:
            reply = connection.receive()
            assert "failure" not in reply, reply
            initial[reply["key"]] = reply["batch"]
        for key, session in sessions.items():
            assert initial[key]["snapshot"]["id"] == session
        assert [event["type"] for event in initial["roots"]["events"]] == [
            "ready",
            "reset",
        ]

        for key, session in sessions.items():
            app.prompt(session, f"question for {key}").close()
        observed: dict[str, list[str]] = {key: [] for key in sessions}
        completed: set[str] = set()
        listed: set[str] = set()

        until(
            connection,
            lambda reply: _record_multiplex_reply(
                app, reply, sessions, observed, completed, listed
            ),
        )
        assert observed == {key: [f"question for {key}"] for key in sessions}
        for session in sessions.values():
            app.idle(session)

        connection.send(key="left", type="stop")
        until(connection, lambda reply: reply == {"key": "left", "end": True})
        app.prompt(sessions["left"], "must not reach stopped subscription").close()
        app.idle(sessions["left"])
        app.prompt(sessions["right"], "right remains subscribed").close()
        until(
            connection,
            lambda reply: (
                reply.get("key") == "right"
                and "right remains subscribed"
                in user_texts(app, sessions["right"], reply["batch"])
            ),
            reject=("left",),
        )
        app.idle(sessions["right"])
        resource = f"/sessions/{sessions['right']}/configuration"
        with app.api(resource) as response:
            validator = response.getheader("ETag")
            response.read()
        app.api(
            resource.removesuffix("/configuration"),
            method="DELETE",
            headers={"If-Match": validator},
        ).close()
        until(
            connection,
            lambda reply: reply == {"key": "right", "end": True},
            reject=("left",),
        )
        connection.send(type="ping")
        until(
            connection,
            lambda reply: reply == {"type": "pong"},
            reject=("left", "right"),
        )


def test_upgrade_completes_exactly_when_the_contract_allows_it() -> None:
    outcomes: Counter[int] = Counter()
    with (
        Provider(lambda _: text("socket answer")) as provider,
        Albedo(
            provider,
            prepare=lambda app: app.env.update(
                ALBEDO_HTTP_ORIGINS=",".join(ALLOWED_ORIGINS)
            ),
        ) as app,
    ):
        token = app.connection["token"]

        @settings(max_examples=hypothesis_profiles.cases(60))
        @given(request=handshakes())
        # Shrunk counterexamples, each a fixed daemon bug.
        # bearer_scheme_case: `bearer <token>` was refused with 401.
        @example(request=Handshake(authorization="bearer {token}", key=NONCE))
        # websocket_version_8: mist upgraded any version.
        @example(request=Handshake(version="8", key=NONCE))
        # repeated_origin: mist kept the last Origin line, so two passed
        # as one allowed origin.
        @example(
            request=Handshake(
                authorization=None,
                origins=(ALLOWED_ORIGINS[0], ALLOWED_ORIGINS[0]),
                connection=None,
                key=NONCE,
            )
        )
        def upgrade(request: Handshake) -> None:
            outcomes[check_handshake(app, request.resolve(token))] += 1

        upgrade()
    if hypothesis_profiles.PROFILE == "gate":
        # The gate's seed must reach the upgrade and every refusal.
        assert set(outcomes) >= {101, 400, 401, 403, 405}, outcomes
