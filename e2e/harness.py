"""Fixtures for offline end-to-end tests, run by pytest.

A provider is a scripted model (``fake_provider.py``, re-exported here): its
callback receives each decoded request and returns ``text(...)``,
``python(...)``, ``error(...)``, or a custom ``Reply``. Streaming wire
formats are served, picked by the request path: Chat Completions, OpenAI
Responses, Anthropic Messages and Gemini ``generateContent``. Shared protocol
tests do not establish provider authentication or service behaviour.
``Provider(catalog=...)`` also serves a local models catalog. A provider is a
context manager; its route is released when its block ends.

``Albedo`` boots a private daemon for its ``with`` block: its own home, booted
from the run's snapshot after the fixture's ``prepare(app)``, and discarded
when the block ends. A test may change global settings, the environment, or
restart its daemon, and never restores what it changed. ``Albedo(daemon=...)``
runs a fixture on a daemon the caller owns instead. ``app.peer(name)`` boots a
second daemon, such as the target of a move, discarded with the fixture. When
the block raises, the daemon's log and each peer's are attached to the error.
``providers={}`` leaves the daemon unconfigured.
Setting ``app.daemon.open_files = (soft, hard)`` in ``prepare`` boots that
daemon under an open-file limit. Boot and restart use ``albedo daemon`` to
validate readiness without listing or formatting every stored session; scenarios
that exercise session listing do so explicitly.
``app.delete_tree(session)`` deletes a session and its descendants and returns
the outcome. ``write_extensions(settings)`` replaces extensions.json without
letting the daemon reach the network, and ``store_secrets(section, value)`` writes a
creds.json section such as the OAuth ``accounts`` or ``mcp`` server secrets.
A response ``Reply(..., usage=None)`` omits provider usage.
A ``python(...)`` cell that starts with ``LOOPBACK_REMOTE`` has ``rem`` bound to
a remote connection whose ssh runs everything on this machine.

Example::

    from harness import Albedo, Provider, text

    def test_hello() -> None:
        reply = Provider(lambda request: text("hello"))
        with reply as provider, Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "say hello").close()
            app.idle(session)
            assert provider.requests
"""

import atexit
import contextlib
import errno
import fcntl
import http.client
import io
import json
import os
import re
import resource
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import uuid
from collections.abc import Callable, Iterator, Mapping
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Never, Self, cast, override

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "test"))

import fake_provider
import scratch
import subproc
import wait
from fake_provider import Reply as Reply
from fake_provider import error as error
from fake_provider import python as python
from fake_provider import text as text
from scenario_support._ws_support import session_batch

ROOT = Path(__file__).resolve().parents[1]

scratch.claim("e2e")
# Concurrent tests hold hundreds of connections between them, past the 256 open
# files a macOS shell starts with. Like Go, lift the soft limit, to at most
# macOS's OPEN_MAX. Daemons boot on it unless a test pins their own.
_, _hard_files = resource.getrlimit(resource.RLIMIT_NOFILE)
resource.setrlimit(resource.RLIMIT_NOFILE, (min(_hard_files, 10240), _hard_files))
# A test daemon needs two schedulers, and busy-waiting ones make every boot
# pin all cores of the machine.
TEST_VM_FLAGS = "+S 2:2 +SDcpu 2:2 +sbwt none +sbwtdcpu none +sbwtdio none"
# The standbys this run's CLIs start (robot-docs/runtime.md, "standby") live
# here, never shared with another run, and shutdown() stops them. Short, for
# the socket path limit.
STANDBY_DIR = Path(tempfile.mkdtemp(prefix="albedo-standby-", dir="/tmp"))
# Named provider settings supplement credential suffixes used by the dynamic
# models catalog. Keep this policy in sync with Go's providerEnvironment.
PROVIDER_ENVIRONMENT = (
    "ALIBABA_BASE_URL",
    "COPILOT_GITHUB_WEB",
    "COPILOT_GITHUB_API",
    "MISTRAL_BASE_URL",
    "OPENCODE_CONSOLE_SERVER",
    "OPENCODE_GO_BASE_URL",
    "OPENCODE_ZEN_BASE_URL",
    "PERPLEXITY_BASE_URL",
    "AWS_BEARER_TOKEN_BEDROCK",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_PROFILE",
    "AWS_REGION",
    "AWS_DEFAULT_REGION",
    "AWS_CONFIG_FILE",
    "AWS_SHARED_CREDENTIALS_FILE",
    "GOOGLE_APPLICATION_CREDENTIALS",
    "GOOGLE_VERTEX_PROJECT",
    "GOOGLE_VERTEX_LOCATION",
)
# Extension settings that keep a daemon off the network: the models catalog
# never refreshes by itself and the model facts fetch no remote copy.
OFFLINE: dict[str, Any] = {"models": {"refreshHours": 0}, "modelFacts": {"url": None}}
# What every test daemon boots with unless its fixture writes its own: offline,
# with the OpenAI-compatible proxy and webhook intake on. The file's `enabled`
# section is what the settings API calls `defaults`.
DEFAULT_EXTENSIONS: dict[str, Any] = {
    **OFFLINE,
    "enabled": {"proxy": True, "webhooks": True},
}


def operation_id(timestamp: int | None = None) -> str:
    """Generate one UUIDv7 action identity, optionally at a fixture time."""
    milliseconds = int(time.time() * 1000) if timestamp is None else timestamp
    bits = (milliseconds << 80) | (7 << 76) | secrets.randbits(76)
    bits = (bits & ~(3 << 62)) | (2 << 62)
    return str(uuid.UUID(int=bits))


