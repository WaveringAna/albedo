"""OAuth for an HTTP MCP server (MCP basic/authorization): a server that
answers 401 is saved and asks for a sign-in; the sign-in discovers the
authorization server, registers albedo, and trades a PKCE code bound to the
server's resource; tokens refresh before they expire and once after a 401; a
refused refresh asks for a new sign-in; a 403 insufficient_scope signs in
again with the wider scope; and a token type other than bearer is refused. The browser
is the test: it follows the
authorization server's redirect to the daemon's loopback callback.

The session starts with no servers. Saving, disabling and removing a server
must update the next turn without replacing its kernel or its warm prefix.
This is the one daemon scenario for a streamable HTTP MCP server: the
client's wire is
apps/albedo/test/albedo/assembly/composition/mcp_conformance_test.gleam,
and token storage and refresh validation are
extensions/mcp/test/albedo_ext_mcp/oauth/oauth_test.gleam. Only the assembled daemon
runs the login route, the loopback callback listener, and the session's calls
against one stored token. The second journey is an ACP editor's HTTP server:
the editor hears it needs a sign-in, the session route the web and the
terminal use starts one by the server's name, the adapter's `/mcp-sign-in`
starts it, and its tools join the session, which needs the adapter, the daemon
and the callback listener together."""

import contextlib
import hashlib
import json
import socket
import stat
import urllib.error
import urllib.request
from typing import Any, Literal, override
from urllib.parse import parse_qs, urlparse

import pytest

import wait
from fake_mcp_http_server import SCHEMA, Server
from fake_oauth_server import AuthServer
from harness import (
    Albedo,
    Provider,
    Reply,
    cell_output,
    mcp_call,
    mcp_operations,
    operation_id,
    python,
    system_prompt,
    text,
)
from scenario_support.acp_support import AcpClient

TOOLS = [
    {"name": name, "description": f"{name} one message", "inputSchema": SCHEMA}
    for name in ("echo", "admin")
]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    @override
    def redirect_request(self, *_args: Any, **_kwargs: Any) -> None:
        return None


def prepare(app: Albedo) -> None:
    app.write_extensions({"mcp": {"retryMs": 100}})


