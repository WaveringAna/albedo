"""The daemon's listener admits extension routes as it admits its own: a
request without the daemon's token is refused before the extension sees it,
and a body over the route's declared limit is refused before it is read.

That admission lives in the listener (`lifecycle/server.gleam`), so only a
real daemon over HTTP has it. Representation, query, and body validation
after admission are `albedo_sdk/http_api`'s, tested in its package.
"""

import urllib.error
from urllib.parse import urlencode

import pytest

from harness import Albedo, Provider, text


def test_extension_routes_require_the_token_and_their_body_limit() -> None:
    with Provider(lambda _: text("unused")) as provider, Albedo(provider) as app:
        workspace = urlencode({"workspace": str(app.workspace)})
        session = app.session()
        routes = [
            (f"/extensions/work/items?{workspace}", 65_536),
            (f"/extensions/schedule/jobs?session_id={session}", 65_536),
            (f"/extensions/run/sessions/{session}/jobs", 1024),
            ("/extensions/web-search/providers", 4096),
            ("/extensions/ask/attention", 4096),
        ]
        for route, body_limit in routes:
            with pytest.raises(urllib.error.HTTPError) as caught:
                app.api(route, headers={"Authorization": "Bearer invalid"})
            assert caught.value.code == 401, route
            with pytest.raises(urllib.error.HTTPError) as caught:
                app.api(route, {"title": "x" * body_limit}, method="POST")
            assert caught.value.code == 413, route
