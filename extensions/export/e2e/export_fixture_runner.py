#!/usr/bin/env python3
"""A stand-in for `albedo-model`: its framed protocol, with no model.

It tags nothing, so an export through it shows what the redaction rules and
the known-secret pass find on their own. A file named `mode` beside this
script makes it crash, answer garbage, or never finish.
"""

import json
import os
import struct
import sys
from pathlib import Path
from typing import Any

HERE = Path(__file__).parent


def read() -> dict[str, Any] | None:
    header = sys.stdin.buffer.read(4)
    if len(header) < 4:
        return None
    (size,) = struct.unpack(">I", header)
    return json.loads(sys.stdin.buffer.read(size))


def write(message: dict[str, Any]) -> None:
    body = json.dumps(message).encode()
    sys.stdout.buffer.write(struct.pack(">I", len(body)) + body)
    sys.stdout.buffer.flush()


def main() -> None:
    (HERE / "pid").write_text(str(os.getpid()))
    mode = (HERE / "mode").read_text() if (HERE / "mode").exists() else ""
    write({"event": "ready", "protocol": 1})
    while request := read():
        # The daemon must hand over the files it verified.
        for name in ("onnx", "tokenizer"):
            if not Path(request["model"][name]).is_file():
                write({"event": "error", "id": request["id"], "code": "model_missing"})
                return
        if mode == "crash":
            os._exit(3)
        if mode == "hang":
            # As the real runner does, it ends when its input closes.
            read()
            return
        end = len(request["text"])
        window = {"event": "window", "id": request["id"], "start": 0, "end": end}
        write({**window, "tokens": []})
        write({"event": "done", "id": request["id"]})


if __name__ == "__main__":
    main()