@dataclass
class _State:
    # The launcher of this run's daemon build; see snapshot_daemon().
    executable: str | None = None


_daemons: list[Daemon] = []
_STATE = _State()
_daemons_lock = threading.RLock()
# mist closes a keep-alive connection after 10 idle seconds; one idle for less
# than this is reused, so a request never races the daemon closing it.
KEEP_ALIVE_SECONDS = 5
# How long one daemon request may take to answer. A test daemon answers in
# milliseconds; a run that shares its machine with others may raise this.
REQUEST_SECONDS: int = 20


Provider = fake_provider.Provider


class _Connection(http.client.HTTPConnection):
    """A daemon connection that notes when it can carry the next request."""

    def __init__(self, port: int, token: str) -> None:
        super().__init__("127.0.0.1", port, timeout=REQUEST_SECONDS)
        self.token = token
        self.response_class = _Response
        self.used_at = time.monotonic()
        self.reusable = True
        self.response: _Response | None = None

    def idle(self) -> bool:
        """Whether the next request may go out on this connection: its last
        response is done with and the daemon has not dropped it yet."""
        return (
            self.sock is not None
            and self.reusable
            and (self.response is None or self.response.isclosed())
            and time.monotonic() - self.used_at < KEEP_ALIVE_SECONDS
        )

    def exchange(
        self,
        method: str,
        path: str,
        payload: bytes | None,
        headers: dict[str, Any],
    ) -> _Response:
        """Send one request and track its response for keep-alive reuse."""
        self.used_at = time.monotonic()
        try:
            self.request(method, path, payload, headers)
            response = cast("_Response", self.getresponse())
        except BaseException:
            self.close()
            raise
        response.attach(self)
        self.response = response
        return response

    def retire(self) -> None:
        """Stop reusing this connection, closing it now if no response is open."""
        self.reusable = False
        if self.response is None or self.response.isclosed():
            self.close()

    def mark_unusable(self) -> None:
        """Mark this connection non-reusable after an undrainable response."""
        self.reusable = False

    def finish_response(self, *, will_close: bool) -> None:
        """Record response completion and close if the connection cannot be reused."""
        self.used_at = time.monotonic()
        if will_close or not self.reusable:
            self.close()


class _Response(http.client.HTTPResponse):
    """Closing drains a short unread body so the connection can be reused;
    a body of unknown or long length gives the connection up instead."""

    connection: _Connection | None = None

    def attach(self, connection: _Connection) -> None:
        self.connection = connection

    def _drain_for_reuse(self, connection: _Connection) -> None:
        if self.isclosed():
            return
        if self.length is None or self.length > 1 << 20:
            connection.mark_unusable()
            return
        try:
            self.read()
        except OSError, http.client.HTTPException:
            connection.mark_unusable()

    @override
    def close(self) -> None:
        if self.headers is None:
            # begin() died before any status line: there is no body to drain,
            # and reading headers here would mask the error that stopped it.
            super().close()
            return
        connection = self.connection
        if connection is not None:
            self._drain_for_reuse(connection)
        super().close()
        if connection is not None:
            connection.finish_response(will_close=self.will_close)


def log_tail(path: Path, offset: int = 0) -> str:
    try:
        with path.open("rb") as log:
            log.seek(0, os.SEEK_END)
            log.seek(max(offset, log.tell() - 8000))
            return log.read(8000).decode(errors="replace")
    except FileNotFoundError:
        return ""


