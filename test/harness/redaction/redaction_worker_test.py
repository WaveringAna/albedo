"""The redaction worker's protocol, run as the daemon runs it.

Needs the model runner in ALBEDO_MODEL_RUNNER, which `nix build .#model`
builds. The model is the lookup table in test/fixtures/redaction, so nothing is
downloaded.
"""

import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[3]
WORKER = ROOT / "python/runtime/services/albedo_redact.py"
FIXTURE = ROOT / "test" / "fixtures" / "redaction"
RUNNER = os.environ.get("ALBEDO_MODEL_RUNNER", "")


def frame(message: object) -> bytes:
    body = json.dumps(message).encode()
    return struct.pack(">I", len(body)) + body


class Worker:
    def __init__(self, model_dir: Path = FIXTURE, **env: str) -> None:
        self.process = subprocess.Popen(  # noqa: S603 -- this repository's worker
            [sys.executable, str(WORKER)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env={
                "PATH": os.environ.get("PATH", ""),
                "ALBEDO_MODEL_RUNNER": RUNNER,
                "ALBEDO_ONNXRUNTIME_LIB": os.environ.get("ALBEDO_ONNXRUNTIME_LIB", ""),
                "ALBEDO_REDACT_PROTOCOL": "1",
                "ALBEDO_REDACT_THREADS": "1",
                "ALBEDO_REDACT_ONNX": str(model_dir / "tagger.int8.onnx"),
                "ALBEDO_REDACT_TOKENIZER": str(model_dir / "tokenizer.json"),
                **env,
            },
        )

    def send(self, message: object) -> None:
        raw = message if isinstance(message, bytes) else frame(message)
        assert self.process.stdin is not None
        self.process.stdin.write(raw)
        self.process.stdin.flush()

    def receive(self) -> Any:
        assert self.process.stdout is not None
        header = self.process.stdout.read(4)
        if len(header) < 4:
            return None
        (size,) = struct.unpack(">I", header)
        return json.loads(self.process.stdout.read(size))

    def answer(self) -> Any:
        """The next frame that is not progress."""
        while (message := self.receive()) and message["type"] == "progress":
            pass
        return message

    def finish(self, timeout: float = 30) -> tuple[int, bytes]:
        stdin, stdout, stderr = (
            self.process.stdin,
            self.process.stdout,
            self.process.stderr,
        )
        assert stdin is not None and stdout is not None and stderr is not None
        stdin.close()
        code = self.process.wait(timeout)
        errors = stderr.read()
        stdout.close()
        stderr.close()
        return code, errors


@unittest.skipUnless(RUNNER, "ALBEDO_MODEL_RUNNER names no model runner")
class WorkerTest(unittest.TestCase):
    def start(self, **kwargs: Any) -> Worker:
        worker = Worker(**kwargs)
        hello = worker.receive()
        self.assertEqual(hello["type"], "hello", hello)
        return worker

    def redact(
        self, worker: Worker, items: list[dict[str, Any]], batch: object = 1
    ) -> Any:
        worker.send({"type": "redact", "batch": batch, "items": items})
        return worker.answer()

    def test_hello_names_the_rules_and_categories(self) -> None:
        worker = Worker()
        hello = worker.receive()
        self.assertEqual(hello["protocol"], 1)
        self.assertIn("albedo-overlay", hello["rules_version"])
        self.assertIn("secret_token", hello["categories"])
        worker.send({"type": "close"})
        self.assertEqual(worker.finish()[0], 0)

    def test_every_window_is_tagged_through_the_tail(self) -> None:
        worker = self.start()
        text = "lorem " * 1500 + "alice smith ok"
        reply = self.redact(worker, [{"key": "a", "text": text}])
        self.assertEqual(reply["type"], "result", reply)
        clean = reply["items"][0]["text"]
        self.assertTrue(clean.endswith("[REDACTED:person#1] ok"), clean[-60:])
        worker.finish()

    def test_unicode_offsets_slice_the_output(self) -> None:
        worker = self.start()
        text = "😀 e\u0301 𝔘 josé said zqkey to Alice"
        reply = self.redact(worker, [{"key": "u", "text": text}])
        item = reply["items"][0]
        sliced = [item["text"][s["start"] : s["end"]] for s in item["spans"]]
        self.assertEqual(
            sliced,
            ["[REDACTED:person#1]", "[REDACTED:secret_token#1]", "[REDACTED:person#2]"],
        )
        self.assertTrue(item["text"].startswith("😀 e\u0301 𝔘 "))
        worker.finish()

    def test_keep_is_copied_and_markers_hold_across_batches(self) -> None:
        worker = self.start()
        marker = "[REDACTED:known_secret#1]"
        text = f"alice used {marker} then alice"
        start = text.index(marker)
        keep = [
            {"start": start, "end": start + len(marker), "category": "known_secret"}
        ]
        first = self.redact(worker, [{"key": "k", "text": text, "keep": keep}])
        second = self.redact(
            worker, [{"key": "k", "text": "alice again, Alice"}], batch=2
        )
        item = first["items"][0]
        self.assertIn(marker, item["text"])
        kept = [s for s in item["spans"] if s["source"] == "keep"]
        self.assertEqual(item["text"][kept[0]["start"] : kept[0]["end"]], marker)
        # Markers follow exact values: another spelling is another value.
        self.assertEqual(
            second["items"][0]["text"], "[REDACTED:person#1] again, [REDACTED:person#2]"
        )
        worker.finish()

    def test_invalid_requests_fail_by_code_without_text(self) -> None:
        worker = self.start()
        secret = "alice-zqkey-canary"
        bad: list[dict[str, Any]] = [
            {"type": "redact", "batch": True, "items": [{"key": "a", "text": secret}]},
            {"type": "redact", "batch": 3, "items": [{"key": "a", "text": secret}] * 2},
            {
                "type": "redact",
                "batch": 4,
                "items": [
                    {
                        "key": "a",
                        "text": secret,
                        "keep": [{"start": 0, "end": 99, "category": "x"}],
                    }
                ],
            },
            {
                "type": "redact",
                "batch": 5,
                "items": [
                    {
                        "key": "a",
                        "text": secret,
                        "keep": [{"start": 0, "end": 2, "category": "Bad Category"}],
                    }
                ],
            },
            {
                "type": "redact",
                "batch": 6,
                "items": [{"key": str(i), "text": "x"} for i in range(65)],
            },
            {
                "type": "redact",
                "batch": 7,
                "items": [
                    {"key": "a", "text": "x" * (3 << 20)},
                    {"key": "b", "text": "x" * (2 << 20)},
                ],
            },
        ]
        for request in bad:
            reply = self.redact(worker, request["items"], request["batch"])
            self.assertEqual(reply["type"], "error")
            self.assertEqual(reply["code"], "invalid_request")
            self.assertNotIn("canary", json.dumps(reply))
        worker.send(frame([1, 2]))  # a frame that is not an object
        self.assertEqual(worker.receive(), {"type": "fatal", "code": "invalid_request"})
        code, stderr = worker.finish()
        self.assertNotEqual(code, 0)
        self.assertNotIn(b"canary", stderr)

    def test_end_of_input_exits_cleanly(self) -> None:
        worker = self.start()
        code, stderr = worker.finish()
        self.assertEqual((code, stderr), (0, b""))

    def test_a_model_that_is_missing_or_does_not_load_is_fatal(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            missing = Worker(model_dir=Path(directory))
            self.assertEqual(
                missing.receive(), {"type": "fatal", "code": "model_missing"}
            )
            self.assertNotEqual(missing.finish()[0], 0)
            shutil.copy(FIXTURE / "tokenizer.json", directory)
            (Path(directory) / "tagger.int8.onnx").write_bytes(b"not a model")
            broken = Worker(model_dir=Path(directory))
            self.assertEqual(
                broken.receive(), {"type": "fatal", "code": "model_invalid"}
            )
            self.assertNotEqual(broken.finish()[0], 0)

    def test_missing_runner_is_fatal(self) -> None:
        worker = Worker(ALBEDO_MODEL_RUNNER="/nonexistent/albedo-model")
        self.assertEqual(worker.receive(), {"type": "fatal", "code": "runtime_missing"})
        self.assertNotEqual(worker.finish()[0], 0)


if __name__ == "__main__":
    unittest.main()
