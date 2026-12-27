"""The webhook intake listener in the assembled daemon.

The defect class: the daemon's boot binds no intake, binds the default port
someone else holds instead of walking up past it, advertises a delivery url
on a port it does not hold, serves its other routes on the intake, or files a
signed delivery that never wakes its session, or wakes it twice. The intake is
a second listener the daemon opens at boot, so only a real daemon on a real
port shows it. Signature, idempotency and receipt rules are modelled in
apps/albedo/test/albedo/assembly/composition/messaging/webhook_ledger_model_test.gleam,
intake
gating in webhooks_test.gleam beside it, and secret storage in
extensions/webhooks/test.
"""

import contextlib
import hashlib
import hmac
import json
import random
import socket
import urllib.error
import urllib.request
from typing import Any

import pytest

from harness import Albedo, Provider, text, wait_until


def test_a_delivery_through_a_walked_up_intake_wakes_its_session_once() -> None:
    # The daemon boots with its intake port held by a foreign socket. Every
    # test daemon takes webhook deliveries by default.
    held = held_run_below_a_free_port()
    taken = held[0].getsockname()[1]
    with contextlib.ExitStack() as stack:
        for sock in held:
            stack.callback(sock.close)
        provider = stack.enter_context(Provider(lambda _request: text("acknowledged")))
        app = stack.enter_context(
            Albedo(
                provider,
                protocol="responses",
                prepare=lambda app: app.env.update(ALBEDO_WEBHOOK_PORT=str(taken)),
            )
        )
        intake_port = app.connection["webhook_port"]
        assert intake_port == taken + len(held)
        session = app.session()
        name = f"walk-up-{provider.route}"
        with app.api(
            "/extensions/webhooks/hooks",
            {"name": name, "session_id": session},
        ) as response:
            created = json.load(response)
        hook, secret = created["resource"]["value"], created["secret"]
        hook_route = f"/extensions/webhooks/hooks/{hook['id']}"
        path = hook_route + "/deliveries"
        body = b'{"status":"down"}'
        signature = (
            "sha256=" + hmac.new(secret.encode(), body, hashlib.sha256).hexdigest()
        )

        def deliver(port: int) -> Any:
            # Sent the way a proxy forwards it, under the proxy's own Host:
            # the signature admits a delivery, not the Host.
            request = urllib.request.Request(
                f"http://127.0.0.1:{port}{path}",
                data=body,
                headers={
                    "Host": "relay.tailnet.example:8089",
                    "X-Albedo-Signature": signature,
                    "X-Albedo-Event-Id": "alert-1",
                },
            )
            return urllib.request.build_opener().open(request, timeout=25)

        with app.api(f"/extensions/webhooks/hooks?session_id={session}") as response:
            listed = json.load(response)["items"]
        assert [item["delivery_url"] for item in listed] == [
            f"http://127.0.0.1:{intake_port}{path}"
        ]
        with deliver(intake_port) as response:
            assert response.status == 202
            delivery = json.load(response)["delivery_id"]
        with deliver(intake_port) as response:
            assert json.load(response)["delivery_id"] == delivery
        with pytest.raises(urllib.error.HTTPError) as refused:
            urllib.request.urlopen(
                f"http://127.0.0.1:{intake_port}{hook_route}", timeout=25
            )
        assert refused.value.code == 404
        for sock in held:
            sock.close()
        with pytest.raises(urllib.error.URLError) as unbound:
            deliver(taken)
        assert isinstance(unbound.value.reason, ConnectionRefusedError)

        wait_until(lambda: provider.requests, 40, "the delivery woke nothing")
        app.idle(session, timeout=40)
        assert len(provider.requests) == 1
        assert name in json.dumps(provider.requests[0])


def _reserve_run(first: int, length: int) -> list[socket.socket]:
    with contextlib.ExitStack() as stack:
        held = [stack.enter_context(socket.socket()) for _ in range(length)]
        for sock, port in zip(held, range(first, first + length), strict=True):
            sock.bind(("127.0.0.1", port))
            sock.listen()
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", first + length))
        stack.pop_all()
        return held


def held_run_below_a_free_port(length: int = 3) -> list[socket.socket]:
    """Listening sockets on `length` consecutive ports below the OS's
    ephemeral range, where daemons on port 0 never land, with the next port
    up free: a daemon told to start at the first must walk up past them all."""
    for _ in range(50):
        first = random.randrange(20_000, 30_000)
        try:
            return _reserve_run(first, length)
        except OSError:
            continue
    raise AssertionError("no free run of ports")
