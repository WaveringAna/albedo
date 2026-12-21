"""Drive `nexus login --paste-code` under a pseudo-terminal for a sign-in.

The daemon starts this helper for a nexus sign-in. It runs the nexus CLI
(`NEXUS_CLI`) as `login --browser --json --no-open --paste-code --force`, on
a pseudo-terminal so the CLI takes the pasted code from a terminal. `--force`
replaces the machine's key, which is what signing in from albedo asks for.
Events go out as JSON lines:

    {"type": "authorize_url", "url": ...}   the page to open
    {"type": "need_code"}                   the CLI is waiting for the code
    {"type": "failed", "error": ...}        the CLI gave up, with its reason

Requests come in as JSON lines with an `id`:

    {"id": 1, "op": "code", "code": "..."}  paste the code; reply when done
    {"id": 2, "op": "stop"}                 end the CLI; reply when gone

A reply is `{"type": "reply", "id": N, "ok": true}` or `{"ok": false,
"error": ...}`. Nothing the CLI prints reaches stdout except these lines, and
the pasted code is never echoed into them. Logs go to stderr.
"""

import codecs
import contextlib
import json
import os
import pty
import re
import select
import signal
import subprocess
import sys
import termios
import threading
import time

ANSI = re.compile(
    r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[@-_]"
)
PROMPT = re.compile(r"Paste the (?:new )?code")
CODE_SECONDS = 90.0
STOP_SECONDS = 5.0


def error_text(value: object) -> str:
    """The message of a CLI error, which is a `{code, message}` object."""
    if isinstance(value, dict):
        for key in ("message", "code"):
            text = value.get(key)
            if isinstance(text, str) and text.strip():
                return text.strip()
        return ""
    if isinstance(value, str):
        return value.strip()
    return ""