class Web:
    """The model calls `web/<tool>` once the session lists it."""

    def __init__(self, auth: AuthServer, server: Server) -> None:
        self.tool = "echo"
        self.live: Literal["open", "call", "remove"] | None = None
        self.auth = auth
        self.server = server
        self.provider: Provider
        self.app: Albedo
        self.session = ""

    def __call__(self, request: dict[str, Any]) -> Reply:
        called = any(
            item.get("type") == "function_call_output" for item in request["input"][-1:]
        )
        if self.live and not called:
            if self.live == "open":
                return python("print(os.getpid())")
            if self.live == "remove":
                self.patch({"live": None, "unused": None})
            return python(
                "print(os.getpid(), len(await mcp.tools('live')))\n"
                "try:\n"
                "    reply = await mcp.call('live/echo', message='hi')\n"
                "    print(reply.content[0].text)\n"
                "except McpError as error:\n"
                "    print(error.code)"
            )
        wanted = f"web/{self.tool}"
        if wanted in mcp_operations(request) and not called:
            return mcp_call(wanted, message="hi")
        return text("done")

    def settings(self) -> tuple[dict[str, Any], str]:
        with self.app.api("/settings/mcp") as response:
            return json.load(response), response.headers["ETag"]

    def auth_state(self) -> dict[str, Any]:
        return self.settings()[0]["definitions"]["web"]["auth"]

    def patch(self, definitions: dict[str, Any]) -> dict[str, Any]:
        _, etag = self.settings()
        with self.app.api(
            "/settings/mcp",
            {"definitions": definitions},
            method="PATCH",
            headers={"If-Match": etag},
        ) as response:
            return json.load(response)

    def set_mcp(self, *, enabled: bool) -> dict[str, Any]:
        route = f"/sessions/{self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        self.app.api(
            route,
            {"selection": {"extensions": {"mcp": enabled}}},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()
        with self.app.api(
            f"/sessions/{self.session}/reload", {"target": "session"}
        ) as response:
            return json.load(response)

    def reconnect(self) -> None:
        self.set_mcp(enabled=False)
        self.set_mcp(enabled=True)

    def turn(self, prompt: str) -> list[dict[str, Any]]:
        before = len(self.provider.requests)
        self.app.prompt(self.session, prompt).close()
        self.app.idle(self.session, timeout=60)
        return [entry["request"] for entry in self.provider.requests[before:]]

    def output(self, requests: list[dict[str, Any]]) -> Any:
        outputs = [
            item["output"]
            for item in requests[-1]["input"]
            if item.get("type") == "function_call_output"
        ]
        return cell_output(outputs[-1]) if outputs else None

    def sign_in(self) -> dict[str, str]:
        """Starts the sign-in, follows the authorization server's redirect to
        the daemon's callback as a browser would, and waits for it to end."""
        query, state, _ = self.browse()
        assert state["state"] == "complete", state
        return query

    def browse(self) -> tuple[dict[str, str], dict[str, Any], bytes]:
        """The authorize query, the sign-in's final state, and the callback
        page of a sign-in a browser follows to the end."""
        login = operation_id()
        with self.app.api(
            f"/auth/logins/{login}",
            {"provider": "mcp:web", "flow": "browser", "values": {}},
            method="PUT",
        ) as response:
            started = json.load(response)
        url = started["url"]
        opener = urllib.request.build_opener(NoRedirect)
        try:
            opener.open(url, timeout=10)
            pytest.fail("the authorization server did not redirect")
        except urllib.error.HTTPError as redirect:
            assert redirect.code == 302
            callback = redirect.headers["location"]
        assert callback.startswith("http://"), callback
        try:
            with urllib.request.build_opener().open(
                "http://" + callback.removeprefix("http://"), timeout=10
            ) as response:
                page = response.read()
        except urllib.error.HTTPError as failed:
            page = failed.read()
        last_state: dict[str, Any] = {}

        def settled() -> dict[str, Any] | None:
            nonlocal last_state
            with self.app.api(f"/auth/logins/{login}") as response:
                last_state = json.load(response)
            if last_state["state"] in ("waiting", "exchanging"):
                return None
            return last_state

        state = wait.wait_until(settled, 20, lambda: str(last_state), interval=0.05)
        query = {
            key: values[0] for key, values in parse_qs(urlparse(url).query).items()
        }
        return query, state, page

    def bearers(self) -> list[str | None]:
        return [entry["authorization"] for entry in self.server.seen]


def check_live_settings(web: Web, server: Server) -> None:
    web.live = "open"
    opening = web.turn("before adding live")
    before = opening[0]
    assert mcp_operations(before) == []
    pid = web.output(opening).strip()
    web.live = "call"
    definition = {"transport": "http", "url": server.url, "oauth": False}
    assert web.patch({"live": definition})["application"]["composition_changed"]
    web.patch({"live": {"enabled_tools": ["echo"]}})
    added = web.turn("call live")
    assert mcp_operations(added[0]) == ["live/echo"]
    assert system_prompt(added[0]) == system_prompt(before)
    assert web.output(added).startswith(f"{pid} 1\n")
    assert "echoed" in web.output(added)

    web.patch({"live": {"enabled": False}})
    disabled = web.turn("try live while disabled")
    assert web.output(disabled).splitlines() == [f"{pid} 0", "not_found"]
    web.patch({"live": {"enabled": True}})
    assert "echoed" in web.output(web.turn("live again"))

    web.patch({"unused": {**definition, "enabled": False}})
    with web.app.api("/settings/ui") as response:
        tools = json.load(response)["tools"]
        etag = response.headers["ETag"]
    web.app.api(
        "/settings/ui", {"tools": not tools}, method="PATCH", headers={"If-Match": etag}
    ).close()

    def connections() -> int:
        return sum(
            (entry["message"] or {}).get("method") == "initialize"
            for entry in server.seen
        )

    seen = connections()
    assert seen > 0
    # The running turn still calls the server after the settings save.
    web.live = "remove"
    assert "echoed" in web.output(web.turn("still connected"))
    assert connections() == seen

    web.live = "call"
    removed = web.turn("try live after removal")
    assert mcp_operations(removed[0]) == []
    assert web.output(removed).splitlines() == [f"{pid} 0", "not_found"]
    web.live = None


