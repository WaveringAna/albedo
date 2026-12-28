"""A settings save reaches loaded sessions only by the paths settings.md names.

Saving, refusing and recovering the settings documents is checked without a
daemon in apps/albedo/test/albedo/platform/settings (settings_model_test,
settings_refusal_test, settings_update_test). This scenario keeps the wiring
from a save to the runtime's sessions, their catalogs and their next request.
"""

import json
import urllib.error
from contextlib import ExitStack
from pathlib import Path
from types import TracebackType
from typing import Any, Self

import pytest

from harness import Albedo, Provider, text


class Settings:
    def __enter__(self) -> Self:
        self.stack = ExitStack()
        try:
            self.provider = self.stack.enter_context(
                Provider(lambda _request: text("ok"))
            )
            self.app = self.stack.enter_context(Albedo(self.provider))
            self.session = self.app.session()
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.stack.__exit__(exc_type, exc, tb)

    def read(self, path: str) -> dict[str, Any]:
        with self.app.api(path) as response:
            return json.load(response)

    def patch(
        self, group: str, fields: dict[str, Any], *, etag: str | None = None
    ) -> dict[str, Any]:
        route = "/settings/" + group
        if etag is None:
            with self.app.api(route) as response:
                json.load(response)
                etag = response.headers["ETag"]
        with self.app.api(
            route, fields, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response)

    def change(
        self, fields: dict[str, Any], session: str | None = None
    ) -> dict[str, Any]:
        route = f"/sessions/{session or self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        with self.app.api(
            route, fields, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response)

    def discovery(
        self, session: str | None = None, kind: str | None = None
    ) -> dict[str, Any]:
        # One section is one page here; the whole discovery is longer than one.
        query = f"?kind={kind}" if kind else ""
        return self.read(f"/sessions/{session or self.session}/catalog{query}")[
            "discovery"
        ]

    def commands(self) -> list[dict[str, Any]]:
        return self.read(f"/sessions/{self.session}/catalog")["loaded"]["commands"]

    def choice(
        self,
        name: str,
        *,
        kind: str = "instructions",
        enabled: bool | None = False,
        global_default: bool = False,
    ) -> dict[str, Any]:
        catalog = self.discovery(kind=kind)
        row = next(
            row for row in catalog["candidates"] if row["preference_key"] == name
        )
        if global_default:
            return self.patch(
                "capabilities",
                {
                    "catalog_session_id": self.session,
                    "catalog_revision": catalog["revision"],
                    "choices": {row["id"]: enabled},
                },
            )
        return self.change(
            {
                "catalog_revision": catalog["revision"],
                "selection": {kind: {row["id"]: enabled}},
            }
        )

    def reload(self, *, session: str | None = None) -> dict[str, Any]:
        with self.app.api(
            f"/sessions/{session or self.session}/reload", {"target": "session"}
        ) as response:
            return json.load(response)

    def turn(
        self, prompt: str = "inspect settings", *, session: str | None = None
    ) -> str:
        self.app.prompt(session or self.session, prompt).close()
        self.app.idle(session or self.session)
        return json.dumps(self.provider.requests[-1]["request"])

    def write_skill(self, name: str, description: str) -> Path:
        path = self.app.workspace / ".albedo" / "skills" / name / "SKILL.md"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"---\nname: {name}\ndescription: {description}\n---\nbody\n")
        return path