def emit(value: dict[str, object]) -> None:
    """Write one JSON event line and flush it."""
    sys.stdout.write(json.dumps(value, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def reply(request_id: object, *, ok: bool, error: str | None = None) -> None:
    """Answer a numbered request."""
    answer: dict[str, object] = {"type": "reply", "id": request_id, "ok": ok}
    if not ok:
        answer["error"] = error or "the nexus CLI refused the sign-in"
    emit(answer)


class SignIn:
    """One `nexus login --paste-code` process on a pseudo-terminal."""

    def __init__(self, cli: str) -> None:
        """Start the CLI and the reader that turns its output into events."""
        args = [
            cli,
            "login",
            "--browser",
            "--json",
            "--no-open",
            "--paste-code",
            "--force",
        ]
        self.master, slave = pty.openpty()
        attributes = termios.tcgetattr(slave)
        attributes[3] &= ~termios.ECHO
        termios.tcsetattr(slave, termios.TCSANOW, attributes)
        self.proc = subprocess.Popen(  # noqa: S603 -- runs the user's nexus CLI
            args,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            start_new_session=True,
            close_fds=True,
        )
        os.close(slave)
        self.lock = threading.Lock()
        self.partial: str = ""
        self.decoder = codecs.getincrementaldecoder("utf-8")("replace")
        self.result: dict[str, object] | None = None
        self.prompts = 0
        self.urls = 0
        self.exited = threading.Event()
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()

    def _read(self) -> None:
        """Read the pseudo-terminal until the CLI exits, then drain it."""
        while True:
            try:
                ready, _, _ = select.select([self.master], [], [], 0.2)
            except OSError, ValueError:
                break
            if ready:
                try:
                    chunk = os.read(self.master, 65536)
                except OSError:
                    break
                if not chunk:
                    break
                self._feed(self.decoder.decode(chunk))
            elif self.proc.poll() is not None:
                break
        self._drain()
        self.exited.set()

    def _drain(self) -> None:
        """Read what the CLI wrote before it exited."""
        for _ in range(50):
            try:
                ready, _, _ = select.select([self.master], [], [], 0.05)
                if not ready:
                    break
                chunk = os.read(self.master, 65536)
            except OSError, ValueError:
                break
            if not chunk:
                break
            self._feed(self.decoder.decode(chunk))
        rest_bytes = self.decoder.decode(b"", final=True)
        if rest_bytes:
            self._feed(rest_bytes)
        with self.lock:
            rest, self.partial = self.partial, ""
        if rest.strip():
            self._line(rest)

    def _feed(self, text: str) -> None:
        """Split output into lines, report JSON events and the code prompt."""
        with self.lock:
            self.partial += ANSI.sub("", text)
            while (found := PROMPT.search(self.partial)) is not None:
                head, tail = self.partial[: found.start()], self.partial[found.end() :]
                self._lines(head)
                self.prompts += 1
                emit({"type": "need_code"})
                # an event on the prompt's own line is dropped
                if "\n" in tail:
                    self.partial = tail.split("\n", 1)[1]
                else:
                    self.partial = ""
            lines = self.partial.split("\n")
            self.partial = lines.pop()
            self._lines("\n".join(lines))

    def _lines(self, text: str) -> None:
        """Read every complete line in `text`."""
        for line in text.split("\n"):
            self._line(line)

    def _line(self, line: str) -> None:
        """Read one output line: NDJSON events carry the sign-in state."""
        line = line.strip("\r \t")
        if not line.startswith("{"):
            return
        try:
            data = json.loads(line)
        except ValueError:
            return
        if not isinstance(data, dict):
            return
        kind = data.get("type")
        if kind == "authorize_url":
            url = data.get("url")
            if isinstance(url, str) and url:
                self.urls += 1
                emit({"type": "authorize_url", "url": url})
        elif kind == "result":
            self.result = data
            if data.get("ok") is not True:
                emit(
                    {
                        "type": "failed",
                        "error": error_text(data.get("error"))
                        or "the nexus CLI refused the sign-in",
                    }
                )

    def outcome(self) -> tuple[bool, str | None]:
        """Whether the CLI stored a key, and why not when it did not."""
        if self.result is not None and self.result.get("ok") is True:
            return True, None
        failure = ""
        if self.result is not None:
            failure = error_text(self.result.get("error"))
        return False, failure or "the nexus CLI exited before signing in"

    def submit(self, code: str) -> tuple[bool, str | None]:
        """Write the pasted code to the CLI and wait for it to finish."""
        if not code:
            return False, "paste the code the sign-in page shows"
        if self.exited.is_set():
            return self.outcome()
        with self.lock:
            prompts, urls = self.prompts, self.urls
        try:
            os.write(self.master, (code + "\r").encode())
        except OSError:
            return self.outcome()
        deadline = time.monotonic() + CODE_SECONDS
        while time.monotonic() < deadline:
            if self.exited.wait(0.1):
                return self.outcome()
            with self.lock:
                # a new prompt or a new authorize url both mean the code was refused
                refused = self.prompts > prompts or self.urls > urls
            if refused:
                return (
                    False,
                    "the code was not accepted; start again and paste a new one",
                )
        return False, "the nexus CLI did not finish signing in"

    def stop(self) -> None:
        """End the CLI, politely then not."""
        if self.proc.poll() is None:
            with contextlib.suppress(OSError):
                os.write(self.master, b"\x03")
            try:
                self.proc.wait(timeout=STOP_SECONDS)
            except subprocess.TimeoutExpired:
                self.proc.send_signal(signal.SIGKILL)
                self.proc.wait(timeout=STOP_SECONDS)
        self.exited.set()
        with contextlib.suppress(OSError):
            os.close(self.master)


def handle(sign: SignIn, request: dict[str, object]) -> None:
    """Run one request line from the daemon."""
    request_id = request.get("id")
    op = request.get("op")
    if op == "code":
        ok, error = sign.submit(str(request.get("code", "")))
        reply(request_id, ok=ok, error=error)
    elif op == "stop":
        sign.stop()
        reply(request_id, ok=True)
    else:
        reply(request_id, ok=False, error=f"unknown op: {op}")


def main() -> int:
    """Run the helper until stdin closes."""
    cli = os.environ.get("NEXUS_CLI", "nexus")
    sign = SignIn(cli)
    try:
        for raw in sys.stdin:
            try:
                request = json.loads(raw)
            except ValueError:
                continue
            if isinstance(request, dict):
                handle(sign, request)
    finally:
        sign.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
