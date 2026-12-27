"""The ACP ownership sweep: every change under one session that
docs/openapi.yaml declares `refused` for other clients answers a client
without the editor's attachment with acp_owned or attachment_lost.

The declaration is read from the OpenAPI document and checked against every
route the assembled daemon serves, so a new route that skips the guard fails
here. The guard's own table is apps/albedo/test/albedo/assembly/acp; the adapter's
journeys are acp_test.py.
"""

import base64
import json
import re
import secrets
import urllib.error
from collections.abc import Callable, Sequence
from pathlib import Path
from typing import Any

import pytest

from harness import (
    ROOT,
    Albedo,
    operation_id,
    stored_with,
)


def token() -> str:
    return base64.urlsafe_b64encode(secrets.token_bytes(32)).rstrip(b"=").decode()


class AcpClient:
    """One ACP connection's view of the daemon: its token and its sessions."""

    def __init__(self, app: Albedo) -> None:
        self.app = app
        self.token = token()

    def headers(self, extra: dict[str, str] | None = None) -> dict[str, str]:
        return {"Albedo-Attachment-Token": self.token, **(extra or {})}

    def create(
        self,
        session_id: str | None = None,
        workspace: Path | str | None = None,
        servers: Sequence[dict[str, Any]] = (),
    ) -> tuple[str, dict[str, Any]]:
        session_id = session_id or operation_id()
        with self.app.api(
            f"/sessions/{session_id}",
            {
                "kind": "acp",
                "workspace": str(workspace or self.app.workspace),
                "mcp_servers": list(servers),
            },
            method="PUT",
            headers=self.headers({"If-None-Match": "*"}),
        ) as response:
            created = json.load(response)
        return session_id, created

    def attach(
        self,
        session_id: str,
        workspace: Path | str | None = None,
        servers: Sequence[dict[str, Any]] = (),
    ) -> dict[str, Any]:
        with self.app.api(
            f"/sessions/{session_id}/acp-attachment",
            {
                "workspace": str(workspace or self.app.workspace),
                "mcp_servers": list(servers),
            },
            method="PUT",
            headers=self.headers(),
        ) as response:
            return json.load(response)

    def prompt(
        self,
        session_id: str,
        blocks: list[dict[str, Any]],
        input_id: str | None = None,
    ) -> tuple[str, dict[str, Any]]:
        input_id = input_id or operation_id()
        with self.app.api(
            f"/sessions/{session_id}/inputs/{input_id}",
            {"kind": "acp_prompt", "blocks": blocks},
            method="PUT",
            headers=self.headers(),
        ) as response:
            return input_id, json.load(response)


_MUTATION_METHODS = frozenset({"put", "post", "patch", "delete"})


def _openapi_path_blocks(lines: list[str]) -> list[tuple[str, list[str]]]:
    blocks: list[tuple[str, list[str]]] = []
    current_path: str | None = None
    current_lines: list[str] = []
    for line in lines:
        if line.startswith("  /"):
            current_path = line.strip().rstrip(":")
            current_lines = []
            blocks.append((current_path, current_lines))
        elif line and not line.startswith(" "):
            current_path = None
        elif current_path is not None:
            current_lines.append(line)
    return blocks


def _parse_path_mutations(
    path: str, lines: list[str]
) -> list[tuple[str, str, str, bool]]:
    operations: list[tuple[str, str, str, bool]] = []
    method: str | None = None
    operation: str = ""
    for line in lines:
        stripped = line.strip().rstrip(":")
        if line.startswith("    ") and len(line) > 4 and line[4] != " ":
            method = stripped.upper() if stripped in _MUTATION_METHODS else None
            operation = ""
        elif method is None:
            continue
        elif stripped.startswith("operationId"):
            operation = line.split(":", 1)[1].strip()
        elif stripped.startswith("x-albedo-acp-other-clients"):
            refused_flag = line.split(":", 1)[1].strip() == "refused"
            operations.append((operation, method, path, refused_flag))
            method = None
    return operations


def session_mutations() -> list[tuple[str, str, str, Any]]:
    """Every change under one session that docs/openapi.yaml lists, as
    (operation id, method, path template, whether other clients are refused
    on an ACP session). The declaration is x-albedo-acp-other-clients, which
    cli/tools/apigen requires of each such operation. Read by indentation, so
    the test needs no YAML parser."""
    lines = (ROOT / "docs/openapi.yaml").read_text().splitlines()
    return [
        entry
        for path, block_lines in _openapi_path_blocks(lines)
        if path.startswith("/sessions/{session_id}")
        for entry in _parse_path_mutations(path, block_lines)
    ]


