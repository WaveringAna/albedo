"""The session driver's remote commands over one mesh kernel stream each."""

import json
import os
import shutil
import socket
import sys
import threading
from pathlib import Path
from typing import BinaryIO

import albedo_bridge
import albedo_link
import albedo_ssh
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
    request = {"version": 1, "op": "session", "action": action, "body": body}
    if action in ("bridge", "promote"):
        request["bundle"] = albedo_ssh.staged_name()
    header = albedo_link.encode(request) + b"\n"
    if len(header) > LIMIT:
        raise ValueError("oversized session request")
    with socket.socket(socket.AF_UNIX) as stream:
        stream.settimeout(albedo_ssh.STAGE_TIMEOUT)
        api.dial(stream, home, key(target.removeprefix("iroh://")), "kernel")
        stream.sendall(header)
        with stream.makefile("rb") as source:
            line = source.readline(LIMIT)
            if not line.endswith(b"\n"):
                raise OSError("missing paired kernel reply")
            reply = json.loads(line)
            if not isinstance(reply, dict):
                raise OSError("invalid paired kernel reply")
            if reply.get("ok") is not True:
                if reply.get("code") in (albedo_bridge.GONE, albedo_bridge.NO_FOLDER):
                    sys.exit(reply["code"])
                raise OSError(str(reply.get("error", "paired kernel refused")))
            if action == "bridge":
                stream.settimeout(None)
                threading.Thread(
                    target=albedo_bridge.pump,
                    args=(albedo_bridge.stdin, stream.send),
                    daemon=True,
                ).start()
                albedo_bridge.pump(source.read1, albedo_bridge.stdout)
            elif out is not None:
                shutil.copyfileobj(source, out)
            return reply