def test_sign_in_refresh_and_step_up() -> None:
    with contextlib.ExitStack() as stack:
        auth = AuthServer().start()
        stack.callback(auth.stop)
        server = Server(tools=TOOLS, oauth=auth).start()
        stack.callback(server.stop)
        web = Web(auth, server)
        web.provider = provider = stack.enter_context(Provider(web))
        web.app = app = stack.enter_context(
            Albedo(provider, protocol="responses", prepare=prepare)
        )
        web.session = app.session()
        live = Server().start()
        stack.callback(live.stop)
        check_live_settings(web, live)

        # A server that answers 401 is saved anyway, needing a sign-in.
        web.patch({"web": {"transport": "http", "url": web.server.url}})
        auth = web.auth_state()
        assert auth["state"] == "needs_sign_in", auth
        requests = web.turn("anything there?")
        assert mcp_operations(requests[0]) == []
        assert "needs the user to sign in" in json.dumps(requests[0])

        query = web.sign_in()
        assert query["code_challenge_method"] == "S256"
        assert query["resource"] == web.server.url
        assert query["scope"] == "read offline_access"
        registration = web.auth.requests("/register")[0]["body"]
        assert registration["application_type"] == "native"
        assert registration["redirect_uris"] == [query["redirect_uri"]]
        assert query["redirect_uri"].startswith("http://127.0.0.1:")
        exchange = web.auth.requests("/token")[0]["body"]
        assert exchange["resource"] == web.server.url
        auth = web.auth_state()
        assert (auth["state"], auth["account"], auth["client"]) == (
            "signed_in",
            "ana@example.com",
            "registered",
        )
        creds = json.loads((app.home / "creds.json").read_text())
        token = creds["mcp"]["web"]["oauth"]["access"]
        assert token not in json.dumps(web.settings()[0])

        # Signed in, the server's tools join and calls carry the token.
        web.reconnect()
        assert "echoed" in web.output(web.turn("echo"))
        assert web.bearers()[-1] == f"Bearer {token}"

        # A token about to expire is refreshed before it is sent (within the
        # 60s skew window, derived from the daemon-recorded expiry).
        creds["mcp"]["web"]["oauth"]["expires"] -= (
            int(web.auth.expires_in * 1000) - 30_000
        )
        (app.home / "creds.json").write_text(json.dumps(creds))
        seen = len(web.server.seen)
        assert "echoed" in web.output(web.turn("echo again"))
        assert len(web.auth.requests("/token")) == 2
        assert None not in web.bearers()[seen:]

        # A token the server refuses is refreshed once and the call retried.
        web.auth.revoke_access()
        assert "echoed" in web.output(web.turn("after revocation"))
        refreshes = [
            r
            for r in web.auth.requests("/token")
            if r["body"]["grant_type"] == "refresh_token"
        ]
        assert len(refreshes) == 2
        assert refreshes[-1]["body"]["resource"] == web.server.url

        # A wider scope is asked for with a new sign-in.
        web.tool = "admin"
        refused = web.output(web.turn("admin"))
        assert "wider access" in refused
        assert web.auth_state()["step_up"] == "read offline_access admin"
        assert web.sign_in()["scope"] == "read offline_access admin"
        assert "echoed" in web.output(web.turn("admin again"))
        assert web.auth_state()["step_up"] is None

        # A refused refresh needs a new sign-in instead of trying again.
        web.tool = "echo"
        web.auth.revoke_refresh()
        refused = web.output(web.turn("after the refresh token is gone"))
        assert "needs the user to sign in" in refused
        assert web.auth_state()["state"] == "needs_sign_in"
        tokens = len(web.auth.requests("/token"))
        web.output(web.turn("still signed out"))
        assert len(web.auth.requests("/token")) == tokens

        # Signing out drops the tokens and keeps the server.
        web.sign_in()
        web.patch({"web": {"secrets": {"oauth": None}}})
        auth = web.auth_state()
        assert (auth["state"], auth["account"]) == ("signed_out", None)
        creds = json.loads((app.home / "creds.json").read_text())
        assert "access" not in creds["mcp"]["web"]["oauth"]


def agent_text(client: AcpClient, session: str) -> str:
    return "".join(
        update.get("content", {}).get("text", "")
        for update in client.updates(session)
        if update["sessionUpdate"] == "agent_message_chunk"
    )