class Daemon:
    """One daemon and its hermetic home, stopping with this process."""

    def __init__(
        self,
        name: str,
        *,
        env: Mapping[str, str] | None = None,
        boot_action: Callable[[Daemon], Any] | None = None,
    ) -> None:
        self.lock = threading.RLock()
        # Resolved, so a path the daemon reports through a symlink (macOS /tmp) matches.
        self.root = Path(tempfile.mkdtemp(prefix=f"{name}-")).resolve()
        self.home = self.root / "home"
        self.home.mkdir()
        (self.root / "user-home").mkdir()
        # Nothing of the developer's albedo setup reaches the daemon.
        self.env = dict(
            {
                key: value
                for key, value in os.environ.items()
                if key not in PROVIDER_ENVIRONMENT
                and not key.endswith(("_API_KEY", "_TOKEN"))
                and key not in ("HOME", "ERL_FLAGS")
                and not key.startswith("ALBEDO_")
            },
            HOME=str(self.root / "user-home"),
            ALBEDO_HOME=str(self.home),
            ALBEDO_ROOT=str(ROOT),
            ALBEDO_NO_BROWSER="1",
            ALBEDO_SYSTEMCTL=str(self.root / "no-systemctl"),
            ALBEDO_LAUNCHCTL=str(self.root / "no-launchctl"),
            ALBEDO_PARENT_PID=str(os.getpid()),
            ALBEDO_STANDBY_DIR=str(STANDBY_DIR),
            ERL_FLAGS=TEST_VM_FLAGS,
            # Test daemons do not need the package-upgrade safety preload; the
            # daemon preload test removes this opt-out before it boots.
            ALBEDO_PRELOAD="0",
            ALBEDO_IDLE_SECONDS="10",
            # Kernels outlive a stopped daemon only this long; one whose home
            # is removed leaves at once.
            ALBEDO_KERNEL_GRACE_SECONDS="30",
            # An OS-picked intake port, so test daemons never take 8088 from
            # the developer's daemon.
            ALBEDO_WEBHOOK_PORT="0",
            ALBEDO_MCP_SECRET="configured-secret",
            ALBEDO_MCP_CLOSED=str(self.root / "closed"),
            ALBEDO_MCP_AMBIENT="must-not-reach-the-server",
        )
        self.env["ALBEDO_DAEMON"] = snapshot_daemon()
        if "ALBEDO_TEST_CLI" in os.environ:
            self.env["ALBEDO_TEST_CLI"] = os.environ["ALBEDO_TEST_CLI"]
        # The pairing helper test.sh builds; the daemon runs it to check relays.
        if "ALBEDO_IROH_BIN" in os.environ:
            self.env["ALBEDO_IROH_BIN"] = os.environ["ALBEDO_IROH_BIN"]
        # Opt-in: NAME=VALUE pairs, space separated, for every test daemon, so
        # the whole suite can run under a non-default daemon setting. A test's
        # own `prepare` still overrides them.
        for pair in os.environ.get("ALBEDO_E2E_DAEMON_ENV", "").split():
            name, _, value = pair.partition("=")
            self.env[name] = value
        # A (soft, hard) open-file limit the CLI, and so the daemon it boots,
        # starts under; None passes on the test process's own.
        self.open_files: tuple[int, int] | None = None
        # The environment before any fixture prepared it.
        self.pristine_env = dict(self.env)
        if env:
            self.env.update(env)
        self.connection: Any = None
        self.base: Any = None
        self._pid: int | None = None
        self._local = threading.local()
        self.boot_action: Callable[[Daemon], Any] | None = boot_action
        self._launchers: list[subprocess.Popen[bytes]] = []
        self._commands: list[subprocess.Popen[Any]] = []
        with _daemons_lock:
            _daemons.append(self)

    @property
    def booted(self) -> bool:
        return self._pid is not None

    def boot(self) -> None:
        """Start the daemon; its fixture boots it after its prepare."""
        extensions = self.home / "extensions.json"
        if not extensions.exists():
            extensions.write_text(json.dumps(DEFAULT_EXTENSIONS))
        if self.boot_action is not None:
            self.boot_action(self)
        self.cli("daemon")
        self._refresh()

    def family_revision(self, session_id: str) -> Any:
        """The family revision a workspace move or subtree deletion is
        conditional on. The configuration resource carries none; the session
        representation does."""
        with self.api(f"/sessions/{session_id}?tail=0") as response:
            return json.load(response)["family_revision"]

    def delete_tree(self, session: str) -> dict[str, Any] | None:
        """Delete a session and its descendants; the outcome, or None when the
        session is already gone."""
        try:
            with self.api(f"/sessions/{session}/configuration") as response:
                response.read()
                etag = response.headers["ETag"]
            family = self.family_revision(session)
            with self.api(
                f"/sessions/{session}?scope=subtree&family_revision={family}",
                method="DELETE",
                headers={"If-Match": etag},
            ) as response:
                return json.load(response)
        except urllib.error.HTTPError as refused:
            if refused.code in (404, 410):
                return None
            raise

    def start_launcher(self) -> subprocess.Popen[bytes]:
        """Run the real launcher directly, retaining its log and process owner."""
        with (self.home / "daemon.log").open("ab") as log:
            process = subproc.popen(
                [self.env["ALBEDO_DAEMON"]],
                cwd=ROOT,
                env=self.env,
                stdout=log,
                stderr=log,
            )
        self._launchers.append(process)
        # Direct launches are our children. Reap them as soon as they exit so
        # another CLI can observe that the old daemon is gone during upgrade.
        threading.Thread(target=process.wait, daemon=True).start()
        return process

    def await_ready(self, timeout: float = 20) -> None:
        """Adopt the published endpoint once its authenticated API answers."""

        def ready() -> bool:
            try:
                self._refresh()
                with self.api("/server") as response:
                    return json.load(response)["state"] == "ready"
            except OSError, ValueError, http.client.HTTPException:
                return False

        if not wait.poll_until(ready, timeout, interval=0.02):
            self._fail("launcher did not publish an authenticated endpoint")

    def start_cli(self, *args: str, **streams: Any) -> subprocess.Popen[Any]:
        """Start a CLI command whose input or cancellation the fixture controls."""
        process = subproc.popen(
            [self.env.get("ALBEDO_TEST_CLI", str(ROOT / "cli/bin/albedo")), *args],
            cwd=ROOT,
            env=self.env,
            **streams,
        )
        self._commands.append(process)
        return process

    def _refresh(self) -> None:
        self.connection = json.loads((self.home / "daemon.json").read_text())
        self.base = f"http://127.0.0.1:{self.connection['port']}"
        if self.connection["pid"] != self._pid:
            # A new PID is valid only after the old daemon has exited.
            if self._pid is not None and alive(self._pid):
                raise AssertionError(f"a second daemon started in {self.home}")
            self._pid = self.connection["pid"]

    def restart(
        self, *, crash: bool = False, prepare: Callable[[], Any] | None = None
    ) -> None:
        """Replace the daemon under the same home, preparing storage between."""
        if crash:
            assert self._pid is not None
            os.kill(self._pid, signal.SIGKILL)
            # SIGKILL is asynchronous: a CLI started before the process is gone
            # reads the dead daemon's record and finds nothing listening.
            if not self._gone(timeout=15):
                self._fail("daemon did not die")
        elif not self._stop(timeout=15):
            self._fail("daemon did not stop")
        if prepare is not None:
            prepare()
        self.cli("daemon")
        self._refresh()

    def _stop(self, timeout: float) -> bool:
        try:
            with self.api("/server") as response:
                instance_id = json.load(response)["instance_id"]
            self.api(
                "/server/shutdown",
                {
                    "instance_id": instance_id,
                    "timeout_ms": min(timeout * 1000, 30000),
                },
            ).close()
        except OSError, http.client.HTTPException:
            pass
        return self._gone(timeout)

    def _gone(self, timeout: float) -> bool:
        return bool(
            wait.poll_until(
                lambda: self._pid is None or not alive(self._pid),
                timeout,
                interval=0.05,
            )
        )

    def shutdown(self) -> None:
        """Stop the daemon, killing it if it will not stop, and drop the home."""
        with self.lock:
            # A failed CLI boot may already have launched this private home's daemon.
            path = self.home / "daemon.json"
            if path.exists():
                self.connection = json.loads(path.read_text())
                self.base = f"http://127.0.0.1:{self.connection['port']}"
                self._pid = self.connection["pid"]
            if self._pid is not None:
                if alive(self._pid) and not self._stop(timeout=10):
                    with contextlib.suppress(ProcessLookupError):
                        os.kill(self._pid, signal.SIGKILL)
                self._pid = None
            for launcher in self._launchers:
                if launcher.poll() is None:
                    launcher.kill()
                launcher.wait()
            for command in self._commands:
                if command.poll() is None:
                    command.kill()
                command.wait()
            shutil.rmtree(self.root, ignore_errors=True)
        with _daemons_lock:
            if self in _daemons:
                _daemons.remove(self)

    def kill(self) -> None:
        """SIGKILL the daemon without waiting for its lock, even mid-stop."""
        pid = self._pid
        if pid is not None:
            with contextlib.suppress(ProcessLookupError):
                os.kill(pid, signal.SIGKILL)

    def discard(self) -> None:
        """Kill the daemon and drop its home."""
        self.kill()
        self.shutdown()

    def _fail(self, message: str) -> Never:
        tail = log_tail(self.home / "daemon.log")
        raise AssertionError(message + ("\n" + tail if tail else ""))

    def _connection(self) -> _Connection:
        connection = getattr(self._local, "connection", None)
        assert self.connection is not None
        port, token = self.connection["port"], self.connection["token"]
        # A restarted daemon has a new token and may be back on the same port.
        if connection is None or connection.token != token or not connection.idle():
            if connection is not None:
                # A response still being read, such as an event stream, keeps
                # its socket; closing it gives the connection up.
                connection.retire()
            connection = self._local.connection = _Connection(port, token)
        return connection

    def api(
        self,
        path: str,
        body: Any = None,
        *,
        method: str | None = None,
        headers: dict[str, Any] | None = None,
    ) -> http.client.HTTPResponse:
        """One daemon request over this thread's kept-alive connection. A
        socket per request, polled at test speed, leaves thousands of ports in
        TIME_WAIT; the host runs out and unrelated connections fail."""
        connection = self._connection()
        assert self.connection is not None
        payload = (
            None
            if body is None
            else body
            if isinstance(body, bytes)
            else json.dumps(body).encode()
        )
        response = connection.exchange(
            method or ("GET" if payload is None else "POST"),
            path,
            payload,
            {
                "Authorization": "Bearer " + self.connection["token"],
                "Content-Type": "application/merge-patch+json"
                if method == "PATCH"
                else "application/json",
                **(headers or {}),
            },
        )
        if response.status < 400:
            return response
        payload = response.read()
        response.close()
        detail = payload.decode(errors="replace")
        if b"daemon_unavailable" in payload:
            # The daemon logs which call it gave up on.
            detail += "\n" + log_tail(self.home / "daemon.log")
        raise urllib.error.HTTPError(
            self.base + path,
            response.status,
            f"{response.reason} ({method} {path}): " + detail,
            response.headers,
            io.BytesIO(payload),
        )

    def cli(self, *args: str) -> str:
        command = [self.env.get("ALBEDO_TEST_CLI", str(ROOT / "cli/bin/albedo")), *args]
        if self.open_files:
            command = [
                sys.executable,
                "-c",
                _WITH_OPEN_FILES,
                *map(str, self.open_files),
                *command,
            ]
        result = subproc.run(
            command,
            cwd=ROOT,
            env=self.env,
            text=True,
            capture_output=True,
            timeout=45,
            check=False,
        )
        if result.returncode:
            self._fail(result.stdout + result.stderr)
        return result.stdout


