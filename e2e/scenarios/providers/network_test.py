"""Outbound routes through the `network` settings section: a provider call goes
through the proxy its service resolves to, and fails rather than go direct.

Which route a service resolves to is checked in
apps/albedo/test/albedo/platform/network/route_test.gleam."""

import urllib.parse
from contextlib import closing

from harness import Albedo, Provider, text
from scenario_support.network_support import TunnelProxy, patch_network


def test_a_refusing_proxy_never_falls_back_to_a_direct_call() -> None:
    # The provider is served from its own address, which a proxy reaches
    # without resolving names itself.
    host = "127.0.0.1"
    reply = Provider(lambda _request: text("routed"))
    origin = urllib.parse.urlsplit(reply.url)
    profile = {
        "extension": "openai",
        "baseUrl": reply.url.replace("127.0.0.1", host),
        "apiKey": "fixture-key",
        "model": "fixture-model",
        "protocol": "responses",
    }
    with (
        reply as provider,
        Albedo(provider, providers={"fixture": profile}) as app,
        closing(
            TunnelProxy("http", targets={host: ("127.0.0.1", origin.port)})
        ) as connect,
    ):
        session = app.session()
        connect.reject = True
        patch_network(
            app,
            {"proxies": {"connect": connect.url}, "services": {"openai": "connect"}},
        )
        app.prompt(session, "hello").close()
        # Retried attempts all go to the proxy; none reach the origin.
        connect.wait_for_requests(2)
        assert provider.requests == []
        connect.reject = False
        app.idle(session, timeout=60)
        assert "routed" in str(app.history(session))
        assert provider.requests
