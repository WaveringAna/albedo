"""Starting the reference build on a home this checkout upgraded.

An additive difference never blocks a rollback, so an older build still opens
a home this checkout upgraded (see robot-docs/migrations.md, "Downgrades").
Only a real older build shows that. The refusal of a home that records an
unknown breaking migration is checked without a daemon: the daemon's check in
apps/albedo/test/albedo/records/storage/migration/migration_test.gleam
and the CLI's message in
cli/internal/localdaemon/startup_test.go.
"""

import json
import sqlite3
import tempfile
import urllib.error
from contextlib import closing
from pathlib import Path
from typing import Any

from harness import Albedo, Daemon, Provider, operation_id, text, wait_until
from scenario_support.reference_support import run_current, run_reference

PROFILE = "downgrade"


def body(
    daemon: Daemon,
    path: str,
    payload: Any = None,
    *,
    method: str | None = None,
    headers: dict[str, str] | None = None,
) -> dict[str, Any]:
    with daemon.api(path, payload, method=method, headers=headers) as response:
        return json.load(response)


def recorded(database: Path) -> list[str]:
    with closing(sqlite3.connect(database)) as db:
        return [name for (name,) in db.execute("SELECT name FROM breaking_migrations")]


def converse(daemon: Daemon, words: str) -> str:
    session = operation_id()
    workspace = tempfile.mkdtemp(prefix="downgrade-workspace-", dir=daemon.root)
    body(
        daemon,
        f"/sessions/{session}",
        {"kind": "new", "workspace": workspace, "provider_profile": PROFILE},
        method="PUT",
        headers={"If-None-Match": "*"},
    )
    daemon.api(
        f"/sessions/{session}/inputs/{operation_id()}",
        {"kind": "message", "text": words},
        method="PUT",
    ).close()
    wait_until(
        lambda: said(daemon, session, "noted"), 60, f"session {session} never answered"
    )
    return session


def said(daemon: Daemon, session: str, words: str) -> bool:
    try:
        items = body(daemon, f"/sessions/{session}/history")["items"]
    except urllib.error.HTTPError as failure:
        if failure.code == 503:
            return False
        raise
    return any(words in json.dumps(item) for item in items)


def without_standby(app: Albedo) -> None:
    # A standby started by one build must not serve the other's CLI.
    app.env["ALBEDO_STANDBY"] = "0"


def test_an_older_build_opens_a_home_this_build_upgraded() -> None:
    with Provider(lambda _request: text("noted")) as provider:
        profile = {
            "extension": "openai",
            "baseUrl": provider.url,
            "apiKey": "fixture-key",
            "model": "fixture-model",
            "protocol": "responses",
        }
        with Albedo(
            provider, providers={PROFILE: profile}, prepare=without_standby
        ) as app:
            daemon = app.daemon
            session = converse(daemon, "kept across the rollback")
            # This build recorded the breaking migrations it ran; the older one
            # predates the record, so only the additive part is new to it.
            assert recorded(daemon.home / "albedo.sqlite")
            upgraded_by = body(daemon, "/server")["digest"]

            daemon.restart(prepare=lambda: run_reference(daemon))

            assert body(daemon, "/server")["digest"] != upgraded_by
            assert said(daemon, session, "kept across the rollback")
            assert body(daemon, f"/sessions/{session}")["id"] == session
            # The older build writes, and this build opens the home again.
            written = converse(daemon, "written by the older build")

            daemon.restart(prepare=lambda: run_current(daemon))

            assert body(daemon, "/server")["digest"] == upgraded_by
            assert said(daemon, session, "kept across the rollback")
            assert said(daemon, written, "written by the older build")
