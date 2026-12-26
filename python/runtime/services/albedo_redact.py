"""The export redaction worker: one process per export, framed on stdio.

Frames are a 4-byte big-endian length and one UTF-8 JSON object, both ways.
The first frame out is hello or fatal; then each redact request gets progress
frames and one result or error, in order. Nothing written names input text.
"""

import json
import os
import struct
import sys
import time
from typing import BinaryIO

from albedo_redaction import engine
from albedo_redaction.runner import Runner
from albedo_redaction.shapes import Message

PROTOCOL = 1
MAX_FRAME = 32 * 1024 * 1024
MAX_ITEMS = 64
MAX_BATCH_BYTES = 4 * 1024 * 1024
MAX_ITEM_BYTES = 8 * 1024 * 1024
PROGRESS_SECONDS = 2.0


class Invalid(Exception):
    """A request that breaks the protocol; answered with a code alone."""


class Frames:
    def __init__(self, reader: BinaryIO, writer: BinaryIO) -> None:
        self._reader, self._writer = reader, writer

    def read(self) -> Message | None:
        """The next frame's object, or None at end of input."""
        header = self._reader.read(4)
        if len(header) < 4:
            return None
        (size,) = struct.unpack(">I", header)
        if size > MAX_FRAME:
            raise Invalid
        body = self._reader.read(size)
        if len(body) < size:
            return None
        try:
            message = json.loads(body.decode("utf-8"))
        except ValueError:
            raise Invalid from None
        if not isinstance(message, dict):
            raise Invalid
        return message

    def write(self, message: Message) -> None:
        body = json.dumps(message, ensure_ascii=False).encode("utf-8")
        if len(body) > MAX_FRAME:
            raise engine.EngineError("too_large")
        self._writer.write(struct.pack(">I", len(body)) + body)
        self._writer.flush()


def integer(value: object) -> int:
    if type(value) is not int:
        raise Invalid
    return value


def ranges(keep: object) -> list[engine.Keep]:
    """The ranges of an item that are copied unchanged."""
    if not isinstance(keep, list):
        raise Invalid
    out = []
    for item in keep:
        if not isinstance(item, dict) or not isinstance(item.get("category"), str):
            raise Invalid
        start, end = integer(item.get("start")), integer(item.get("end"))
        out.append(engine.Keep(start, end, item["category"]))
    return out


def entry(item: object) -> tuple[str, str, list[engine.Keep]]:
    """The key, text and kept ranges of one item."""
    if not isinstance(item, dict):
        raise Invalid
    key, text = item.get("key"), item.get("text")
    if not isinstance(key, str) or not isinstance(text, str):
        raise Invalid
    return key, text, ranges(item.get("keep", []))


def decode(request: Message) -> tuple[int, list[tuple[str, str, list[engine.Keep]]]]:
    """The batch number and (key, text, keep) items of a redact request."""
    batch = integer(request.get("batch"))
    items = request.get("items")
    if not isinstance(items, list) or not 0 < len(items) <= MAX_ITEMS:
        raise Invalid
    parsed = [entry(item) for item in items]
    if len({key for key, _, _ in parsed}) < len(parsed):
        raise Invalid
    sizes = [len(text.encode("utf-8", "surrogatepass")) for _, text, _ in parsed]
    if max(sizes) > MAX_ITEM_BYTES:
        raise Invalid
    if sum(sizes) > MAX_BATCH_BYTES and len(parsed) > 1:
        raise Invalid
    return batch, parsed


def redact(frames: Frames, eng: engine.Engine, request: Message) -> None:
    try:
        batch, parsed = decode(request)
    except Invalid:
        batch = request.get("batch")
        frames.write(
            {
                "type": "error",
                "batch": batch if type(batch) is int else None,
                "code": "invalid_request",
            }
        )
        return
    total = sum(len(text) for _, text, _ in parsed)
    done, last = 0, time.monotonic()

    def progress(offset: int) -> None:
        nonlocal last
        now = time.monotonic()
        if now - last >= PROGRESS_SECONDS:
            last = now
            frames.write(
                {
                    "type": "progress",
                    "batch": batch,
                    "done": done + offset,
                    "total": total,
                }
            )

    results = []
    try:
        for key, text, keep in parsed:
            clean, spans = eng.redact(text, keep, progress)
            done += len(text)
            results.append(
                {
                    "key": key,
                    "text": clean,
                    "spans": [
                        {
                            "start": s.start,
                            "end": s.end,
                            "category": s.category,
                            "source": s.source,
                        }
                        for s in spans
                    ],
                }
            )
        frames.write({"type": "result", "batch": batch, "items": results})
    except engine.EngineError as error:
        frames.write({"type": "error", "batch": batch, "code": error.code})


def load() -> tuple[Runner, engine.Engine]:
    """The runner and engine for this export, or the code of why there is none."""
    if os.environ.get("ALBEDO_REDACT_PROTOCOL") != str(PROTOCOL):
        raise engine.EngineError("internal")
    try:
        command = os.environ["ALBEDO_MODEL_RUNNER"]
        onnx = os.environ["ALBEDO_REDACT_ONNX"]
        tokenizer = os.environ["ALBEDO_REDACT_TOKENIZER"]
    except KeyError:
        raise engine.EngineError("model_missing") from None
    runner = Runner(command, onnx, tokenizer, engine.threads())
    try:
        return runner, engine.Engine(engine.Tagger(runner))
    except BaseException:
        runner.close()
        raise


def serve(frames: Frames, eng: engine.Engine) -> int:
    """Answers requests until the daemon closes the input."""
    while True:
        try:
            request = frames.read()
        except Invalid:
            frames.write({"type": "fatal", "code": "invalid_request"})
            return 1
        if request is None or request.get("type") == "close":
            return 0
        if request.get("type") != "redact":
            frames.write({"type": "fatal", "code": "invalid_request"})
            return 1
        try:
            redact(frames, eng, request)
        except Exception as error:  # noqa: BLE001 -- the daemon gets a code
            print(f"redact: {type(error).__name__}", file=sys.stderr)
            frames.write({"type": "fatal", "code": "internal"})
            return 1


def main() -> int:
    # Native libraries that print would corrupt the frames: stdout becomes
    # stderr, and the protocol keeps its own copy of the original stdout.
    writer = os.fdopen(os.dup(1), "wb")
    os.dup2(2, 1)
    frames = Frames(sys.stdin.buffer, writer)
    try:
        runner, eng = load()
    except engine.EngineError as error:
        frames.write({"type": "fatal", "code": error.code})
        return 1
    except Exception as error:  # noqa: BLE001 -- the daemon gets a code
        print(f"redact: {type(error).__name__}", file=sys.stderr)
        frames.write({"type": "fatal", "code": "internal"})
        return 1
    frames.write(
        {
            "type": "hello",
            "protocol": PROTOCOL,
            "rules_version": engine.RULES_VERSION,
            "categories": list(engine.CATEGORIES),
        }
    )
    try:
        return serve(frames, eng)
    finally:
        runner.close()


if __name__ == "__main__":
    sys.exit(main())