# Runs a command under a (soft, hard) open-file limit, as a shell started with
# that `ulimit -n` would.
_WITH_OPEN_FILES = """import os, resource, sys
resource.setrlimit(resource.RLIMIT_NOFILE, (int(sys.argv[1]), int(sys.argv[2])))
os.execv(sys.argv[3], sys.argv[3:])"""


def system_prompt(request: dict[str, Any]) -> str:
    """The system prompt a recorded provider request carries: the developer
    message that opens a Responses input, or the system message that opens
    Chat Completions messages. Empty when the request has none."""
    items = request.get("input", request.get("messages", []))
    first = items[0] if items else {}
    if isinstance(first, dict) and first.get("role") in ("developer", "system"):
        content = first.get("content", "")
        return content if isinstance(content, str) else ""
    return ""


def conversation(request: dict[str, Any]) -> list[dict[str, Any]]:
    """A recorded provider request's conversation items, after the system
    prompt that opens them."""
    items = request.get("input", request.get("messages", []))
    return items[1:] if system_prompt(request) else items


def latest_user(request: dict[str, Any]) -> Any:
    """Return the last user's content without its leading timestamp."""
    messages = request.get("messages", request.get("input", []))
    return next(
        (
            strip_timestamp(item.get("content", ""))
            for item in reversed(messages)
            if item.get("role") == "user"
        ),
        "",
    )


