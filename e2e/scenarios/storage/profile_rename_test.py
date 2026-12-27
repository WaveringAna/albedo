"""Renaming a provider profile carries its key, the default and its sessions.

Sessions and transcript rows name the profile they ran under, and sealed
reasoning only replays to the profile that wrote it, so a rename that left any
of them behind would strand a session or silently drop its reasoning.

Which profile owns each row through renames, deletions, reused names and forks
is checked without a daemon by the identity model in
apps/albedo/test/albedo/records/history/profile_attribution_test.gleam, and the refused
renames by settings_refusal_test. This scenario keeps what only the daemon
wires: the settings patch reaching loaded sessions, the credential and the
default, and a restart.
"""

import json
from contextlib import ExitStack
from types import TracebackType
from typing import Any, Self

from harness import Albedo, Provider, Reply


def sealed_reply(sealed: str) -> Reply:
    return Reply(
        "raw",
        events=[
            {
                "type": "response.completed",
                "response": {
                    "id": "rename-response",
                    "status": "completed",
                    "output": [
                        {
                            "type": "reasoning",
                            "id": "rename-reasoning",
                            "summary": [],
                            "encrypted_content": sealed,
                        },
                        {
                            "type": "message",
                            "role": "assistant",
                            "content": [{"type": "output_text", "text": "done"}],
                        },
                    ],
                    "usage": {"input_tokens": 31, "output_tokens": 2},
                },
            }
        ],
    )


class Rename:
    def __enter__(self) -> Self:
        self.stack = ExitStack()
        try:
            self.provider = self.stack.enter_context(
                Provider(
                    lambda _request: sealed_reply(
                        f"sealed-{len(self.provider.requests)}"
                    )
                )
            )
            self.app = self.stack.enter_context(
                Albedo(self.provider, protocol="responses")
            )
            self.session = self.app.session()
            self.turn()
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

    def read(self, path: str) -> tuple[dict[str, Any], str]:
        with self.app.api(path) as response:
            return json.load(response), response.headers["ETag"]

    def patch(self, path: str, body: dict[str, Any]) -> dict[str, Any]:
        _, etag = self.read(path)
        with self.app.api(
            path, body, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response)

    def rename(
        self, renames: dict[str, str], profiles: dict[str, Any] | None = None
    ) -> dict[str, Any]:
        body: dict[str, Any] = {"renames": renames} | (
            {"profiles": profiles} if profiles else {}
        )
        return self.patch("/settings/providers", body)

    def turn(self) -> None:
        self.app.prompt(self.session, "think about it").close()
        self.app.idle(self.session)

    def replayed(self) -> set[str]:
        sent = self.provider.requests[-1]["request"]["input"]
        return {
            item["encrypted_content"] for item in sent if "encrypted_content" in item
        }


def test_a_renamed_profile_keeps_its_key_default_and_loaded_sessions() -> None:
    with Rename() as profiles:
        old = profiles.app.profile
        assert old is not None
        profiles.rename({old: "renamed"})

        providers, _ = profiles.read("/settings/providers")
        assert providers["default_profile"] == "renamed"
        assert old not in providers["profiles"]
        assert providers["profiles"]["renamed"]["has_key"]
        configuration, _ = profiles.read(f"/sessions/{profiles.session}/configuration")
        assert configuration["provider_profile"] == "renamed"

        profiles.turn()
        assert profiles.provider.requests[-1]["authorization"] == "Bearer fixture-key"
        assert profiles.replayed() == {"sealed-1"}

        # Reloaded from storage, the session keeps the new name and its rows
        # still replay to it.
        profiles.app.restart()
        profiles.turn()
        assert profiles.replayed() == {"sealed-1", "sealed-2"}
        configuration, _ = profiles.read(f"/sessions/{profiles.session}/configuration")
        assert configuration["provider_profile"] == "renamed"