def follow(link: str) -> None:
    """Follows the authorization server's redirect to the daemon's loopback
    callback, as a browser would."""
    opener = urllib.request.build_opener(NoRedirect)
    try:
        opener.open(link, timeout=10)
        pytest.fail("the authorization server did not redirect")
    except urllib.error.HTTPError as redirect:
        assert redirect.code == 302
        callback = redirect.headers["location"]
    with opener.open(callback, timeout=10) as response:
        response.read()


def test_an_editor_server_signs_in_through_the_adapter() -> None:
    """An ACP editor's HTTP server that asks for OAuth: the editor hears it
    needs a sign-in, `/mcp-sign-in` answers with the authorization link, the
    browser's redirect to the daemon's callback signs in, the server's tools
    join the session, and `/mcp-sign-out` drops the sign-in again. Only the
    assembled system runs the adapter against the daemon's login route and
    callback listener for an overlay server; the sign-in's rules are
    extensions/mcp/test editor_oauth_test and the adapter's are
    cli/internal/acp sign_in_test."""
    with contextlib.ExitStack() as stack:
        auth = AuthServer().start()
        stack.callback(auth.stop)
        server = Server(tools=TOOLS, oauth=auth).start()
        stack.callback(server.stop)

        def model(request: dict[str, Any]) -> Reply:
            called = any(
                item.get("type") == "function_call_output"
                for item in request["input"][-1:]
            )
            if "web/echo" in mcp_operations(request) and not called:
                return mcp_call("web/echo", message="hi")
            return text("done")

        provider = stack.enter_context(Provider(model))
        app = stack.enter_context(
            Albedo(provider, protocol="responses", prepare=prepare)
        )
        client = AcpClient(app.daemon.env)
        stack.callback(client.kill)
        client.request("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
        supplied = {
            "type": "http",
            "name": "web",
            "url": server.url,
            "headers": [{"name": "X-Editor-Trace", "value": "editor-header-value"}],
        }
        session = client.request(
            "session/new",
            {"cwd": str(app.workspace), "mcpServers": [supplied]},
        ).response["result"]["sessionId"]

        # A new session's preparation warns at its first turn: the editor hears
        # that the server needs a sign-in, and how to start it, and so does the
        # model.
        client.request(
            "session/prompt",
            {"sessionId": session, "prompt": [{"type": "text", "text": "hello"}]},
            timeout=60,
        )
        assert "/mcp-sign-in web" in json.dumps(provider.requests[-1]["request"])
        client.wait_for(
            lambda: "/mcp-sign-in web" in agent_text(client, session),
            timeout=30,
            message="the editor to hear that its server needs a sign-in",
        )

        # The web and the terminal start the same sign-in by the server's
        # name, and the login names the server by its origin alone.
        origin = server.url.removesuffix("/mcp")
        login = operation_id()
        route = f"/sessions/{session}/acp-mcp-sign-ins/{login}"
        with app.api(route, {"server": "web"}, method="PUT") as response:
            assert response.status == 201
            started = json.load(response)
        assert started["provider"] == f"mcp-editor:{origin}", started
        assert started["url"].startswith(auth.issuer + "/"), started
        # The sign-in's identity and intent are checked before anything is
        # asked of the server: a repeated start answers the one already
        # started, and a malformed identity or the manual flow, which an
        # editor server's sign-in never offers, is refused, all without
        # discovery.
        metadata = "/.well-known/oauth-authorization-server"
        discovered = len(auth.requests(metadata))
        with app.api(route, {"server": "web"}, method="PUT") as response:
            assert response.status == 200
            assert json.load(response)["url"] == started["url"]
        for login_id, body in (
            ("not-an-id", {"server": "web"}),
            (operation_id(), {"server": "web", "flow": "manual"}),
        ):
            with pytest.raises(urllib.error.HTTPError) as refused:
                app.api(
                    f"/sessions/{session}/acp-mcp-sign-ins/{login_id}",
                    body,
                    method="PUT",
                ).close()
            assert refused.value.code == 400, login_id
        assert len(auth.requests(metadata)) == discovered
        with app.api(f"/auth/logins/{login}") as response:
            assert json.load(response)["provider"] == f"mcp-editor:{origin}"
        app.api(f"/auth/logins/{login}", method="DELETE").close()
        with pytest.raises(urllib.error.HTTPError) as refused:
            app.api(
                f"/sessions/{session}/acp-mcp-sign-ins/{operation_id()}",
                {"server": "elsewhere"},
                method="PUT",
            ).close()
        assert refused.value.code == 404
        assert json.load(refused.value)["code"] == "editor_mcp_server_unknown"

        # PUT /auth/logins never starts an editor server's sign-in: it refuses
        # before it asks anything of the URL the provider names.
        listener = socket.create_server(("127.0.0.1", 0))
        stack.callback(listener.close)
        listener.settimeout(0)
        named = f"http://127.0.0.1:{listener.getsockname()[1]}/mcp"
        with pytest.raises(urllib.error.HTTPError) as refused:
            app.api(
                f"/auth/logins/{operation_id()}",
                {"provider": "mcp-editor:" + named, "flow": "browser", "values": {}},
                method="PUT",
            ).close()
        assert refused.value.code == 409
        assert json.load(refused.value)["code"] == "sign_in_unavailable"
        with pytest.raises(BlockingIOError):
            listener.accept()

        before = len(agent_text(client, session))
        exchange = client.request(
            "session/prompt",
            {
                "sessionId": session,
                "prompt": [{"type": "text", "text": "/mcp-sign-in"}],
            },
            timeout=60,
        )
        assert exchange.response["result"]["stopReason"] == "end_turn", exchange
        answer = agent_text(client, session)[before:]
        assert origin in answer, answer
        link = next(
            word for word in answer.split() if word.startswith(auth.issuer + "/")
        )
        follow(link)

        def signed_in() -> dict[str, Any] | None:
            with app.api(f"/sessions/{session}?tail=0") as response:
                servers = json.load(response)["acp"]["mcp_servers"]
            web = next(entry for entry in servers if entry["name"] == "web")
            if web["auth"]["state"] == "signed_in":
                return web
            return None

        web = client.wait_for(signed_in, timeout=30, message="the sign-in")
        assert web["origin"] == origin
        assert web["auth"]["issuer"] == auth.issuer
        assert f"for workspace {web['auth']['workspace']}" in answer, answer
        creds = (app.home / "creds.json").read_text()
        # The sign-in and its login record stay the owner's alone.
        for private in ("creds.json", "oauth-logins.json"):
            assert stat.S_IMODE((app.home / private).stat().st_mode) == 0o600
        # One sign-in per workspace and canonical URL (oauth_store.editor_key).
        identity = f"{web['auth']['workspace']}\n{server.url.rstrip('/')}"
        key = hashlib.sha256(identity.encode()).hexdigest()
        entry = json.loads(creds)["mcp_editor"][key]
        assert (entry["state"], entry["resource"]) == ("signed_in", server.url)
        assert "editor-header-value" not in creds

        # The next turn wakes the session's watcher, which finds the server
        # open and refreshes the session after the turn ends; once that
        # preparation reports the server open, its tools are there and its
        # calls carry the token.
        def opened() -> dict[str, Any] | None:
            with app.api(f"/sessions/{session}?tail=0") as response:
                servers = json.load(response)["acp"]["mcp_servers"]
            web = next(entry for entry in servers if entry["name"] == "web")
            return web if web["availability"]["state"] == "open" else None

        def say(words: str) -> None:
            client.request(
                "session/prompt",
                {"sessionId": session, "prompt": [{"type": "text", "text": words}]},
                timeout=60,
            )

        say("wake")
        client.wait_for(opened, timeout=30, message="the refresh")
        before = len(provider.requests)
        say("echo")
        assert "web/echo" in mcp_operations(provider.requests[before]["request"])
        assert "echoed" in json.dumps(provider.requests[-1]["request"]["input"][-1:])
        assert server.seen[-1]["authorization"] == f"Bearer {entry['access']}"
        told = json.dumps(client.messages())
        assert entry["access"] not in told
        assert entry["refresh"] not in told

        # /mcp-sign-out drops the workspace's sign-in, and the editor hears
        # which workspace lost it.
        before = len(agent_text(client, session))
        exchange = client.request(
            "session/prompt",
            {
                "sessionId": session,
                "prompt": [{"type": "text", "text": "/mcp-sign-out web"}],
            },
            timeout=60,
        )
        assert exchange.response["result"]["stopReason"] == "end_turn", exchange
        answer = agent_text(client, session)[before:]
        assert f"for workspace {web['auth']['workspace']}" in answer, answer
        assert signed_in() is None