def _iter_strings(value: Any) -> Iterator[str]:
    if isinstance(value, str):
        yield value
    elif isinstance(value, (dict, list)):
        for item in value.values() if isinstance(value, dict) else value:
            yield from _iter_strings(item)


_CONTEXT = re.compile(
    r'<extension-context name="([^"]+)">\n?(.*?)\n?</extension-context>', re.S
)


def _changed_lines(sent: list[str], changes: str) -> list[str]:
    """`sent` with a note's changed lines applied. A long removed line is quoted
    by its start."""
    lines = list(sent)
    for line in changes.split("\n"):
        if line.startswith("- "):
            quoted = line[2:]
            start = quoted.removesuffix("…")
            gone = next(
                old
                for old in lines
                if old == quoted or (start != quoted and old.startswith(start))
            )
            lines.remove(gone)
        elif line.startswith("+ "):
            lines.append(line[2:])
    return lines


def _contexts(request: dict[str, Any]) -> dict[str, list[str]]:
    """The lines of each extension context a request gives the model, read the
    way the model reads it: the system prompt's, with the differences that the
    newest capability note lists."""
    contexts = {
        name: body.split("\n")
        for name, body in _CONTEXT.findall(system_prompt(request))
    }
    notes = [
        text
        for text in _iter_strings(request.get("input", request.get("messages", [])))
        if 'origin="capabilities changed"' in text
    ]
    note = notes[-1] if notes else ""
    for name in re.findall(r"The (\S+) context no longer applies\.", note):
        contexts.pop(name, None)
    for match in _CONTEXT.finditer(note):
        name, body = match.groups()
        if note[: match.start()].endswith("+ for added:\n"):
            contexts[name] = _changed_lines(contexts[name], body)
        else:
            contexts[name] = body.split("\n")
    return contexts


def mcp_operations(request: dict[str, Any]) -> list[str]:
    """The `server/operation` names a request's MCP context lists. Every MCP
    server, configured or an editor's, is reached from Python, never as a model
    tool."""
    servers: dict[str, list[str]] = {}
    for lines in _contexts(request).values():
        for line in lines:
            try:
                entry = json.loads(line)
            except ValueError:
                continue
            if isinstance(entry, dict) and "server" in entry and "operations" in entry:
                servers[entry["server"]] = entry["operations"]
    return sorted(
        f"{server}/{name}" for server, names in servers.items() for name in names
    )


def mcp_call(operation: str, **arguments: Any) -> Reply:
    """A cell that calls one MCP operation and prints its result as JSON, the
    way a model reaches any MCP server."""
    return python(
        f"r = await mcp.call({operation!r}, {arguments!r})\nprint(json.dumps(r))"
    )


def cell_result(raw: str) -> dict[str, Any]:
    """A python call's result as the model reads it: the JSON line, with
    `output` set to the printed text after it. A call that could not run is
    one JSON object."""
    head, _, output = raw.partition("\n")
    result = json.loads(head)
    result.setdefault("output", output)
    return result


def cell_output(raw: str) -> str:
    """What a python call's output printed."""
    return cell_result(raw)["output"]


# The UTC time, then the host's local time unless the host runs on UTC.
_TIMESTAMP_LINE = re.compile(
    r"^\[\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z(?: · [^\]\n]+)?\]\n"
)


def strip_timestamp(text: Any) -> Any:
    return _TIMESTAMP_LINE.sub("", text, count=1) if isinstance(text, str) else text


# The daemon tells the model things in `<system-note>` tags, some with an
# origin attribute, and kernel notices in `<system-notice>`; it emits both.
_NOTE_OPEN = re.compile(r"<system-(?:note|notice)[ >]")


def before_note(text: str) -> str:
    """Return `text` up to its first daemon note or notice, which rides after it."""
    return _NOTE_OPEN.split(text, maxsplit=1)[0]


def notes_in(text: str) -> list[str]:
    """Each daemon note or notice in text, from its tag to the first close."""
    return re.findall(
        r"<system-(?:note|notice)[ >].*?</system-(?:note|notice)>", text, re.DOTALL
    )


def prompt_text(request: dict[str, Any]) -> str:
    """The last user's text without its leading timestamp or a trailing
    daemon note or notice: one (a restore after a kernel release, a switch)
    rides on the user turn, and a scripted provider keyed on the prompt must
    still match it. A note sent on its own, after a cell's result, is not the
    prompt."""
    messages = request.get("messages", request.get("input", []))
    return next(
        (
            before_note(strip_timestamp(str(item.get("content", ""))))
            for item in reversed(messages)
            if item.get("role") == "user" and not is_note(item)
        ),
        "",
    )


