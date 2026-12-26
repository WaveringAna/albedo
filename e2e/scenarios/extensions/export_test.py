"""Trace export must hand out only a reviewed, redacted copy of a session's
history, and never change the history it copies.

The defect class: an export downloads a model nobody asked for or runs one it
did not verify, copies rows past its boundary, lets a credential through in
any file, offers the copy before a person approved it, or leaves a process or
a file behind when it stops. The scenarios run the real daemon and redaction
worker with a local server in place of Hugging Face and a stand-in model
runner (`export_fixture_runner.py`), so only the model itself is missing. Set
ALBEDO_MODEL_RUNNER to a built `albedo-model` to run the last one with it.
"""

import contextlib
import hashlib
import http.server
import io
import json
import os
import shutil
import tempfile
import threading
import urllib.error
import zipfile
from collections.abc import Generator
from pathlib import Path
from typing import Any, override

import pytest

from harness import Albedo, Provider, Reply, alive, operation_id, text, wait_until

ROOT = Path(__file__).resolve().parents[3]
FIXTURES = ROOT / "test/fixtures/redaction"
BASE = "/extensions/export"
EMAIL = "ana.export@example.com"
TOKEN = "ghp_A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8"
# The fixture profile's API key, from config.json: a known secret.
KNOWN = "fixture-key"
# Over 8 KiB: the history preview leaves such arguments out.
PADDING = "# " + "padding " * 1200


