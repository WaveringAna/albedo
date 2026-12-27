"""Every secret lives in creds.json, and only the daemon reads or writes it.

A boot moves secrets still kept in auth.json, mcp-credentials.json or a
config.json profile into creds.json. The transform itself is checked in
packages/albedo_sdk/test/albedo_sdk/configuration/account_migration_test.gleam.
Only a real daemon boot shows it wired into startup, with backups and notices and the
moved key proving itself in the request the provider receives.
"""

import json
import stat
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, text


def authorization(app: Albedo, provider: Provider) -> str | None:
    """The Authorization header of a turn on the active profile."""
    start = len(provider.requests)
    session = app.session()
    app.prompt(session, "which key").close()
    app.idle(session)
    return provider.requests[start:][-1]["authorization"]


def backups(app: Albedo) -> list[Path]:
    return list((app.home / "backups").glob("*-before-creds-*"))


def test_a_boot_moves_every_secret_into_creds_json() -> None:
    with Provider(lambda _request: text("ok")) as provider, Albedo(provider) as app:
        # Written while the daemon runs, so the restart below is what moves them.
        for name, content in {
            "auth.json": {"anthropic": [{"type": "oauth", "access": "old-access"}]},
            "mcp-credentials.json": {"servers": {"docs": {"bearerToken": "old-token"}}},
        }.items():
            (app.home / name).write_text(json.dumps(content))
            (app.home / name).chmod(0o600)
        config = json.loads((app.home / "config.json").read_text())
        config["providers"][app.profile]["apiKey"] = "fixture-key"
        (app.home / "config.json").write_text(json.dumps(config))
        app.restart()
        creds = json.loads((app.home / "creds.json").read_text())
        anthropic = creds["accounts"]["anthropic"]
        anthropic = anthropic[0] if isinstance(anthropic, list) else anthropic
        assert anthropic["access"] == "old-access"
        assert creds["mcp"]["docs"] == {"bearerToken": "old-token"}
        accounts = creds["accounts"]["openai"]
        accounts = accounts if isinstance(accounts, list) else [accounts]
        key = next(value for value in accounts if value["apiKey"] == "fixture-key")
        assert app.profile not in creds["providers"]
        assert stat.S_IMODE((app.home / "creds.json").stat().st_mode) == 0o600
        config = json.loads((app.home / "config.json").read_text())
        assert "apiKey" not in config["providers"][app.profile]
        assert (
            config["providers"][app.profile]["accountId"] == key["_albedo_account_id"]
        )
        assert not (app.home / "auth.json").exists()
        assert not (app.home / "mcp-credentials.json").exists()
        moved = {path.name.split("-before-creds-")[0] for path in backups(app)}
        assert moved == {"auth.json", "mcp-credentials.json", "config.json"}
        with app.api("/server") as response:
            notices = json.load(response)["notices"]
        migrated = " ".join(
            notice["message"] for notice in notices if notice["kind"] == "migration"
        )
        for name in ("auth.json", "mcp-credentials.json", "config.json"):
            assert name in migrated
        assert "old-access" not in migrated
        assert "old-token" not in migrated
        # Not even their owner reads them without a chmod first.
        assert {stat.S_IMODE(path.stat().st_mode) for path in backups(app)} == {0}
        # The moved key still reaches the provider.
        assert authorization(app, provider) == "Bearer fixture-key"


def saved_key(app: Albedo) -> dict[str, Any]:
    accounts = json.loads((app.home / "creds.json").read_text())["accounts"]["openai"]
    accounts = accounts if isinstance(accounts, list) else [accounts]
    return next(value for value in accounts if value["apiKey"] == "fixture-key")


# A limit that ends in 2100, recorded a day before: like a 429 a moment ago, it
# is not over and not yet due for a probe, without reading the clock.
LIMITED_UNTIL = 4_102_444_800_000
LIMITED_AT = LIMITED_UNTIL - 86_400_000


def mark_limited(app: Albedo) -> None:
    """Record a limit on the fixture key as a 429 a moment ago would."""
    creds = json.loads((app.home / "creds.json").read_text())
    accounts = creds["accounts"]["openai"]
    accounts = accounts if isinstance(accounts, list) else [accounts]
    for value in accounts:
        if value["apiKey"] == "fixture-key":
            value.update(limitedUntil=LIMITED_UNTIL, limitedAt=LIMITED_AT)
    (app.home / "creds.json").write_text(json.dumps(creds))


def test_a_lifted_limit_is_dropped_by_a_success_or_by_hand() -> None:
    """A provider can lift a limit before the reset it named. The account the
    request still reaches answers, and that success drops the mark; the
    accounts API drops one by hand."""
    with Provider(lambda _request: text("ok")) as provider, Albedo(provider) as app:
        config = json.loads((app.home / "config.json").read_text())
        config["providers"][app.profile]["apiKey"] = "fixture-key"
        (app.home / "config.json").write_text(json.dumps(config))
        app.restart()
        mark_limited(app)
        assert authorization(app, provider) == "Bearer fixture-key"
        assert "limitedUntil" not in saved_key(app)

        mark_limited(app)
        account = saved_key(app)["_albedo_account_id"]
        with app.api("/auth") as response:
            listed = json.load(response)["accounts"]
        assert next(a for a in listed if a["id"] == account)["limited_until"]
        with app.api(f"/auth/accounts/{account}/limit", method="DELETE") as response:
            assert json.load(response)["limited_until"] is None
        assert not {"limitedUntil", "limitedAt"} & saved_key(app).keys()