def fresh_prompt(request: dict[str, Any]) -> str:
    """prompt_text while the model has not answered it yet: only daemon notes
    follow the prompt. Empty after a cell's result or the model's reply, so a
    scripted reply keyed on the prompt runs once, even when a note sent on its
    own wakes a later turn."""
    messages = request.get("messages", request.get("input", []))
    for item in reversed(messages):
        if not is_note(item):
            return prompt_text(request) if item.get("role") == "user" else ""
    return ""


def is_note(item: dict[str, Any]) -> bool:
    """Whether a request item is a daemon note or notice sent on its own."""
    return (
        item.get("role") == "user"
        and _NOTE_OPEN.match(strip_timestamp(str(item.get("content", "")))) is not None
    )


def turn_notes(request: dict[str, Any]) -> list[str]:
    """The daemon notes of the last prompt's turn: those queued ahead of the
    prompt that the turn opened with, those riding on it, and those sent after
    a cell's result, such as the one a kernel's arrival leaves."""
    messages = request.get("messages", request.get("input", []))
    prompts = [
        i
        for i, item in enumerate(messages)
        if item.get("role") == "user" and not is_note(item)
    ]
    start = prompts[-1] if prompts else 0
    while start > 0 and is_note(messages[start - 1]):
        start -= 1
    return [
        part
        for item in messages[start:]
        if item.get("role") == "user"
        for part in notes_in(str(item.get("content", "")))
    ]


def wait_until(condition: Callable[[], Any], seconds: float, message: str) -> Any:
    """Return the condition's first truthy value, polled until `seconds` pass."""
    return wait.wait_until(condition, seconds, message, interval=0.1, clock=time)


def stored_with(home: str | os.PathLike[str], value: str) -> list[str]:
    """Files under the daemon's home that hold `value`. The daemon keeps
    writing (kernel bundles land in a temporary copy that is renamed), so an
    entry that disappears during the walk is skipped; unreadable files
    (credential backups are 0000) cannot leak to another reader either."""
    needle = value.encode()
    found = []
    for directory, _, names in os.walk(home):
        for name in names:
            path = Path(directory, name)
            try:
                if path.is_file() and needle in path.read_bytes():
                    found.append(str(path))
            except FileNotFoundError, PermissionError:
                continue
    return found


def release_fifo(path: str | os.PathLike[str]) -> bool:
    """Let a job blocked reading one byte from the fifo at `path` go on. True
    once a reader had it open and got its byte; False while none has it open
    yet, so callers retry: `wait_until(lambda: release_fifo(gate), ...)`.
    A reader that closes between the open and the write (a released job
    exiting while a cleanup releases it again) got no byte either."""
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_NONBLOCK)
    except OSError as failure:
        if failure.errno == errno.ENXIO:
            return False
        raise
    try:
        os.write(descriptor, b"x")
    except BrokenPipeError:
        return False
    finally:
        os.close(descriptor)
    return True


# An ssh that runs its command right here, under a login shell that does the
# same, so a cell's remote.connect("loopback") boots, stages and talks to a
# real remote kernel.
_LOOPBACK_SSH = """#!/bin/sh
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
shift
exec sh -c "$*"
"""
_LOOPBACK_LOGIN = '#!/bin/sh\n[ "$1" = -l ] && shift\nexec /bin/sh "$@"\n'
# The start of a cell that binds `rem` to a loopback remote connection.
LOOPBACK_REMOTE = f"""import os
os.makedirs("bin", exist_ok=True)
for name, script in (("ssh", {_LOOPBACK_SSH!r}), ("loginsh", {_LOOPBACK_LOGIN!r})):
    with open(f"bin/{{name}}", "w") as file:
        file.write(script)
    os.chmod(f"bin/{{name}}", 0o755)
os.environ["SHELL"] = os.path.abspath("bin/loginsh")
os.environ["PATH"] = os.path.abspath("bin") + os.pathsep + os.environ["PATH"]
from runpy import run_path
from unittest.mock import patch
from urllib.request import build_opener
release = run_path(
    {str(ROOT / "test/fixtures/uv_release/uv_release_support.py")!r}
)["UvRelease"]
with patch("urllib.request.urlopen", build_opener(release()).open):
    rem = await remote.connect("loopback")
"""


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def snapshot_daemon() -> str:
    """The launcher every test daemon boots from, built once per run.

    The daemon is compiled once and each test daemon boots from a copy, not
    through `gleam run` (see test/snapshot-daemon.sh). test.sh snapshots once
    for every suite and passes it as ALBEDO_TEST_DAEMON. Otherwise the first
    test to need it builds it: under pytest-xdist the workers share one build,
    kept beside the controller's scratch directory and removed with it.
    """
    if _STATE.executable is None:
        _STATE.executable = os.environ.get("ALBEDO_TEST_DAEMON") or _shared_build()
    return _STATE.executable