def test_a_settings_save_reaches_sessions() -> None:
    """A save reaches loaded sessions only by the paths settings.md names:
    a declared setting at the session's next request, and a composition
    or capability change once the session reloads, which the needs-reload
    listing asks for. Nothing a save changes prepares a session."""
    with Settings() as settings:
        instruction, skill = "CAPABILITY_INSTRUCTION_MARKER", "CAPABILITY_SKILL_MARKER"
        (settings.app.workspace / "AGENTS.md").write_text(instruction)
        settings.write_skill("preference-demo", skill)
        # More loaded sessions than one observation window, so the listing
        # gathers several windows.
        sessions = [settings.session] + [settings.app.session() for _ in range(3)]
        contexts = [settings.turn(session=session) for session in sessions]
        assert instruction in contexts[0]
        assert skill in contexts[0]
        before = settings.read(f"/sessions/{settings.session}")

        def pending() -> set[str]:
            return {
                row["id"]
                for row in settings.read("/sessions?needs_reload=true")["items"]
            }

        def commands() -> set[str]:
            return {row["slash_name"] for row in settings.commands()}

        # A group that never feeds composition reports no change.
        ui = settings.patch("ui", {"thinking": False})
        assert not ui["application"]["composition_changed"]
        assert "needs_reload_count" not in ui["application"]
        assert pending() == set()

        # OpenAPI integers also accept JSON numbers with a zero fractional part.
        models = settings.patch("models", {"compact_at": {"test-model": 8192.0}})
        assert models["resource"]["value"]["compact_at"]["test-model"] == 8192

        # A refused default saves nothing.
        extension_file = settings.app.home / "extensions.json"
        before_bytes = extension_file.read_bytes()
        with pytest.raises(urllib.error.HTTPError) as conflict:
            settings.patch(
                "extensions", {"defaults": {"coding-lcm": True, "rolling": True}}
            )
        assert conflict.value.code == 400
        assert json.load(conflict.value)["code"] == "selection_conflict"
        assert extension_file.read_bytes() == before_bytes

        # A default every session inherits changes the inventory and the
        # desired composition, and lists the sessions behind it when asked,
        # but prepares or reconfigures none of them.
        extensions = settings.patch("extensions", {"defaults": {"view": True}})
        assert extensions["application"]["composition_changed"]
        inventory = settings.read("/settings/extensions")["inventory"]
        assert next(item for item in inventory if item["id"] == "view")["enabled"]
        after = settings.read(f"/sessions/{settings.session}")
        assert before["configuration_etag"] == after["configuration_etag"]
        assert before["kernel"] == after["kernel"]
        assert pending() == set(sessions)
        # A reload brings one session up to date; the rest stay listed.
        settings.reload(session=sessions[0])
        assert pending() == set(sessions[1:])

        # A capability default reaches the sessions created after it.
        settings.choice("project:AGENTS.md", global_default=True)
        settings.choice("preference-demo", kind="skills", global_default=True)
        disabled = settings.app.session()
        context = settings.turn(session=disabled)
        assert instruction not in context
        assert skill not in context

        # A session's own choice leaves its prepared commands alone until it
        # reloads.
        settings.choice("preference-demo", kind="skills", enabled=False)
        assert "/preference-demo" in commands()
        assert settings.reload()["session"]["state"] == "applied"
        assert "/preference-demo" not in commands()
        settings.choice("project:AGENTS.md", enabled=True)
        settings.choice("preference-demo", kind="skills", enabled=True)
        settings.reload()
        context = settings.turn()
        assert instruction in context
        assert skill in context
        assert "/preference-demo" in commands()
        # A null choice inherits the default again, and reaches only this
        # session.
        settings.choice("preference-demo", kind="skills", enabled=None)
        settings.reload()
        assert "/preference-demo" not in commands()
        assert skill not in settings.turn(session=disabled)
        # As a merge patch, an empty map keeps every choice of its kind and a
        # null one clears them.
        route = f"/sessions/{settings.session}/configuration"
        settings.choice("preference-demo", kind="skills", enabled=True)
        for patch, left in (({}, 1), (None, 0)):
            settings.change(
                {
                    "selection": {"skills": patch},
                    "catalog_revision": settings.discovery()["revision"],
                }
            )
            assert len(settings.read(route)["selection"]["skills"]) == left

        # A declared setting reaches a loaded session at its next request,
        # without a reload.
        saved = settings.patch(
            "extension_settings",
            {"values": {"rolling": {"contextWindowTokens": 120000.0}}},
        )
        assert not saved["application"]["composition_changed"]
        settings.turn()
        compaction = settings.read(f"/sessions/{settings.session}/context")[
            "compaction"
        ]
        assert compaction["input_limit_tokens"] == 120000