class ModelServer:
    """Hugging Face, for one pinned model made of the tiny redaction fixtures."""

    def __init__(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="export-model-"))
        self.files = {
            "onnx/tagger.int8.onnx": (FIXTURES / "tagger.int8.onnx").read_bytes(),
            "tokenizer/tokenizer.json": (FIXTURES / "tokenizer.json").read_bytes(),
        }
        self.requests = 0
        # What the server does to a file: "", "corrupt" or "cut".
        self.fault = ""
        server = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                server.serve(self)

            @override
            def log_message(self, *args: Any, **kwargs: Any) -> None:
                pass

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        onnx, tokenizer = (
            {"bytes": len(body), "sha256": hashlib.sha256(body).hexdigest()}
            for body in self.files.values()
        )
        self.pin = self.root / "model.json"
        self.pin.write_text(
            json.dumps(
                {
                    "repository": "fixture/tagger",
                    "revision": "0" * 40,
                    "origin": f"http://127.0.0.1:{self.httpd.server_address[1]}",
                    "tagger": onnx,
                    "tokenizer": tokenizer,
                }
            )
        )
        self.runner = self.root / "albedo-model"
        shutil.copy(ROOT / "e2e/fixtures/export_fixture_runner.py", self.runner)

    def serve(self, handler: http.server.BaseHTTPRequestHandler) -> None:
        self.requests += 1
        prefix = "/fixture/tagger/resolve/" + "0" * 40 + "/"
        body = self.files.get(handler.path.removeprefix(prefix).split("?")[0])
        if body is None:
            handler.send_error(404)
            return
        start = 0
        ranged = handler.headers.get("Range")
        if ranged:
            start = int(ranged.removeprefix("bytes=").split("-")[0])
        handler.send_response(206 if ranged else 200)
        handler.send_header("Content-Length", str(len(body) - start))
        if ranged:
            handler.send_header(
                "Content-Range", f"bytes {start}-{len(body) - 1}/{len(body)}"
            )
        handler.end_headers()
        if self.fault == "corrupt":
            body = body[:-1] + b"?"
        if self.fault == "cut":
            body = body[: start + (len(body) - start) // 2]
        handler.wfile.write(body[start:])

    @contextlib.contextmanager
    def mode(self, name: str) -> Generator[None]:
        file = self.root / "mode"
        file.write_text(name)
        (self.root / "pid").unlink(missing_ok=True)
        try:
            yield
        finally:
            file.unlink()

    def runner_pid(self) -> int:
        file = self.root / "pid"
        wait_until(
            lambda: file.exists() and file.read_text(), 30, "the runner never started"
        )
        return int(file.read_text())

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        shutil.rmtree(self.root)


@contextlib.contextmanager
def model_server() -> Generator[ModelServer]:
    server = ModelServer()
    try:
        yield server
    finally:
        server.close()


@contextlib.contextmanager
def daemon(
    models: ModelServer,
    replies: list[Reply] | None = None,
    runner: Path | None = None,
) -> Generator[Albedo]:
    queue = list(replies or [])

    def reply(request: dict[str, Any]) -> Reply:
        items = request.get("messages", request.get("input", []))
        if queue and items and items[-1].get("role") == "user":
            return queue.pop(0)
        return text("all done", reasoning=f"reply to {EMAIL} later")

    def prepare(app: Albedo) -> None:
        app.env.setdefault("ALBEDO_MODEL_RUNNER", str(runner or models.runner))
        app.env["ALBEDO_EXPORT_MODEL"] = str(models.pin)
        if library := os.environ.get("ALBEDO_ONNXRUNTIME_LIB"):
            app.env["ALBEDO_ONNXRUNTIME_LIB"] = library
        app.env["HF_HUB_CACHE"] = str(models.root / "cache")

    # Responses: the fixture reports usage there.
    with (
        Provider(reply) as provider,
        Albedo(provider, protocol="responses", prepare=prepare) as app,
    ):
        yield app


def call(
    app: Albedo,
    path: str,
    body: Any = None,
    method: str | None = None,
    headers: dict[str, Any] | None = None,
) -> tuple[int, Any, Any]:
    """The status, headers and JSON body of a request, errors included."""
    try:
        with app.api(BASE + path, body, method=method, headers=headers) as response:
            raw = response.read()
            return response.status, response.headers, json.loads(raw or b"null")
    except urllib.error.HTTPError as failure:
        return failure.code, failure.headers, json.loads(failure.read() or b"null")


def said(app: Albedo, words: str) -> str:
    """A session with one finished turn that starts with `words`."""
    session = app.session()
    say(app, session, words)
    return session


def say(app: Albedo, session: str, words: str) -> None:
    app.prompt(session, words).close()
    app.idle(session)


def start(app: Albedo, session: str, scope: str = "session") -> str:
    export = operation_id()
    status, _, job = call(
        app, f"/sessions/{session}/exports", {"id": export, "scope": scope}, "POST"
    )
    assert status == 202, job
    return export


def settled(app: Albedo, export: str) -> dict[str, Any]:
    def done() -> dict[str, Any] | None:
        job = call(app, f"/exports/{export}")[2]
        return None if job["state"] == "running" else job

    return wait_until(done, 60, "the export never settled")


def reviewable(app: Albedo, export: str) -> dict[str, Any]:
    """The job of an export that must succeed."""
    job = settled(app, export)
    assert job["state"] == "review", job["error"]
    return job


def failure(app: Albedo, export: str) -> str:
    """The code of an export that must fail and leave nothing behind."""
    job = settled(app, export)
    assert job["state"] == "failed", job
    assert job["archive"] is None
    assert not directory(app, export).exists()
    assert call(app, f"/exports/{export}/preview")[0] == 409
    return job["error"]["code"]


def directory(app: Albedo, export: str) -> Path:
    return app.home / "export/jobs" / export


def preview(app: Albedo, export: str) -> list[str]:
    """Every row of the redacted copy, its pieces joined."""
    rows: dict[int, str] = {}
    query = "?limit=3"
    while True:
        status, _, page = call(app, f"/exports/{export}/preview{query}")
        assert status == 200, page
        for item in page["items"]:
            rows[item["line"]] = rows.get(item["line"], "") + item["text"]
        if page["next"] is None:
            return [rows[line] for line in sorted(rows)]
        query = f"?limit=3&next={page['next']}"


def download(
    app: Albedo, export: str, headers: dict[str, Any] | None = None
) -> tuple[int, Any, bytes]:
    with app.api(f"{BASE}/exports/{export}/archive", headers=headers) as response:
        return response.status, response.headers, response.read()


def marked(event: Any, finding: dict[str, Any]) -> str:
    """The text a finding points at, following its JSON Pointer."""
    parts = [
        part.replace("~1", "/").replace("~0", "~")
        for part in finding["path"].split("/")[1:]
    ]
    key = parts.pop() if finding["target"] == "key" else None
    for part in parts:
        event = event[int(part)] if isinstance(event, list) else event[part]
    return (key or event)[finding["start"] : finding["end"]]


def test_an_export_fetches_its_model_redacts_and_waits_for_approval() -> None:
    code = f"print('reach {EMAIL} with {TOKEN} and {KNOWN}')\n{PADDING}"
    reply = Reply("python", code, tool_arguments={"code": code, "title": KNOWN})
    with model_server() as models, daemon(models, [reply]) as app:
        session = said(app, f'é😀 "quoted"\n\tmy mail is {EMAIL}; the key is {KNOWN}')
        before = app.history(session)

        # Nothing downloads until a person starts an export.
        model = call(app, "/model")[2]
        assert (model["state"], model["owner"], models.requests) == ("absent", None, 0)
        assert model["bytes_missing"] == model["bytes_total"]

        export = start(app, session)
        # The same id and intent replays; another intent conflicts.
        again = {"id": export, "scope": "session"}
        assert call(app, f"/sessions/{session}/exports", again, "POST")[0] == 200
        other = {"id": export, "scope": "turn"}
        status, _, conflict = call(app, f"/sessions/{session}/exports", other, "POST")
        assert (status, conflict["code"]) == (409, "export_conflict")

        job = reviewable(app, export)
        assert job["progress"]["done"] == job["progress"]["total"] > 0
        model = call(app, "/model")[2]
        assert (model["state"], model["owner"]) == ("ready", "albedo")

        rows = preview(app, export)
        assert len(rows) == job["lines"]
        for secret in (EMAIL, TOKEN, KNOWN):
            assert secret not in "\n".join(rows)

        # Full arguments, linked to their result and to the model's requests.
        events = [json.loads(row) for row in rows]
        called = next(e for e in events if e["type"] == "tool_call")
        assert len(called["arguments"]["code"]) > 8192
        result = next(e for e in events if e["type"] == "tool_result")
        assert result["call_id"] == called["call_id"]
        requests = {e["request_id"]: e for e in events if e["type"] == "request"}
        turns = [r for r in requests.values() if r["kind"] == "turn"]
        assert turns
        assert all(r["usage"]["input_tokens"] for r in turns)
        assert {e["request_id"] for e in events if e.get("request_id")} <= set(requests)

        # Findings point at markers in the redacted copy.
        findings = call(app, f"/exports/{export}/findings")[2]["items"]
        assert {"email", "known_secret"} <= {f["category"] for f in findings}
        for finding in findings:
            found = marked(events[finding["line"] - 1], finding)
            assert found.startswith("[REDACTED:" + finding["category"]), found

        archive = approved(app, export)
        with zipfile.ZipFile(io.BytesIO(archive)) as bundle:
            assert bundle.testzip() is None
            names = ["trace.jsonl", "redaction-report.json", "manifest.json"]
            assert bundle.namelist() == names
            bodies = [bundle.read(name).decode() for name in names]
        assert bodies[0] == "".join(row + "\n" for row in rows)
        for body in bodies:
            assert not any(secret in body for secret in (EMAIL, TOKEN, KNOWN))
        digest = hashlib.sha256(bodies[0].encode()).hexdigest()
        assert json.loads(bodies[2])["entries"][0]["sha256"] == digest

        # The history is as it was, and removal leaves it so.
        assert call(app, f"/exports/{export}", method="DELETE")[0] == 204
        assert not directory(app, export).exists()
        assert app.history(session) == before

        # A second export finds the model it already has.
        fetched = models.requests
        reviewable(app, start(app, session))
        assert models.requests == fetched

        # Removing the model frees its space.
        assert call(app, "/model", method="DELETE")[2]["state"] == "absent"


def approved(app: Albedo, export: str) -> bytes:
    """Approves an export in review, checking the gate, and downloads it."""
    with pytest.raises(urllib.error.HTTPError) as early:
        download(app, export)
    assert early.value.code == 409
    _, headers, _ = call(app, f"/exports/{export}")
    path, reviewed = f"/exports/{export}/approve", {"reviewed": True}
    stale = call(app, path, reviewed, "POST", {"If-Match": '"export-stale-0"'})
    assert stale[0] == 412
    status, _, ready = call(app, path, reviewed, "POST", {"If-Match": headers["ETag"]})
    assert (status, ready["state"]) == (200, "ready")
    status, headers, archive = download(app, export)
    assert status == 200
    assert "attachment" in headers["Content-Disposition"]
    assert hashlib.sha256(archive).hexdigest() == ready["archive"]["sha256"]
    ranged = {"Range": "bytes=100-", "If-Range": headers["ETag"]}
    status, _, tail = download(app, export, ranged)
    assert (status, tail) == (206, archive[100:])
    return archive


def test_a_turn_export_stops_at_its_boundary_and_goes_with_its_session() -> None:
    with model_server() as models, daemon(models) as app:
        session = said(app, "first question")
        say(app, session, "second question")
        with models.mode("hang"):
            export = start(app, session, "turn")
            # A turn that follows the click stays out of the copy.
            say(app, session, "third question")
            pid = models.runner_pid()
            # The daemon answers, and refuses a second export, while one runs.
            body = {"id": operation_id(), "scope": "session"}
            status, _, busy = call(app, f"/sessions/{session}/exports", body, "POST")
            assert (status, busy["code"]) == (409, "export_busy")
            assert call(app, "/model", method="DELETE")[0] == 409
            wait_until(
                lambda: call(app, f"/exports/{export}")[2]["progress"]["total"],
                30,
                "the scan never started",
            )
            status, _, job = call(app, f"/exports/{export}/cancel", method="POST")
            assert (status, job["state"]) == (200, "cancelled")
            wait_until(lambda: not alive(pid), 10, "the runner outlived its export")
            assert not directory(app, export).exists()

        export = start(app, session, "turn")
        reviewable(app, export)
        copy = "\n".join(preview(app, export))
        assert "third question" in copy
        assert "second question" not in copy

        app.delete_tree(session)
        assert call(app, f"/exports/{export}")[0] == 404
        # The next export sweeps the files no job owns any more.
        settled(app, start(app, said(app, "hello")))
        assert not directory(app, export).exists()


def test_failures_say_why_and_leave_nothing() -> None:
    with model_server() as models, daemon(models) as app:
        session = said(app, "hello")
        models.fault = "corrupt"
        assert failure(app, start(app, session)) == "download_damaged"
        assert call(app, "/model")[2]["bytes_missing"] > 0

        # A download that breaks off continues where it stopped.
        models.fault = "cut"
        assert failure(app, start(app, session)) == "download_stopped"
        model = call(app, "/model")[2]
        assert model["state"] == "partial"
        assert 0 < model["bytes_missing"] < model["bytes_total"]
        models.fault = ""
        reviewable(app, start(app, session))

        with models.mode("crash"):
            assert failure(app, start(app, session)) == "worker_failed"

        with models.mode("hang"):
            export = start(app, session)
            pid = models.runner_pid()
            app.restart()
            wait_until(lambda: not alive(pid), 10, "the runner outlived its daemon")
            assert failure(app, export) == "interrupted"

        # A credential file the export cannot read must not switch its pass off.
        (app.home / "creds.json").write_text("{half written")
        assert failure(app, start(app, session)) == "credentials_unreadable"


@pytest.mark.skipif(
    "ALBEDO_MODEL_RUNNER" not in os.environ,
    reason="ALBEDO_MODEL_RUNNER names no built albedo-model",
)
def test_the_native_runner_finds_what_only_the_model_knows() -> None:
    runner = Path(os.environ["ALBEDO_MODEL_RUNNER"])
    with model_server() as models, daemon(models, runner=runner) as app:
        session = said(app, "alice wrote with zqkey")
        export = start(app, session)
        job = reviewable(app, export)
        assert "alice" not in "\n".join(preview(app, export))
        assert "person" in {c["category"] for c in job["categories"]}
