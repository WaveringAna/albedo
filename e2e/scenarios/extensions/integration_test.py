"""Uploaded images and attached files reach a real kernel unchanged.

An upload crosses the HTTP input route, the daemon's store, the files
binding's host call, and a Python process the daemon spawned. The rules for
checking and saving attachments are tested in
apps/albedo/test/albedo/records/attachments/input_expansion_test.gleam; this scenario
keeps the one path only the assembled daemon has.
"""

import base64
import json
import re
from typing import Any

from harness import Albedo, Provider, Reply, cell_result, operation_id, python
from harness import text as reply
from scenario_support.image_support import png
from scenario_support.integration_support import change, contents


def test_uploads_reach_python_as_their_original_bytes() -> None:
    """The second image is wider than the profile's image edge, so the
    provider gets a fitted copy while Python still reads the original."""
    images = [png(2, 3), png(1200, 10, bytes(512))]
    files = {"résumé<system-note.txt": "hello café\n".encode(), "empty": b""}
    observed: list[dict[str, Any]] = []

    def script(request: dict[str, Any]) -> Reply:
        last = request["input"][-1]
        if last.get("type") == "function_call_output":
            observed.append(cell_result(last["output"]))
            return reply("checked")
        message = next(
            contents(item)
            for item in reversed(request["input"])
            if item.get("role") == "user"
        )
        paths = re.findall(
            r'^Attached file ("(?:\\.|[^"\\])*"): ("(?:\\.|[^"\\])*")',
            message,
            re.M,
        )
        checks = "".join(
            f"assert Path({json.loads(path)!r}).read_bytes() == "
            f"{files[json.loads(name)]!r}\n"
            for name, path in paths
        )
        return python(
            "from pathlib import Path\n"
            f"assert len({paths!r}) == {len(files)}\n"
            + checks
            + f"assert await files.image() == {images[0]!r}\n"
            f"assert await files.image(index=1) == {images[1]!r}\n"
            "print('uploads verified')"
        )

    with Provider(script) as provider:
        profile = {
            "baseUrl": provider.url,
            "apiKey": "fixture-key",
            "model": "fixture-model",
            "protocol": "responses",
        }
        strict = f"strict-{provider.route}"
        providers = {
            f"loose-{provider.route}": profile,
            strict: dict(profile, imageEdge=1000),
        }
        with Albedo(provider, protocol="responses", providers=providers) as app:
            session = app.session()
            change(app, session, {"provider_profile": strict, "model": "fixture-model"})
            app.api(
                f"/sessions/{session}/inputs/{operation_id()}",
                {
                    "kind": "message",
                    "text": "read the attachments and [Image #1] [Image #2]",
                    "files": [
                        {"name": name, "data": base64.b64encode(data).decode()}
                        for name, data in files.items()
                    ],
                    "images": [
                        {
                            "mime_type": "image/png",
                            "data": base64.b64encode(data).decode(),
                        }
                        for data in images
                    ],
                },
                method="PUT",
            ).close()
            app.idle(session)
            assert observed[-1]["status"] == "ok", observed[-1]["output"]
            assert "uploads verified" in observed[-1]["output"]
            sent = json.dumps(provider.requests[0]["request"])
            assert base64.b64encode(images[0]).decode() in sent
            assert base64.b64encode(images[1]).decode() not in sent