def _shared_build() -> str:
    if "PYTEST_XDIST_WORKER" not in os.environ:
        return _build(Path(tempfile.mkdtemp(prefix="daemon-")))
    # A worker's parent is the run's controller; scratch.sweep removes this
    # directory once the controller is gone.
    shared = scratch.ROOT / f"e2e-build-{os.getppid()}"
    shared.mkdir(parents=True, exist_ok=True)
    built = shared / "built.json"
    with (shared / "lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if built.exists():
            record = json.loads(built.read_text())
            os.environ.setdefault("ALBEDO_IROH_BIN", record["iroh"])
            return record["daemon"]
        launcher = _build(shared / "daemon")
        record = {"daemon": launcher, "iroh": os.environ["ALBEDO_IROH_BIN"]}
        built.write_text(json.dumps(record))
        return launcher


def _build(directory: Path) -> str:
    # The daemon checks a relay with the pairing helper. test.sh exports the
    # one it built; a direct run builds it the same way.
    if not os.environ.get("ALBEDO_IROH_BIN"):
        helper = subproc.run(
            [str(ROOT / "test/iroh-helper.sh")],
            text=True,
            capture_output=True,
            check=False,
        )
        if helper.returncode:
            raise RuntimeError("building the pairing helper failed:\n" + helper.stderr)
        os.environ["ALBEDO_IROH_BIN"] = helper.stdout.strip()
    directory.mkdir(parents=True, exist_ok=True)
    result = subproc.run(
        [str(ROOT / "test/snapshot-daemon.sh"), str(directory)],
        text=True,
        capture_output=True,
        check=False,
    )
    if result.returncode:
        raise RuntimeError("building the daemon failed:\n" + result.stderr)
    return result.stdout.strip()


def shutdown() -> None:
    """Stop every daemon, then the provider server."""
    # The run is over and no test watches these daemons stop, so none is
    # drained: a graceful stop sits out OTP's one-second pause for buffered
    # output (user_sup:terminate/2), and the shared daemon's drain of every
    # session takes longer still. Their kernels exit with them.
    for daemon in list(_daemons):
        daemon.kill()
    for daemon in list(_daemons):
        daemon.shutdown()
    stop_standbys()
    fake_provider.close()


def stop_standbys() -> None:
    """Kill the run's standbys; each would also end with this process."""
    for record in STANDBY_DIR.glob("*.json"):
        try:
            pid = json.loads(record.read_text())["pid"]
            command = subproc.run(
                ["ps", "-o", "command=", "-p", str(pid)],
                capture_output=True,
                text=True,
                check=False,
            ).stdout
            # A record of a standby that died unannounced may name a reused pid.
            if "albedo@@main" in command:
                os.kill(pid, signal.SIGKILL)
        except OSError, ValueError, KeyError:
            pass
    shutil.rmtree(STANDBY_DIR, ignore_errors=True)


atexit.register(shutdown)


def _write_config(path: Path, value: Any) -> None:
    with tempfile.NamedTemporaryFile(
        mode="w", encoding="utf-8", dir=path.parent, delete=False
    ) as output:
        json.dump(value, output)
        temporary = output.name
    Path(temporary).replace(path)


class Albedo:
    """A test's daemon, workspace and provider profile for one ``with`` block.

    The fixture boots a private daemon after ``prepare(app)`` and discards it,
    with its peers, when the block ends. Given ``daemon=``, it runs on that
    daemon instead, booting it if it has not booted, and leaves it running."""

    def __init__(
        self,
        provider: fake_provider.Provider | None = None,
        *,
        protocol: str = "chat_completions",
        providers: dict[str, Any] | None = None,
        prepare: Callable[[Albedo], Any] | None = None,
        daemon: Daemon | None = None,
        name: str = "albedo",
    ) -> None:
        self.provider = provider or Provider(lambda _request: text("ok"))
        self._owns_provider = provider is None
        self.protocol = protocol
        self.providers = providers
        self.prepare = prepare
        self._owns_daemon = daemon is None
        self.daemon = daemon or Daemon(name)
        self.peers: list[Daemon] = []

    def __enter__(self) -> Self:
        daemon = self.daemon
        self.root, self.home, self.env = daemon.root, daemon.home, daemon.env
        self.workspace = Path(tempfile.mkdtemp(prefix="workspace-", dir=self.root))
        try:
            if self.prepare:
                self.prepare(self)
            if not (self.home / "extensions.json").exists():
                self.write_extensions(DEFAULT_EXTENSIONS)
            configured: dict[str, Any] = (
                self.providers
                if self.providers is not None
                else {
                    "fixture": {
                        "extension": "openai",
                        "baseUrl": self.provider.url,
                        "apiKey": "fixture-key",
                        "model": "fixture-model",
                        "protocol": self.protocol,
                    }
                }
            )
            self.profile = next(iter(configured), None)
            if configured:
                _write_config(
                    self.home / "config.json",
                    {"providers": configured, "active": self.profile},
                )
            elif (self.home / "config.json").exists():
                (self.home / "config.json").unlink()
            if not daemon.booted:
                daemon.boot()
        except BaseException as failure:
            self.__exit__(type(failure), failure, failure.__traceback__)
            raise
        return self

    def peer(self, name: str, prepare: Callable[[Daemon], Any] | None = None) -> Daemon:
        """Boot and return a second daemon this fixture owns, such as the
        target of a move: a private home on the run's daemon snapshot, offline,
        without a standby. ``prepare(daemon)`` runs before it boots. It is
        discarded with the fixture, failed or not."""
        peer = Daemon(name, env={"ALBEDO_STANDBY": "0"}, boot_action=prepare)
        # Owned before it boots, so a boot that fails half way is still discarded.
        self.peers.append(peer)
        peer.boot()
        return peer

    @property
    def connection(self) -> Any:
        return self.daemon.connection

    @property
    def base(self) -> Any:
        return self.daemon.base

    def restart(
        self, *, crash: bool = False, prepare: Callable[[Albedo], Any] | None = None
    ) -> None:
        """Restart the daemon; optionally prepare offline storage fixtures."""
        self.daemon.restart(
            crash=crash, prepare=None if prepare is None else lambda: prepare(self)
        )

    def _fail(self, message: str) -> Never:
        self.daemon._fail(message)

    def api(
        self,
        path: str,
        body: Any = None,
        *,
        method: str | None = None,
        headers: dict[str, Any] | None = None,
    ) -> http.client.HTTPResponse:
        return self.daemon.api(path, body, method=method, headers=headers)

    def cli(self, *args: str) -> str:
        return self.daemon.cli(*args)

    def write_extensions(self, settings: dict[str, Any]) -> None:
        """Replace extensions.json, keeping the daemon offline in whatever
        catalog settings leave out."""
        merged = {
            name: {**OFFLINE.get(name, {}), **value}
            if name in OFFLINE and isinstance(value, dict)
            else value
            for name, value in {**OFFLINE, **settings}.items()
        }
        (self.home / "extensions.json").write_text(json.dumps(merged))

    def store_secrets(self, section: str, value: Any) -> None:
        """Replaces one creds.json section, where the daemon keeps every secret."""
        path = self.home / "creds.json"
        creds = json.loads(path.read_text()) if path.exists() else {}
        creds[section] = value
        path.write_text(json.dumps(creds))
        path.chmod(0o600)

    def session(
        self, workspace: str | Path | None = None, *, name: str | None = None
    ) -> str:
        session_id = operation_id()
        with self.api(
            f"/sessions/{session_id}",
            {
                "kind": "new",
                "workspace": str(workspace or self.workspace),
                "provider_profile": self.profile,
                "name": name,
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        ) as response:
            created = json.load(response)
        assert created["id"] == session_id, created
        assert created["provider_profile"] == self.profile, created
        return session_id

    def patch_session(
        self, session_id: str, body: dict[str, Any], *, etag: str | None = None
    ) -> tuple[Any, Any]:
        route = f"/sessions/{session_id}/configuration"
        if etag is None:
            with self.api(route) as response:
                json.load(response)
                etag = response.headers["ETag"]
        with self.api(
            route, body, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response), response.headers["ETag"]

    def compact(
        self,
        session_id: str,
        intent: dict[str, Any] | None = None,
        *,
        action_id: str | None = None,
        headers: dict[str, Any] | None = None,
    ) -> Any:
        """Wait for an identified compaction while preserving its receipt identity."""
        route = f"/sessions/{session_id}/compactions/{action_id or operation_id()}"
        with self.api(route, intent or {}, method="PUT", headers=headers) as response:
            receipt = json.load(response)

        def settled() -> dict[str, Any] | None:
            nonlocal receipt
            if receipt["state"] != "running":
                return receipt
            with self.api(route, headers=headers) as response:
                receipt = json.load(response)
            return receipt if receipt["state"] != "running" else None

        if wait.poll_until(settled, 200, interval=0.05) is None:
            self._fail(f"compaction did not settle: {receipt}")
        assert receipt["state"] == "completed", receipt
        return receipt["result"]

    def prompt(self, session_id: str, content: str) -> http.client.HTTPResponse:
        return self.api(
            f"/sessions/{session_id}/inputs/{operation_id()}",
            {"kind": "message", "text": content},
            method="PUT",
        )

    def idle(self, session_id: str, timeout: float = 30) -> dict[str, Any]:
        snapshot: dict[str, Any] | None = None

        def settled() -> dict[str, Any] | None:
            nonlocal snapshot
            try:
                with self.api(f"/sessions/{session_id}?tail=0") as response:
                    snapshot = json.load(response)
            except urllib.error.HTTPError as failure:
                if failure.code != 503:
                    raise
                snapshot = json.load(failure)
                return None
            if (
                snapshot is not None
                and snapshot["status"]["phase"] == "idle"
                and not snapshot["pending_inputs"]
            ):
                return snapshot
            return None

        found = wait.poll_until(settled, timeout, interval=0.05)
        if found is None:
            return self._fail(f"session did not settle: {snapshot}")
        return found

    def stream_page(
        self,
        session_id: str,
        after: dict[str, Any] | None = None,
        *,
        tail: int | None = None,
    ) -> dict[str, Any]:
        """The first batch of a session follow on ``GET /events``, resuming
        after the cursor of the batch ``after``."""
        cursor = None if after is None else (after["generation"], after["cursor"])
        return session_batch(self, session_id, after=cursor, tail=tail)

    def history(self, session_id: str) -> dict[str, Any]:
        with self.api(f"/sessions/{session_id}/history") as response:
            return json.load(response)

    def family_revision(self, session_id: str) -> Any:
        return self.daemon.family_revision(session_id)

    def delete_tree(self, session: str) -> dict[str, Any] | None:
        return self.daemon.delete_tree(session)

    def __exit__(
        self, _type: object, failure: BaseException | None, _tb: object
    ) -> None:
        if failure is not None:
            # Read before the homes go.
            for daemon in [self.daemon, *self.peers]:
                tail = log_tail(daemon.home / "daemon.log")
                if tail:
                    failure.add_note(f"daemon log of {daemon.root.name}:\n{tail}")
        # Every resource is released even when another's release fails; the
        # stack raises the first failure after the rest.
        with contextlib.ExitStack() as stack:
            if self._owns_provider:
                stack.callback(self.provider.release)
            if self._owns_daemon:
                stack.callback(self.daemon.discard)
            else:
                stack.callback(shutil.rmtree, self.workspace, ignore_errors=True)
            for peer in reversed(self.peers):
                stack.callback(peer.discard)
