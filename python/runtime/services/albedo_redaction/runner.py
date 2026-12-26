"""The secrets tagger, run by the native `albedo-model` process.

One runner serves one export and exits with it. The caller has already checked
the model files' hashes. The protocol is in native/model/README.md.
"""

import contextlib
import json
import os
import struct
import subprocess
from collections.abc import Callable

from albedo_redaction.errors import EngineError
from albedo_redaction.shapes import Message

WINDOW, OVERLAP = 512, 128

# What each of the runner's codes means to an export.
CODES = {
    "model_missing": "model_missing",
    "model_invalid": "model_invalid",
    "runtime_missing": "runtime_missing",
}


class Runner:
    """Tags text with one token classifier."""

    def __init__(self, command: str, onnx: str, tokenizer: str, threads: int) -> None:
        self._model = {
            "onnx": onnx,
            "tokenizer": tokenizer,
            "window": WINDOW,
            "overlap": OVERLAP,
        }
        self._id = 0
        try:
            process = subprocess.Popen(  # noqa: S603 -- the daemon names the runner
                [command, "--threads", str(threads)],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                env={**os.environ, "ORT_DISABLE_TELEMETRY": "1"},
            )
        except OSError:
            raise EngineError("runtime_missing") from None
        assert process.stdin is not None and process.stdout is not None
        self._process = process
        self._input, self._output = process.stdin, process.stdout
        if self._receive().get("event") != "ready":
            raise EngineError("runtime_missing")

    def tag(self, text: str, on_window: Callable[[Message], None]) -> None:
        """Calls `on_window` with each window the runner answers, in order."""
        self._id += 1
        self._send({"op": "run", "id": self._id, "model": self._model, "text": text})
        while (event := self._receive()).get("event") == "window":
            on_window(event)
        if event.get("event") != "done":
            raise EngineError(CODES.get(event.get("code", ""), "inference_failed"))

    def close(self) -> None:
        """Ends the runner, which writes nothing to disk."""
        self._process.kill()
        self._process.wait()
        self._output.close()
        with contextlib.suppress(OSError):
            self._input.close()

    def _send(self, message: Message) -> None:
        body = json.dumps(message, ensure_ascii=False).encode("utf-8")
        try:
            self._input.write(struct.pack(">I", len(body)) + body)
            self._input.flush()
        except OSError:
            raise EngineError("inference_failed") from None

    def _receive(self) -> Message:
        header = self._output.read(4)
        if len(header) < 4:
            raise EngineError("inference_failed")
        (size,) = struct.unpack(">I", header)
        body = self._output.read(size)
        if len(body) < size:
            raise EngineError("inference_failed")
        event = json.loads(body)
        if event.get("event") == "fatal":
            raise EngineError(CODES.get(event.get("code", ""), "inference_failed"))
        return event
