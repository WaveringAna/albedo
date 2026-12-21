"""The nexus sign-in helper against a stand-in nexus CLI, over its JSON lines.

The stand-in answers like the real CLI's `--paste-code` path: a first prompt,
a fresh authorize url and a "Paste the new code" prompt after a refused code,
an `{code, message}` error object on failure, and it echoes what it reads so
the tests can see the pasted code never reaches the helper's stdout.
"""

import json
import os
import subprocess
import sys
import threading
from pathlib import Path
from typing import Any

import subproc

ROOT = Path(__file__).resolve().parents[3]
HELPER = ROOT / "python" / "runtime/services/albedo_nexus_login.py"

FIRST_URL = "https://example.test/nexus?state=s1"
RETRY_URL = "https://example.test/nexus?state=s2"

FAKE_CLI = """#!/bin/sh
if [ "$1" = "login" ]; then
  printf '{"type":"authorize_url","url":"https://example.test/nexus?state=s1"}\n'
  printf '{"type":"waiting"}\n'
  question="  Paste the code shown in your browser: "
  while true; do
    printf '%s' "$question" >&2
    IFS= read -r code
    printf 'the terminal read: %s\n' "$code"
    if [ "$code" = "good-code" ]; then
      printf '{"type":"exchanging"}\n'
      printf '{"type":"result","ok":true,"reused":false}\n'
      exit 0
    fi
    if [ "$code" = "fail-code" ]; then
      printf '{"type":"result","ok":false,"error":'
      printf '{"code":"server_error",'
      printf '"message":"Sign-in failed unexpectedly. Try again."}}\n'
      exit 1
    fi
    printf '{"type":"authorize_url","url":"https://example.test/nexus?state=s2"}\n'
    printf '  Paste the new code (or press Enter to stop): ' >&2
    IFS= read -r code
    printf 'the terminal read: %s\n' "$code"
    exit 1
  done
fi
exit 1
"""


class Helper:
    def __init__(self, cli: Path) -> None:
        env = dict(os.environ)
        env["NEXUS_CLI"] = str(cli)
        self.proc = subproc.popen(
            [sys.executable, "-u", str(HELPER)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=env,
            text=True,
        )
        self.seen: list[dict[str, Any]] = []
        self.raw: list[str] = []
        self._cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self) -> None:
        assert self.proc.stdout is not None
        for line in self.proc.stdout:
            self.raw.append(line)
            event = json.loads(line)
            with self._cond:
                self.seen.append(event)
                self._cond.notify_all()

    def wait_for(self, kind: str, timeout: float = 10.0) -> dict[str, Any]:
        with self._cond:
            found = self._cond.wait_for(
                lambda: any(e.get("type") == kind for e in self.seen), timeout=timeout
            )
            assert found, f"no {kind} event in {self.seen}"
            return next(e for e in self.seen if e.get("type") == kind)

    def request(self, request_id: int, **fields: Any) -> dict[str, Any]:
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps({"id": request_id, **fields}) + "\n")
        self.proc.stdin.flush()
        with self._cond:
            found = self._cond.wait_for(
                lambda: any(
                    e.get("type") == "reply" and e.get("id") == request_id
                    for e in self.seen
                ),
                timeout=15,
            )
            assert found, f"no reply for {request_id} in {self.seen}"
            return next(
                e
                for e in self.seen
                if e.get("type") == "reply" and e.get("id") == request_id
            )

    def finish(self) -> int:
        if self.proc.stdin is not None:
            self.proc.stdin.close()
        return self.proc.wait(timeout=15)


def make_cli(tmp_path: Path) -> Path:
    path = tmp_path / "nexus"
    path.write_text(FAKE_CLI)
    path.chmod(0o755)
    return path


def test_a_pasted_code_lets_the_cli_finish(tmp_path: Path) -> None:
    helper = Helper(make_cli(tmp_path))
    assert helper.wait_for("authorize_url")["url"] == FIRST_URL
    helper.wait_for("need_code")
    assert helper.request(1, op="code", code="good-code") == {
        "type": "reply",
        "id": 1,
        "ok": True,
    }
    assert helper.finish() == 0


def test_a_refused_code_is_reported_at_once(tmp_path: Path) -> None:
    helper = Helper(make_cli(tmp_path))
    helper.wait_for("need_code")
    refused = helper.request(1, op="code", code="wrong-code")
    # the CLI is still waiting for a second code
    assert refused["ok"] is False
    assert "not accepted" in refused["error"]
    assert not any(e.get("type") == "failed" for e in helper.seen)
    helper.request(2, op="stop")


def test_a_failed_result_keeps_the_clis_message(tmp_path: Path) -> None:
    helper = Helper(make_cli(tmp_path))
    helper.wait_for("need_code")
    failed = helper.request(1, op="code", code="fail-code")
    assert failed["ok"] is False
    assert failed["error"] == "Sign-in failed unexpectedly. Try again."
    assert (
        helper.wait_for("failed")["error"] == "Sign-in failed unexpectedly. Try again."
    )
    helper.finish()


def test_the_pasted_code_never_reaches_the_helpers_stdout(tmp_path: Path) -> None:
    helper = Helper(make_cli(tmp_path))
    helper.wait_for("need_code")
    assert helper.request(1, op="code", code="good-code")["ok"] is True
    helper.finish()
    assert not any("good-code" in line for line in helper.raw)


def test_stopping_ends_a_waiting_cli(tmp_path: Path) -> None:
    helper = Helper(make_cli(tmp_path))
    helper.wait_for("need_code")
    assert helper.request(1, op="stop")["ok"] is True
    assert helper.finish() == 0
