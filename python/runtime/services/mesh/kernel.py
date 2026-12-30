"""The session driver's remote commands over one mesh kernel stream each."""

import json
import os
import sys
from pathlib import Path
from typing import BinaryIO

import albedo_bridge
import albedo_link
import albedo_ssh
import albedo_visits
from mesh import api
from mesh.membership import key
from mesh.wire import LIMIT, Message


def commands(target: str) -> Message:
    return {
        "host": target,
        "argv": [sys.executable, "-E", "-u", albedo_ssh.__file__, "mesh", target],
        "bridge": "bridge",
        "signal": "signal",
        "remove": "remove",
        "gather": "gather",
        "relay": "",
        "promote": "promote",
    }


def probe(target: str) -> Message:
    try:
        facts = _request(target, "probe", None)
    except (OSError, ValueError) as error:
        return {"state": "unreachable", "detail": str(error)}
    host = {k: facts.get(k) for k in ("home", "os", "arch", "cpus")}
    return {**host, **commands(target), "state": "ready"}


def run(target: str, action: str) -> None:
    if action == "bridge":
        body = [albedo_link.read_frame(albedo_bridge.stdin) for _ in range(2)]
    elif action == "remove":
        body = sys.stdin.readline(LIMIT).removesuffix("\n")
    else:
        body = json.loads(sys.stdin.readline(LIMIT))
    if action == "promote":
        _request(target, action, body)
        print("accepted")
    else:
        _request(target, action, body, sys.stdout.buffer)


def snapshot(target: str, original: str, out: BinaryIO) -> None:
    _request(target, "snapshot", original, out)


def _request(
    target: str, action: str, body: object, out: BinaryIO | None = None
) -> Message:
    home = Path(os.environ.get("ALBEDO_HOME") or "~/.albedo").expanduser()
    peer = key(target.removeprefix("iroh://"))
    return albedo_visits.request(
        action, body, out, lambda stream: api.dial(stream, home, peer, "kernel")
    )
