"""The `mcp.skills` binding: routes, arguments, records, sources, reserved name.

`list` and `read` ask the session's MCP route (`mcp.skills`,
`mcp.skill_read`) and, when the configured route does not know the server,
the editor's. A defect sends the wrong route or argument, drops the default
file or paging, stops at a configured route that does not know the server,
or lets a configured server named `skills` shadow the binding. The daemon's
side, discovery and the checks a read passes, belongs to
apps/albedo/test/albedo/assembly/composition/mcp/mcp_skills_test.gleam and
extensions/mcp/test/albedo_ext_mcp/skills_test.gleam.
"""

import asyncio
import sys
from pathlib import Path
from types import SimpleNamespace
from typing import Any, cast

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))
from albedo_api import HostError, PythonApi
from albedo_plugins import mcp as binding

SKILL = "skill://docs/atproto/SKILL.md"


def run(call: Any) -> Any:
    return asyncio.run(call)


class Stub:
    """The daemon's routes: `answers` by route, and a route in `unknown`
    refuses as a source that does not know the server does."""

    def __init__(
        self, answers: dict[str, object], unknown: tuple[str, ...] = ()
    ) -> None:
        self.answers = answers
        self.unknown = unknown
        self.calls: list[tuple[str, dict[str, object]]] = []

    async def __call__(self, route: str, args: dict[str, object]) -> object:
        self.calls.append((route, args))
        if route in self.unknown:
            raise HostError("not_found", f"unknown MCP server {args['server']}")
        return self.answers[route]


def test_a_read_asks_for_one_page_of_one_file_and_answers_a_record() -> None:
    page = {"skill": SKILL, "content": "---\nname: atproto\n", "files": ["SKILL.md"]}
    stub = Stub({"mcp.skill_read": page})
    read = run(binding.Mcp(stub, HostError).skills.read("docs", SKILL))
    assert stub.calls == [
        (
            "mcp.skill_read",
            {
                "server": "docs",
                "skill": SKILL,
                "file": "SKILL.md",
                "offset": 0,
                "limit": 16384,
                "revision": None,
            },
        )
    ]
    assert read.content == page["content"]
    assert read.files == ["SKILL.md"]


def test_an_editor_s_server_is_asked_when_the_configured_route_does_not_know_it() -> (
    None
):
    listed = {"skills": [{"uri": SKILL}], "next_cursor": None, "truncated": False}
    stub = Stub({"editor_mcp.skills": listed}, unknown=("mcp.skills",))
    page = run(binding.Mcp(stub, HostError).skills.list("docs", "next"))
    assert [route for route, _ in stub.calls] == ["mcp.skills", "editor_mcp.skills"]
    assert stub.calls[1][1] == {"server": "docs", "cursor": "next"}
    assert [skill.uri for skill in page.skills] == [SKILL]


def test_a_server_named_skills_does_not_shadow_the_binding() -> None:
    catalogue = [
        {
            "name": "skills/fetch",
            "server": "skills",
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
    assert isinstance(mcp.skills, binding.Skills)
