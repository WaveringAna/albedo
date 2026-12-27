"""Subscription image generation through the assembled daemon.

The defect class: the kernel's imagegen binding, the imagegen admission, the
codex driver and the stored ChatGPT sign-in fail to join, so a generation
sends the wrong request upstream, publishes or previews something other than
the image it got back, loses the request id of a refusal, or sends a paid
request twice. The request starts in a real kernel and its image comes back
across the kernel link, so only the assembled system shows the whole path.
The admission's lifecycle (cancellation, reloads, leases) is tested in
extensions/imagegen/test, argument checks and publication in
test/harness/plugins/imagegen_plugin_test.py, and driver choice in
apps/albedo/test/albedo/assembly/composition/resources/imagegen_plugin_test.gleam.
"""

import base64
import contextlib
import json
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    latest_user,
    python,
    text,
)
from scenario_support._imagegen_support import ImageService, png


class Images:
    """A test's fake image service, its scripted model, and its session."""

    def __init__(self, service: ImageService) -> None:
        self.service = service
        self.code = ""
        self.pending_cell = False
        self.app: Albedo
        self.session = ""

    def __call__(self, request: dict[str, Any]) -> Reply:
        if (
            self.pending_cell
            and request["messages"][-1].get("role") == "user"
            and latest_user(request).startswith("run image cell")
        ):
            self.pending_cell = False
            return python(self.code)
        return text("done")

    def prepare(self, app: Albedo) -> None:
        app.env["ALBEDO_TEST_CODEX_IMAGE_ENDPOINT"] = self.service.url
        app.store_secrets(
            "accounts",
            {
                "openai-codex": {
                    "type": "oauth",
                    "access": "image-fixture-access",
                    "refresh": "never-refresh-fixture",
                    "expires": 9_999_999_999_999,
                    "accountId": "image-fixture-account",
                    "email": "image@example.invalid",
                }
            },
        )

    def select_extensions(
        self, choices: dict[str, bool], session: str | None = None
    ) -> dict[str, Any]:
        route = f"/sessions/{session or self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        with self.app.api(
            route,
            {"selection": {"extensions": choices}},
            method="PATCH",
            headers={"If-Match": etag},
        ) as response:
            return json.load(response)

    def reload(self, session: str | None = None) -> None:
        with self.app.api(
            f"/sessions/{session or self.session}/reload", {"target": "session"}
        ) as response:
            result = json.load(response)
        assert result["session"]["state"] == "applied", result

    def cell(self, code: str, session: str | None = None) -> tuple[str, dict[str, Any]]:
        self.code = code
        self.pending_cell = True
        session = session or self.session
        before = sum(
            item["kind"] == "tool" for item in self.app.history(session)["items"]
        )
        self.app.prompt(session, "run image cell").close()
        self.app.idle(session)
        tools = [
            item
            for item in self.app.history(session)["items"]
            if item["kind"] == "tool"
        ]
        assert len(tools) == before + 1, "script did not execute exactly one new cell"
        tool = tools[-1]
        result = next(
            json.loads(part["value"])
            for part in tool["content"]
            if part["kind"] == "json" and part["field"] == "result"
        )
        assert result["status"] == "ok", result
        return result["output"].strip(), tool

    def refused(self, expression: str, session: str | None = None) -> str:
        output, _ = self.cell(
            f"""try:
    await {expression}
except Exception as error:
    print(type(error).__name__, str(error))
else:
    raise AssertionError('image generation unexpectedly succeeded')
""",
            session,
        )
        return output


def test_a_generation_reaches_codex_once_and_publishes_its_image() -> None:
    with contextlib.closing(ImageService()) as service:
        images = Images(service)
        with (
            Provider(images) as provider,
            Albedo(provider, prepare=images.prepare) as app,
        ):
            images.app = app
            images.session = app.session()
            images.select_extensions({"imagegen": True})
            images.reload()
            # Large enough that its preview nears the kernel link's frame limit.
            images.service.image = png(1200, 1200, noise=True)
            assert len(images.service.image) > 4 * 1024 * 1024
            images.service.body = {
                "data": [
                    {
                        "b64_json": base64.b64encode(images.service.image).decode(),
                        "generation_id": "generation-fixture",
                    }
                ]
            }
            local = app.workspace / "reference.png"
            local.write_bytes(png(2, 4))
            output, tool = images.cell(
                "r = await imagegen.generate('repaint it amber', "
                f"references=[{str(local)!r}], transparent_background=True)\n"
                "print(json.dumps(r))\nshow_image(r.path)"
            )
            result = json.loads(output)
            assert Path(result["path"]).read_bytes() == images.service.image
            assert (
                result["mime_type"],
                result["width"],
                result["height"],
                result["bytes"],
            ) == ("image/png", 1200, 1200, len(images.service.image))
            assert result["request_id"] == "request-fixture"
            assert result["generation_id"] == "generation-fixture"
            assert any(part["kind"] == "image" for part in tool["content"]), tool
            [request] = images.service.requests
            assert request["path"] == "/backend-api/codex/images/edits"
            assert (
                request["headers"].get("authorization") == "Bearer image-fixture-access"
            )
            assert (
                request["headers"].get("chatgpt-account-id") == "image-fixture-account"
            )
            assert request["body"]["prompt"] == "repaint it amber"
            assert request["body"]["background"] == "transparent"
            assert request["body"]["images"] == [
                {
                    "image_url": "data:image/png;base64,"
                    + base64.b64encode(local.read_bytes()).decode()
                }
            ]

            # A refusal keeps its status and request id, and is not retried.
            images.service.status = 401
            images.service.body = {"error": {"message": "fixture refusal"}}
            output = images.refused("imagegen.generate('one request only')")
            assert "401" in output
            assert "request-fixture" in output
            assert len(images.service.requests) == 2

            # A request whose outcome is unknown is never sent again, by the
            # binding or by a later turn.
            images.service.drop = True
            images.refused("imagegen.generate('accepted but outcome unknown')")
            assert len(images.service.requests) == 3
            app.prompt(images.session, "continue without generating").close()
            app.idle(images.session)
            assert len(images.service.requests) == 3