# A body that passes validation, so the request reaches the ownership check.
VALID_BODY = {
    "putSideQuestion": {"question": "side question"},
    "patchSideQuestion": {"dismissed": True},
    "putShellCommand": {"command": "printf not-allowed"},
    "putInput": {"kind": "message", "text": "from the terminal"},
    "patchSession": {"model": "fixture-model"},
    "patchFastMode": {"state": "off"},
}


def session_read(app: Albedo, session_id: str) -> dict[str, Any]:
    with app.api(f"/sessions/{session_id}?tail=0") as response:
        return json.load(response)


def refused(call: Callable[[], Any], status: int, code: str) -> None:
    with pytest.raises(urllib.error.HTTPError) as failure:
        call()
    assert failure.value.code == status
    assert json.load(failure.value)["code"] == code


def test_other_clients_read_but_cannot_drive_an_acp_session() -> None:
    with Albedo() as app:
        editor, stranger = AcpClient(app), AcpClient(app)
        session_id, created = editor.create()
        assert created["acp"]["attachment"] == "attached"
        # A resent creation recovers the same session; another intent under
        # the same identity conflicts. The request decoding is
        # acp_creation_test's and the ledger rule operations_ledger_test's.
        _, again = editor.create(session_id)
        assert again["id"] == created["id"]
        other = app.workspace / "other"
        other.mkdir()
        refused(
            lambda: editor.create(session_id, workspace=other),
            409,
            "creation_conflict",
        )
        bodies = [json.dumps(created), json.dumps(again)]
        snapshot = session_read(app, session_id)
        etag = snapshot["configuration_etag"]
        swept = []
        for operation, method, template, refused_here in session_mutations():
            if not refused_here:
                continue
            swept.append(operation)
            path = re.sub(
                r"\{(\w+)\}",
                lambda m: session_id if m[1] == "session_id" else operation_id(),
                template,
            )
            for token, codes in (
                ({}, {"acp_owned"}),
                (stranger.headers(), {"acp_owned", "attachment_lost"}),
            ):
                with pytest.raises(urllib.error.HTTPError) as failure:
                    app.api(
                        path,
                        VALID_BODY.get(operation, {}),
                        method=method,
                        headers={"If-Match": etag, **token},
                    ).close()
                body = failure.value.read()
                bodies.append(body.decode())
                assert failure.value.code == 409, (operation, bool(token), body)
                assert json.loads(body)["code"] in codes, (operation, bool(token))
        assert "putInput" in swept
        refused(
            lambda: stranger.prompt(session_id, [{"type": "text", "text": "hi"}]),
            409,
            "attachment_lost",
        )
        refused(
            lambda: app.api(f"/sessions/{session_id}/shell-commands/{operation_id()}"),
            404,
            "shell_command_not_found",
        )
        # The holder may compact; afterwards others still may not read or
        # repeat its compaction.
        compaction = f"/sessions/{session_id}/compactions/{operation_id()}"
        with app.api(compaction, {}, method="PUT", headers=editor.headers()):
            pass
        refused(lambda: app.api(compaction), 409, "acp_owned")
        refused(lambda: app.api(compaction, {}, method="PUT"), 409, "acp_owned")
        with app.api(compaction, headers=editor.headers()):
            pass
        with app.api(f"/sessions/{session_id}/configuration") as response:
            etag = response.headers["ETag"]
        refused(
            lambda: app.api(
                f"/sessions/{session_id}/configuration",
                {
                    "model": "fixture-model",
                    "selection": {"extensions": {"files": False}},
                },
                method="PATCH",
                headers=editor.headers({"If-Match": etag}),
            ),
            409,
            "acp_owned",
        )
        refused(
            lambda: app.api(
                f"/sessions/{session_id}/configuration",
                {"model": "fixture-model"},
                method="PATCH",
                headers=stranger.headers({"If-Match": etag}),
            ),
            409,
            "attachment_lost",
        )
        with app.api(
            f"/sessions/{session_id}/configuration",
            {"name": "renamed by the operator"},
            method="PATCH",
            headers={"If-Match": etag},
        ):
            pass
        snapshot = session_read(app, session_id)
        assert snapshot["name"] == "renamed by the operator"
        # The daemon keeps only a digest of the token: no response and no file
        # in the home carries it.
        bodies += [json.dumps(editor.attach(session_id)), json.dumps(snapshot)]
        assert not [body for body in bodies if editor.token in body]
        assert stored_with(app.home, editor.token) == []
