"""The `mcp.resources` binding: routes, arguments, page records, reserved name;
and how it and `mcp.channels` ask the configured and the editor's routes.

`list` and `templates` ask the session's own MCP route for one page
(`mcp.resources`, `mcp.resource_templates`) with the cursor as given;
`subscribe`, `unsubscribe`, and `subscriptions` map to the daemon's
`mcp_resources` routes. A defect sends the wrong route or argument, rewrites
the cursor, answers something other than a bool from `unsubscribe`, lets the
host's failure escape as something other than the host's error, or lets a
configured server named `resources` shadow the binding. A stub host reaches
all of it; the routes, the store, the listeners, and the wake belong to the
in-process tests (subscription_routes_test and mcp_resources_ledger_test
under apps/albedo/test/albedo/assembly/composition/mcp, and extensions/mcp/test).
"""

import asyncio
import sys
from dataclasses import dataclass, field
from pathlib import Path
from types import SimpleNamespace
from typing import Any, cast

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))
from albedo_api import HostError, PythonApi
from albedo_plugins import mcp as binding


@dataclass
class Stub:
    """The daemon's routes, answering `answers` and keeping every call. A
    route in `refusing` fails with that code, and one under `absent` as a
    session without its extension does; by default the session has no
    editor's subscription routes."""

    answers: dict[str, object] = field(default_factory=dict)
    failing: str | None = None
    refusing: dict[str, str] = field(default_factory=dict)
    absent: tuple[str, ...] = ("editor_mcp_channels", "editor_mcp_resources")
    calls: list[tuple[str, dict[str, object]]] = field(default_factory=list)

    async def __call__(self, route: str, args: dict[str, object]) -> object:
        self.calls.append((route, args))
        if route == self.failing or route.split(".", 1)[0] in self.absent:
            raise HostError("unavailable", f"{route} is unavailable")
        if route in self.refusing:
            raise HostError(self.refusing[route], f"{route} refused")
        return self.answers.get(route, {})


URI = "file:///project/config.json"

SUBSCRIPTION = {
    "server": "docs",
    "uri": URI,
    "status": "listening",
    "detail": None,
    "created_at": 1796678773497,
}


def run(call: Any) -> Any:
    return asyncio.run(call)


def test_a_page_is_asked_of_the_session_s_route_and_read_as_a_record() -> None:
    stub = Stub()
    resources = binding.Mcp(stub, HostError).resources
    stub.answers["mcp.resources"] = {
        "resources": [{"uri": "file:///a", "mimeType": "text/plain"}],
        "next_cursor": "",
        "truncated": False,
    }
    # An empty cursor is a cursor, sent and answered as it came.
    page = run(resources.list("docs", ""))
    assert stub.calls == [("mcp.resources", {"server": "docs", "cursor": ""})]
    assert [item.uri for item in page.resources] == ["file:///a"]
    assert page.resources[0].mimeType == "text/plain"
    assert page.next_cursor == ""
    assert not page.truncated


def test_templates_page_their_own_route_from_the_first_page() -> None:
    stub = Stub()
    resources = binding.Mcp(stub, HostError).resources
    stub.answers["mcp.resource_templates"] = {
        "templates": [{"uriTemplate": "file:///{path}"}],
        "next_cursor": None,
        "truncated": False,
    }
    page = run(resources.templates("docs"))
    assert stub.calls == [
        ("mcp.resource_templates", {"server": "docs", "cursor": None})
    ]
    assert page.templates[0].uriTemplate == "file:///{path}"
    assert page.next_cursor is None


def test_subscriptions_map_to_their_routes() -> None:
    stub = Stub()
    resources = binding.Mcp(stub, HostError).resources
    stub.answers["mcp_resources.subscribe"] = SUBSCRIPTION
    stub.answers["mcp_resources.subscriptions"] = [SUBSCRIPTION]
    # The signature promises a bool, not whatever the host answered.
    stub.answers["mcp_resources.unsubscribe"] = 1
    subscribed = run(resources.subscribe("docs", URI))
    listed = run(resources.subscriptions())
    assert run(resources.unsubscribe("docs", URI)) is True
    # A session without the editor's routes is asked on them and skips them.
    assert stub.calls == [
        ("mcp_resources.subscribe", {"server": "docs", "uri": URI}),
        ("mcp_resources.subscriptions", {}),
        ("editor_mcp_resources.subscriptions", {}),
        ("mcp_resources.unsubscribe", {"server": "docs", "uri": URI}),
        ("editor_mcp_resources.unsubscribe", {"server": "docs", "uri": URI}),
    ]
    assert subscribed.status == "listening"
    assert [row.uri for row in listed] == [URI]


def test_a_server_the_configured_route_does_not_know_is_asked_of_the_editors() -> None:
    stub = Stub(absent=())
    mcp = binding.Mcp(stub, HostError)
    editors = {**SUBSCRIPTION, "origin": "editor"}
    stub.refusing["mcp_resources.subscribe"] = "not_found"
    stub.answers["editor_mcp_resources.subscribe"] = editors
    assert run(mcp.resources.subscribe("docs", URI)).origin == "editor"
    stub.refusing["mcp_channels.subscribe"] = "not_found"
    stub.answers["editor_mcp_channels.subscribe"] = {"server": "chat", **editors}
    assert run(mcp.channels.subscribe("chat")).origin == "editor"
    stub.answers["mcp_channels.subscriptions"] = []
    stub.answers["editor_mcp_channels.subscriptions"] = [editors]
    assert [row.origin for row in run(mcp.channels.subscriptions())] == ["editor"]
    stub.answers["mcp_channels.unsubscribe"] = False
    stub.answers["editor_mcp_channels.unsubscribe"] = True
    assert run(mcp.channels.unsubscribe("chat")) is True
    # Neither route knowing the name is the configured route's refusal.
    stub.refusing["editor_mcp_channels.subscribe"] = "not_found"
    with pytest.raises(HostError) as refused:
        run(mcp.channels.subscribe("nobody"))
    assert refused.value.code == "not_found"


def test_a_host_failure_arrives_as_its_error() -> None:
    stub = Stub(failing="mcp_resources.subscribe")
    resources = binding.Mcp(stub, HostError).resources
    with pytest.raises(HostError) as refused:
        run(resources.subscribe("docs", "file:///a"))
    assert refused.value.code == "unavailable"


def test_a_server_named_resources_does_not_shadow_the_binding() -> None:
    catalogue = [
        {
            "name": "resources/fetch",
            "server": "resources",
            "kind": "tool",
            "tool": "fetch",
            "description": "",
            "parameters": {"type": "object"},
        }
    ]
    stub = Stub(
        {
            "mcp.list": {"operations": catalogue, "next": None},
            "editor_mcp.list": {"operations": [], "next": None},
        }
    )
    namespace = SimpleNamespace(
        host=stub,
        host_now=lambda route, args: binding._finished(stub(route, args)),
        namespace={},
        bounded=lambda call, seconds: asyncio.wait_for(call(), seconds),
        on_event=lambda *_: None,
        on_shutdown=lambda _: None,
        owns_resources=lambda _: None,
    )
    mcp = run(binding.setup(cast("PythonApi", namespace)))["mcp"]
    assert isinstance(mcp.resources, binding.Resources)
