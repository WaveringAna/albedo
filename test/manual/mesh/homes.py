"""Recover history and an upload after both the owner and introducer disappear.

Only the CLI, three real listeners and their iroh helpers exercise admission
on both ends of an introduced link and recovery after process exit. In
nix develop, set ALBEDO_TEST_DAEMON (snapshot launcher), ALBEDO_TEST_CLI and
ALBEDO_IROH_BIN to absolute paths, then run:

    python3 -m pytest test/manual/mesh/homes.py
"""

import base64
import json
import os
import subprocess
from typing import Any

from harness import Albedo, Daemon, Provider, operation_id, text
from wait import wait_until


def prepare(daemon: Daemon) -> None:
    daemon.home.chmod(0o700)
    daemon.env.update(ALBEDO_STANDBY="0", ALBEDO_IDLE_SECONDS="120")


def cli(home: Daemon, *args: str, data: str = "", refused: bool = False) -> str:
    process = home.start_cli(
        *args,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    stdout, stderr = process.communicate(data, timeout=45)
    if refused:
        assert process.returncode > 0 and not stdout, (args, stdout, stderr)
    else:
        assert process.returncode == 0, (args, stderr)
    return stdout


def request(home: Daemon, op: str, **fields: object) -> dict[str, Any]:
    body = json.dumps({"op": op, **fields})
    return json.loads(cli(home, "mesh", "request", data=body))


def enroll(hub: Daemon, member: Daemon, name: str) -> str:
    ticket = hub.cli("invite", "--name", "hub", "--relay", "local")
    join = ("join", "--name", name, "--relay", "local", "--json")
    joined = json.loads(cli(member, *join, data=ticket))
    cli(member, *join, data=ticket, refused=True)
    cli(member, "sessions", "--on", "hub", refused=True)
    (pending,) = json.loads(hub.cli("machines", "--json"))["pending"]
    assert pending["name"] == name and pending["code"] == joined["code"]
    accepted = json.loads(hub.cli("accept", joined["code"], "--json"))
    assert accepted["id"] == pending["id"]
    return accepted["id"]


def peers(home: Daemon) -> set[str]:
    return {p["name"] for p in json.loads(home.cli("machines", "--json"))["peers"]}


def upload(app: Albedo, session: str, data: bytes) -> None:
    app.api(
        f"/sessions/{session}/inputs/{operation_id()}",
        {
            "kind": "message",
            "text": "first turn",
            "files": [{"name": "sample.bin", "data": base64.b64encode(data).decode()}],
        },
        method="PUT",
    ).close()
    app.idle(session)


def caught_up(reader: Daemon, high_water: int) -> None:
    def synced() -> bool:
        copies = request(reader, "replicas")["replicas"]
        return len(copies) == 1 and copies[0]["high_water"] == high_water

    wait_until(synced, 30, lambda: str(request(reader, "replicas")), interval=0.5)


def test_introduced_reader_recovers_without_other_homes() -> None:
    for name in ("ALBEDO_TEST_DAEMON", "ALBEDO_TEST_CLI", "ALBEDO_IROH_BIN"):
        assert os.environ.get(name), f"set {name} to the prebuilt executable"
    assert not os.environ.get("ALBEDO_E2E_DAEMON_ENV")
    with (
        Provider(lambda _: text("acknowledged")) as provider,
        Albedo(provider, prepare=lambda app: prepare(app.daemon)) as app,
    ):
        owner = app.daemon
        hub = app.peer("hub", prepare)
        reader = app.peer("reader", prepare)
        owner_id = enroll(hub, owner, "owner")
        reader_id = enroll(hub, reader, "reader")
        wait_until(
            lambda: "owner" in peers(reader) and "reader" in peers(owner),
            20,
            "hub did not introduce owner and reader",
            interval=0.5,
        )

        session = app.session(name="mesh")
        payload = bytes(range(256)) * 100
        upload(app, session, payload)
        live = reader.cli("sessions", "read", session, "--on", owner_id)
        assert "first turn" in live and "acknowledged" in live
        assert not request(reader, "replicas")["replicas"]
        offer = request(owner, "replicate", session=session, peers=["reader"])
        assert offer["peers"] == [reader_id]
        caught_up(reader, app.history(session)["high_water"])

        reader.cli("sessions", "send", session, "second turn", "--on", "owner")
        app.idle(session)
        history = app.history(session)
        caught_up(reader, history["high_water"])

        read = ("sessions", "read", session, "--on", "owner")
        assert "second turn" in hub.cli(*read)
        reader.cli("revoke", "hub")
        wait_until(lambda: peers(owner) == {"reader"}, 20, "revocation not propagated")
        cli(hub, *read, refused=True)
        assert "second turn" in reader.cli(*read)
        for home in (hub, owner):
            home.cli("daemon", "--stop")
            home.shutdown()

        reader.restart()
        replica = request(reader, "replica", owner=owner_id, session=session)
        assert replica["read_only"] and replica["next"] is None
        blob = replica["items"][0]["files"][0].pop("blob")
        assert replica["items"] == history["items"]
        saved = request(reader, "replica", owner=owner_id, session=session, blob=blob)
        assert base64.b64decode(saved["data"]) == payload
        reader.cli("daemon", "--stop")
