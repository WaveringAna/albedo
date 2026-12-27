"""Streamable HTTP MCP server for the daemon scenarios and
the MCP conformance and event tests under apps/albedo/test/albedo/assembly/composition/.

By default it speaks 2025-06-18 with a session: it answers initialize with
JSON and a session id, pages tools/list over two SSE responses, answers
tools/call only after asking the client for its roots on the same stream,
and keeps a GET stream open that ``push`` writes server messages to. A call
with the message "drop" breaks its SSE response after the first events and
finishes it on the GET that resumes with Last-Event-ID. ``get=False`` answers
GET with 405. ``modern=True`` is a 2026-07-28 server instead: no session, no
initialize, server/discover, the request headers and ``_meta`` checked on
every request, and change notifications on a ``subscriptions/listen`` stream;
``resource_subscribe=True`` also lets a listen watch resource URIs, each on a
stream of its own.
``oauth=AuthServer`` makes it a protected resource (RFC 9728): it publishes
its metadata at the well-known path, answers a request without a live token
from that server with 401 and a ``WWW-Authenticate`` challenge, and a call to
the ``admin`` tool without the ``admin`` scope with 403 insufficient_scope.
``events=True`` adds the Events extension to a modern server: it
advertises ``io.modelcontextprotocol/events``, lists descriptors over paged
``events/list``, answers ``events/poll`` from an append-only history whose
position is an opaque cursor, and holds ``events/stream`` open to push the
same history. Every request it receives is kept in ``seen`` for the test to
inspect.

Events semantics this fake holds to (ext-events ``beta/events/events.mdx``,
pinned at c77b843): ``events/poll`` holds no per-client state, so two polls of
the same cursor both see the same occurrences; ``cursor: null`` bootstraps at
the current watermark; ``events/list`` and ``events/poll`` results carry
``resultType: "complete"``; an ``events/*`` request needs the client's
per-request ``io.modelcontextprotocol/events`` capability and at most
``maxEvents: 50``; an events type's ``x-mcp-header`` argument must be mirrored
in its ``Mcp-Param-*`` header. ``events/stream`` answers an invalid
subscription with an immediate error, else confirms it with
``notifications/events/active`` (its cursor, ``truncated`` and granted
``heartbeatMs``), then sends each later occurrence of its type with the cursor
after it and ``notifications/events/heartbeat`` whenever ``heartbeatMs`` passes
without another message, every one tagged with the request id in
``_meta["io.modelcontextprotocol/subscriptionId"]``, until the client closes
the response. A server without ``events=True`` answers ``events/*`` with
-32601, as one that never advertised the extension must.
"""

import argparse
import datetime
import json
import sys
import threading
import time
from collections.abc import Callable, Iterable, Sequence
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Self, cast, override

SESSION = "fake-session-1"
MODERN = "2026-07-28"
SCHEMA = {
    "type": "object",
    "required": ["message"],
    "properties": {"message": {"type": "string"}},
}
TOOLS = [
    {"name": name, "description": f"{name} one message", "inputSchema": SCHEMA}
    for name in ("echo", "shout")
]
EVENTS = "io.modelcontextprotocol/events"
SUBSCRIPTION_ID = "io.modelcontextprotocol/subscriptionId"
# One descriptor per x-mcp-header case a poll must mirror, one poll-only type,
# and one that only offers webhook so a poll client must refuse it.
EVENT_TYPES = [
    {
        "name": "email.received",
        "description": "Fires when a new email arrives in the inbox",
        "delivery": ["poll"],
        "inputSchema": {
            "type": "object",
            "properties": {
                "from": {"type": "string", "description": "Sender glob"},
                "region": {"type": "string", "x-mcp-header": "Region"},
            },
        },
        "payloadSchema": {
            "type": "object",
            "properties": {"messageId": {"type": "string"}},
        },
    },
    {
        "name": "incident.created",
        "description": "Fires when a new incident is created",
        "delivery": ["webhook", "push", "poll"],
        "inputSchema": {"type": "object", "properties": {"severity": {}}},
        "payloadSchema": {"type": "object"},
    },
    {
        "name": "audit.appended",
        "description": "Fires when an audit row is appended",
        "delivery": ["webhook"],
        "inputSchema": {"type": "object"},
        "payloadSchema": {"type": "object"},
    },
]


class Server(ThreadingHTTPServer):
    daemon_threads = True
    # Several clients may connect at once; the default backlog of 5 refuses some.
    request_queue_size = 64

    def __init__(
        self,
        modern: bool = False,
        get: bool = True,
        tools: list[dict[str, Any]] | None = None,
        oauth: Any = None,
        resources: dict[str, str] | None = None,
        resource_subscribe: bool = False,
        events: bool = False,
        event_list_changed: bool = True,
        events_page_size: int = 1,
        events_poll_delay: float = 0.0,
        acknowledge: bool = True,
        channel: bool = False,
    ) -> None:
        super().__init__(("127.0.0.1", 0), Handler)
        # Whether it declares the claude/channel capability.
        self.channel = channel
        # Whether a `subscriptions/listen` stream starts with its
        # acknowledgement, as a server must send it.
        self.acknowledge = acknowledge
        self.oauth = oauth
        self.modern = modern
        self.get = get
        self.resources = resources
        self.resource_subscribe = resource_subscribe
        self.tools = TOOLS if tools is None else tools
        # The Events extension: off unless asked for, so every earlier case
        # keeps its capabilities byte for byte.
        self.events = events and modern
        self.event_list_changed = event_list_changed
        self.event_types: list[dict[str, Any]] = [dict(event) for event in EVENT_TYPES]
        self.events_page_size = events_page_size
        # Seconds every poll takes, for a test of polls that overlap.
        self.events_poll_delay = events_poll_delay
        # The `nextPollMs` every poll answers with.
        self.events_next_poll_ms = 30000
        # The `heartbeatMs` every push stream is granted.
        self.event_heartbeat_ms = 30000
        # Push streams open now, and how many the client has closed.
        self.event_streams = 0
        self.closed_streams = 0
        # What a test asks every open stream to send once, oldest first:
        # ``terminated`` or ``error`` notifications, or the final result.
        self.stream_signals: list[dict[str, Any]] = []
        # Open streams send nothing at all, heartbeats included.
        self.streams_silent = False
        # Streams carry `cursor: null`, as an event type without replay does.
        self.event_null_cursor = False
        # Append-only occurrence history; a poll reads it from a cursor and
        # never removes from it. ``event_floor`` is where replay starts after
        # a gap: the lowest cursor position still served.
        self.event_log: list[dict[str, Any]] = []
        self.event_floor = 0
        self.event_error: dict[str, Any] | None = None
        # The descriptors listed once `event_error` was answered.
        self.event_types_after: list[dict[str, Any]] | None = None
        self.event_result_type = "complete"
        self.event_oversize: int | None = None
        self.event_catalog_pad = 0
        self.event_mismatch = False
        self.seen: list[dict[str, Any]] = []
        self.answers: dict[Any, Any] = {}
        self.answered = threading.Condition()
        # Server messages waiting for the open GET or listen stream, and
        # the SSE events a dropped call has not delivered yet.
        self.outbox: list[dict[str, Any]] = []
        self.streams = 0
        self.replay: dict[str, list[tuple[str, dict[str, Any]]]] = {}
        self.stopping = False
        self.expire_next_call = threading.Event()

    @property
    def capabilities(self) -> dict[str, Any]:
        return {
            **({"tools": {"listChanged": True}} if self.tools else {}),
            **(
                {"resources": {"subscribe": True} if self.resource_subscribe else {}}
                if self.resources is not None
                else {}
            ),
            **(
                {"extensions": {EVENTS: {"listChanged": self.event_list_changed}}}
                if self.events
                else {}
            ),
            **({"experimental": {"claude/channel": {}}} if self.channel else {}),
        }

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.server_address[1]}/mcp"

    def start(self) -> Self:
        threading.Thread(target=self.serve_forever, daemon=True).start()
        return self

    def stop(self) -> None:
        with self.answered:
            self.stopping = True
            self.answered.notify_all()
        self.shutdown()
        self.server_close()

    def answer(self, id: Any, timeout: float = 10) -> Any:
        with self.answered:
            self.answered.wait_for(lambda: id in self.answers, timeout)
            return self.answers.get(id)

    def wait_for_stream(self, timeout: float = 10) -> bool:
        with self.answered:
            return self.answered.wait_for(lambda: self.streams > 0, timeout)

    def push(self, message: dict[str, Any]) -> None:
        """Sends a message on the open GET or subscriptions/listen stream."""
        with self.answered:
            self.outbox.append(message)
            self.answered.notify_all()

    def emit_event(self, occurrence: dict[str, Any]) -> None:
        """Appends one occurrence to the events history."""
        with self.answered:
            self.event_log.append(occurrence)
            self.answered.notify_all()

    def events_cursor(self) -> str:
        """The current history watermark as a cursor."""
        with self.answered:
            return f"cursor-{len(self.event_log)}"

    def signal_streams(self, signal: dict[str, Any]) -> None:
        """Has every open push stream act on `signal` once."""
        with self.answered:
            self.stream_signals.append(signal)
            self.answered.notify_all()

    def silence_streams(self, silent: bool) -> None:
        """Stops or restarts everything open push streams send."""
        with self.answered:
            self.streams_silent = silent
            self.answered.notify_all()

    def wait_for_event_streams(self, wanted: int) -> bool:
        """Whether `wanted` push streams are open within ten seconds."""
        with self.answered:
            return self.answered.wait_for(lambda: self.event_streams == wanted, 10)

    def closed_stream_count(self) -> int:
        """How many push streams the client has closed."""
        with self.answered:
            return self.closed_streams

    def wait_for_closed_streams(self, wanted: int) -> bool:
        """Whether the client has closed `wanted` push streams within ten
        seconds."""
        with self.answered:
            return self.answered.wait_for(lambda: self.closed_streams >= wanted, 10)

    def handle_command(self, command: dict[str, Any]) -> Any:
        """Apply one JSON control command from `serve`'s stdin protocol."""
        if "push" in command:
            self.push(command["push"])
            return None
        if "seen" in command:
            return self.seen
        if "answer" in command:
            return self.answer(command["answer"])
        if "streams" in command:
            return self.wait_for_stream()
        if "expire" in command:
            self.expire_next_call.set()
            return None
        return self._handle_events_command(command)

    def _handle_events_command(self, command: dict[str, Any]) -> Any:
        """Answers one Events command, or sets a server attribute a command
        names."""
        if "emit_event" in command:
            self.emit_event(command["emit_event"])
            return None
        if "event_gap" in command:
            # Every occurrence up to now is gone: replay starts here.
            with self.answered:
                self.event_floor = len(self.event_log)
                self.answered.notify_all()
            return None
        if "event_cursor" in command:
            return self.events_cursor()
        if "event_mismatch" in command:
            self.event_mismatch = True
            return None
        if "event_error" in command:
            self.event_error = command["event_error"]
            self.event_types_after = command.get("event_types_after")
            return None
        for attr in _SERVER_ATTR_COMMANDS:
            if attr in command:
                setattr(self, attr, command[attr])
                return None
        for key, method in _SERVER_METHOD_COMMANDS.items():
            if key in command:
                return method(self, command[key])
        return {"error": "unknown command"}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    @property
    def mcp_server(self) -> Server:
        return cast("Server", self.server)

    @override
    def log_message(self, *args: Any, **kwargs: Any) -> None:
        pass

    def record(self, message: dict[str, Any] | None) -> None:
        self.mcp_server.seen.append(
            {
                "verb": self.command,
                "path": self.path,
                "session": self.headers.get("mcp-session-id"),
                "version": self.headers.get("mcp-protocol-version"),
                "token": self.headers.get("x-fake-token"),
                "literal": self.headers.get("x-fake-literal"),
                "method": self.headers.get("mcp-method"),
                "name": self.headers.get("mcp-name"),
                "param": self.headers.get("mcp-param-message"),
                # Every mirrored parameter header, by lowercased name.
                "params": {
                    key.lower(): value
                    for key, value in self.headers.items()
                    if key.lower().startswith("mcp-param-")
                },
                "last_event": self.headers.get("last-event-id"),
                "authorization": self.headers.get("authorization"),
                "message": message,
            }
        )

    def metadata_url(self) -> str:
        return (
            f"{self.mcp_server.url.rsplit('/mcp', 1)[0]}/.well-known/oauth-protected-"
            "resource/mcp"
        )

    def refused(self, message: dict[str, Any] | None = None) -> bool:
        """Answers 401 or 403 when OAuth is on and the token cannot do
        this; False when the request may go on."""
        oauth = self.mcp_server.oauth
        if oauth is None:
            return False
        header = self.headers.get("authorization") or ""
        scopes = oauth.scopes(header.removeprefix("Bearer ")) if header else None
        if scopes is None:
            challenge = (
                f'Bearer resource_metadata="{self.metadata_url()}", scope="read"'
            )
            self.challenge(401, challenge)
            return True
        params = (message or {}).get("params") or {}
        if params.get("name") == "admin" and "admin" not in scopes:
            challenge = (
                'Bearer error="insufficient_scope", scope="admin", '
                f'resource_metadata="{self.metadata_url()}"'
            )
            self.challenge(403, challenge)
            return True
        return False

    def challenge(self, status: int, value: str) -> None:
        self.send_response(status)
        self.send_header("www-authenticate", value)
        self.send_header("content-length", "0")
        self.end_headers()

    def do_DELETE(self) -> None:
        self.record(None)
        if self.refused():
            return
        if self.mcp_server.modern:
            self.empty(405)
            return
        self.empty(200 if self.headers.get("mcp-session-id") else 400)

    def do_GET(self) -> None:
        oauth = self.mcp_server.oauth
        if oauth and self.path == "/.well-known/oauth-protected-resource/mcp":
            body = json.dumps(
                {
                    "resource": self.mcp_server.url,
                    "authorization_servers": [oauth.issuer],
                    "scopes_supported": ["read"],
                }
            ).encode()
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.record(None)
        if self.refused():
            return
        if self.mcp_server.modern or not self.mcp_server.get:
            self.empty(405)
            return
        if self.headers.get("mcp-session-id") != SESSION:
            self.empty(400)
            return
        last = self.headers.get("last-event-id") or ""
        if last.startswith("call-"):
            self.resume(last)
            return
        self.start_events()
        self.stream(prefix="listen")

    def resume(self, last: str) -> None:
        events = self.mcp_server.replay.pop(last.rsplit("-", 1)[0], None)
        if events is None:
            self.empty(404)
            return
        self.start_events()
        for event_id, message in events:
            self.event(message, event_id)

    def stream(
        self, prefix: str, tag: Any = None, asked: dict[str, Any] | None = None
    ) -> None:
        """Writes the pushed messages this stream carries until the server
        stops: a resource stream carries the updates to the URIs it watches
        and the response that closes it, any other stream the rest."""
        count = 0
        server = self.mcp_server
        with server.answered:
            server.streams += 1
            server.answered.notify_all()
        while True:
            with server.answered:
                server.answered.wait_for(
                    lambda: (
                        any(carries(asked, tag, m) for m in server.outbox)
                        or server.stopping
                    ),
                    1,
                )
                if server.stopping:
                    return
                messages = [m for m in server.outbox if carries(asked, tag, m)]
                server.outbox[:] = [
                    m for m in server.outbox if not carries(asked, tag, m)
                ]
            for message in messages:
                count += 1
                # A message marked "untagged" goes out as the test wrote it.
                if (
                    tag is not None
                    and "method" in message
                    and not message.pop("untagged", False)
                ):
                    params = message.setdefault("params", {})
                    params.setdefault("_meta", {}).setdefault(
                        "io.modelcontextprotocol/subscriptionId", tag
                    )
                try:
                    self.event(message, f"{prefix}-{count}")
                except OSError:
                    return

    def do_POST(self) -> None:
        length = int(self.headers.get("content-length") or 0)
        message = json.loads(self.rfile.read(length))
        self.record(message)
        if self.refused(message):
            return
        method, id = message.get("method"), message.get("id")
        if method is None:
            with self.mcp_server.answered:
                self.mcp_server.answers[id] = message
                self.mcp_server.answered.notify_all()
            self.accepted()
            return
        if self.mcp_server.modern:
            self.modern(message)
            return
        if id is None:
            if method == "notifications/cancelled":
                key = ("cancelled", message["params"]["requestId"])
                with self.mcp_server.answered:
                    self.mcp_server.answers[key] = message
                    self.mcp_server.answered.notify_all()
            self.accepted()
            return
        if method == "initialize":
            self.json(
                id,
                {
                    "protocolVersion": "2025-06-18",
                    "capabilities": self.mcp_server.capabilities,
                    "serverInfo": {"name": "fake-http", "version": "1"},
                },
                session=SESSION,
            )
            return
        if method == "tools/call" and self.mcp_server.expire_next_call.is_set():
            self.mcp_server.expire_next_call.clear()
            self.empty(404)
            return
        if self.headers.get("mcp-session-id") != SESSION:
            # What session-based SDK servers answer before initialize.
            self.json(
                None,
                error={"code": -32000, "message": "Bad Request: No valid session"},
                status=400,
            )
            return
        if method == "tools/list":
            self.events([reply(id, self.page(message))])
            return
        if method == "tools/call":
            self.call(id, message["params"])
            return
        self.events([reply(id, error={"code": -32601, "message": "no"})])

    def page(self, message: dict[str, Any]) -> dict[str, Any]:
        cursor = (message.get("params") or {}).get("cursor")
        tools = self.mcp_server.tools
        if cursor is None and len(tools) > 1:
            return {"tools": tools[:1], "nextCursor": "page-2"}
        return {"tools": tools[1:] if cursor else tools}

    def call(self, id: Any, params: dict[str, Any]) -> None:
        if self.progressed(id, params, {}):
            return
        self.start_events()
        message = params["arguments"].get("message")
        if message == "hang":
            # Answer nothing until the client cancels the request.
            self.mcp_server.answer(("cancelled", id), timeout=20)
            return
        if message == "drop":
            self.drop(id, params)
            return
        asked = f"roots-{id}"
        self.event(
            {
                "jsonrpc": "2.0",
                "method": "notifications/progress",
                "params": {"progressToken": 1, "progress": 0},
            }
        )
        self.event({"jsonrpc": "2.0", "id": asked, "method": "roots/list"})
        answer = self.mcp_server.answer(asked) or {}
        self.event(reply(id, echoed(params, answer.get("error", {}).get("code"))))

    def progressed(
        self, id: Any, params: dict[str, Any], result: dict[str, Any]
    ) -> bool:
        """Answers a call whose message names a progress pattern, on its own
        SSE stream with notifications 200 ms apart under the call's
        `progressToken`. "progress" reports ten steps of ten, then echoes with
        `result`'s fields; "stalled" repeats one value for the call's token
        and advances a token no request sent; "endless" advances the call's
        token; "silent" reports nothing, writing an SSE comment instead. The
        last three go on until the client cancels the call or closes its
        stream, which is recorded as a CLOSED entry naming the call's id. A
        message "for:N" reports request N's progress instead (`misdirected`).
        False for any other message."""
        pattern = params["arguments"].get("message")
        if isinstance(pattern, str) and pattern.startswith("for:"):
            self.misdirected(id, params, int(pattern.removeprefix("for:")))
            return True
        if pattern not in ("progress", "stalled", "endless", "silent"):
            return False
        token = (params.get("_meta") or {}).get("progressToken")
        self.start_events()
        step = 0
        try:
            while not self.cancelled(id):
                if pattern == "progress" and step == 10:
                    self.event(reply(id, {**result, **echoed(params)}))
                    return True
                step += 1
                if pattern == "silent":
                    self.wfile.write(b": waiting\n\n")
                    self.wfile.flush()
                elif token is not None:
                    for update in progress_updates(pattern, token, step):
                        self.event(update)
                time.sleep(0.2)  # noqa: AL030 -- fake server paces SSE progress stream
        except OSError:
            pass
        self.mcp_server.seen.append({"verb": "CLOSED", "message": {"id": id}})
        return True

    def misdirected(self, id: Any, params: dict[str, Any], token: int) -> None:
        """Reports progress for request `token` for four seconds, 200 ms apart,
        both on this call's own stream and on the server's own stream, then
        echoes."""
        self.start_events()
        for step in range(1, 21):
            update = {
                "jsonrpc": "2.0",
                "method": "notifications/progress",
                "params": {"progressToken": token, "progress": step},
            }
            self.event(update)
            self.mcp_server.push(update)
            time.sleep(0.2)  # noqa: AL030 -- fake server paces misdirected updates
        self.event(reply(id, echoed(params)))

    def cancelled(self, id: Any) -> bool:
        with self.mcp_server.answered:
            return ("cancelled", id) in self.mcp_server.answers

    def drop(self, id: Any, params: dict[str, Any]) -> None:
        """Primes the stream, sends a progress event, then closes the
        connection; the response waits for a GET with Last-Event-ID."""
        stream = f"call-{id}"
        progress = {
            "jsonrpc": "2.0",
            "method": "notifications/progress",
            "params": {"progressToken": 1, "progress": 1},
        }
        self.mcp_server.replay[stream] = [(f"{stream}-3", reply(id, echoed(params)))]
        self.wfile.write(f"id: {stream}-1\nretry: 100\ndata:\n\n".encode())
        self.event(progress, f"{stream}-2")
        self.wfile.flush()

    def _validate_modern_envelope(
        self, id: Any, method: Any, params: dict[str, Any]
    ) -> bool:
        meta = params.get("_meta") or {}
        if (
            self.headers.get("mcp-protocol-version") != MODERN
            or meta.get("io.modelcontextprotocol/protocolVersion") != MODERN
        ):
            self.json(
                id,
                error={
                    "code": -32022,
                    "message": "Unsupported protocol version",
                    "data": {"supported": [MODERN], "requested": None},
                },
                status=400,
            )
            return False
        if "io.modelcontextprotocol/clientCapabilities" not in meta:
            self.json(
                id, error={"code": -32602, "message": "no capabilities"}, status=400
            )
            return False
        name = params.get("name") or params.get("uri")
        if self.headers.get("mcp-method") != method or (
            method in ("tools/call", "resources/read", "prompts/get")
            and self.headers.get("mcp-name") != name
        ):
            self.json(
                id, error={"code": -32020, "message": "Header mismatch"}, status=400
            )
            return False
        return True

    def _modern_resources_read(self, id: Any, uri: str) -> None:
        resources = self.mcp_server.resources or {}
        if uri not in resources:
            return self.json(
                id, error={"code": -32002, "message": "resource not found"}
            )
        return self.json(id, {"contents": [{"uri": uri, "text": resources[uri]}]})

    def _modern_tools_call(self, id: Any, params: dict[str, Any]) -> None:
        """Echo a tool call whose `Mcp-Param-Message` header mirrors its
        message, or report its progress pattern."""
        if self.headers.get("mcp-param-message") != params["arguments"].get("message"):
            self.json(
                id,
                error={"code": -32020, "message": "Mcp-Param-Message"},
                status=400,
            )
        elif not self.progressed(id, params, {"resultType": "complete"}):
            self.json(id, {"resultType": "complete", **echoed(params)})

    def _modern_subscriptions_listen(self, id: Any, params: dict[str, Any]) -> None:
        self.start_events()
        asked = params.get("notifications") or {}
        acknowledged: dict[str, Any] = {"toolsListChanged": True}
        # Only a server that declared events listChanged may echo it.
        if (
            self.mcp_server.events
            and asked.get("eventsListChanged")
            and self.mcp_server.event_list_changed
        ):
            acknowledged["eventsListChanged"] = True
        uris = asked.get("resourceSubscriptions")
        if uris is not None:
            # A resource stream; a URI naming "unwatched" is left out.
            acknowledged = {"resourceSubscriptions": []}
            if self.mcp_server.resource_subscribe:
                acknowledged["resourceSubscriptions"] = [
                    uri for uri in uris if "unwatched" not in uri
                ]
        if self.mcp_server.acknowledge:
            self.event(
                {
                    "jsonrpc": "2.0",
                    "method": "notifications/subscriptions/acknowledged",
                    "params": {
                        "_meta": {"io.modelcontextprotocol/subscriptionId": id},
                        "notifications": acknowledged,
                    },
                }
            )
        return self.stream(prefix="sub", tag=id, asked=acknowledged)

    def modern(self, message: dict[str, Any]) -> None:
        method, id = message.get("method"), message.get("id")
        params = message.get("params") or {}
        if not self._validate_modern_envelope(id, method, params):
            return None
        if method == "server/discover":
            return self.json(
                id,
                {
                    "resultType": "complete",
                    "supportedVersions": [MODERN],
                    "capabilities": self.mcp_server.capabilities,
                    "_meta": {
                        "io.modelcontextprotocol/serverInfo": {
                            "name": "fake-modern",
                            "version": "1",
                        }
                    },
                },
            )
        if isinstance(method, str) and method.startswith("events/"):
            return self.events_request(id, method, params)
        if method in ("resources/list", "resources/templates/list"):
            return self.json(id, self.resource_listing(method, params.get("cursor")))
        if method == "resources/read":
            return self._modern_resources_read(id, message["params"]["uri"])
        if method == "tools/list":
            page = self.page(message)
            page.update(resultType="complete", ttlMs=0, cacheScope="private")
            return self.json(id, page)
        if method == "tools/call":
            return self._modern_tools_call(id, params)
        if method == "subscriptions/listen":
            return self._modern_subscriptions_listen(id, params)
        return self.json(
            id, error={"code": -32601, "message": "Method not found"}, status=404
        )

    def resource_listing(self, method: str, cursor: str | None) -> dict[str, Any]:
        """A `resources/list` or `resources/templates/list` answer: no
        templates, and the resources one a page, in URI order, under a cursor
        no client could build itself."""
        if method != "resources/list" or not self.mcp_server.resources:
            key = "resources" if method == "resources/list" else "resourceTemplates"
            return {"resultType": "complete", key: []}
        uris = sorted(self.mcp_server.resources)
        start = int(cursor.split("·")[1]) if cursor else 0
        page: dict[str, Any] = {
            "resultType": "complete",
            "resources": [
                {"uri": uri, "name": uri.rsplit("/", 1)[-1], "mimeType": "text/plain"}
                for uri in uris[start : start + 1]
            ],
        }
        if start + 1 < len(uris):
            page["nextCursor"] = f"⟨opaque·{start + 1}·cursor⟩"
        return page

    def events_request(self, id: Any, method: str, params: dict[str, Any]) -> None:
        """The Events extension: list, stateless poll, and push streams."""
        server = self.mcp_server
        if not server.events:
            # A server that never advertised the extension must answer this.
            return self.json(
                id, error={"code": -32601, "message": "Method not found"}, status=200
            )
        meta = params.get("_meta") or {}
        declared = meta.get("io.modelcontextprotocol/clientCapabilities") or {}
        if EVENTS not in (declared.get("extensions") or {}):
            return self.json(
                id,
                error={
                    "code": -32602,
                    "message": "the client did not declare the Events extension",
                },
                status=400,
            )
        if method == "events/list":
            cursor = params.get("cursor")
            size = server.events_page_size
            if server.event_catalog_pad:
                # A catalogue far larger than a client may keep.
                pad = server.event_catalog_pad
                return self.json(
                    id,
                    {
                        "resultType": "complete",
                        "events": [
                            {
                                "name": "pad",
                                "delivery": ["poll"],
                                "description": "x" * pad,
                            }
                        ],
                    },
                )
            start = 0 if cursor is None else int(cursor.removeprefix("events-"))
            page = server.event_types[start : start + size]
            body: dict[str, Any] = {"resultType": "complete", "events": page}
            if start + size < len(server.event_types):
                body["nextCursor"] = f"events-{start + size}"
            return self.json(id, body)
        if method == "events/poll":
            return self.event_poll(id, params)
        if method == "events/stream":
            return self.event_stream(id, params)
        return self.json(
            id, error={"code": -32601, "message": "Method not found"}, status=200
        )

    def _validate_subscription(
        self, id: Any, name: Any, params: dict[str, Any]
    ) -> bool:
        """Answers an unknown event type or unmirrored headers with the
        error a poll or stream gets at once; True when the request may go
        on."""
        arguments = params.get("arguments") or {}
        if name not in [event["name"] for event in self.mcp_server.event_types]:
            self.json(id, error={"code": -32023, "message": "no such event type"})
            return False
        if self.headers.get("mcp-name") != name:
            self.json(
                id,
                error={"code": -32020, "message": "Header mismatch: Mcp-Name"},
                status=400,
            )
            return False
        # An annotated argument is mirrored into its header, as for a tool.
        region = arguments.get("region")
        if region is not None and self.headers.get("mcp-param-region") != region:
            self.json(
                id,
                error={"code": -32020, "message": "Header mismatch: Mcp-Param-Region"},
                status=400,
            )
            return False
        return True

    def _planted_error(self, id: Any) -> bool:
        """Answers the error a test set for the next poll or stream once, and
        from then on lists the descriptors it named; False when none is set."""
        server = self.mcp_server
        if server.event_error is None:
            return False
        error, server.event_error = server.event_error, None
        if server.event_types_after is not None:
            server.event_types = server.event_types_after
            server.event_types_after = None
        self.json(id, error=error)
        return True

    def _validate_event_poll(self, id: Any, name: Any, params: dict[str, Any]) -> bool:
        if not self._validate_subscription(id, name, params):
            return False
        max_events = params.get("maxEvents")
        if max_events is not None and not 0 < max_events <= 50:
            self.json(id, error={"code": -32602, "message": "maxEvents must be 1..50"})
            return False
        return not self._planted_error(id)

    @staticmethod
    def _select_poll_events(
        log: list[dict[str, Any]],
        floor: int,
        name: Any,
        cursor: str | None,
        max_age: Any,
        limit: int,
    ) -> tuple[list[dict[str, Any]], int, bool, bool]:
        position, truncated, age_floor = replay_start(len(log), floor, cursor, max_age)
        selected: list[dict[str, Any]] = []
        while position < len(log) and len(selected) < limit:
            item = log[position]
            position += 1
            if age_floor is not None and timestamp_ms(item) < age_floor:
                # Before the replay window: skipped, and the client is told.
                truncated = True
                continue
            if item.get("name") == name:
                selected.append(dict(item))
        has_more = any(item.get("name") == name for item in log[position:])
        return selected, position, truncated, has_more

    def _apply_poll_faults(self, name: Any, body: dict[str, Any]) -> None:
        server = self.mcp_server
        if server.event_mismatch:
            # One occurrence of another event type: a malformed poll answer.
            server.event_mismatch = False
            body["events"] = [
                {
                    "eventId": "evt_other",
                    "name": "incident.created",
                    "timestamp": utc_now(),
                    "data": {},
                }
            ]
        if server.event_oversize is not None:
            pad = server.event_oversize
            server.event_oversize = None
            body["events"] = [
                {
                    "eventId": "evt_pad",
                    "name": name,
                    "timestamp": utc_now(),
                    "data": {"pad": "x" * pad},
                }
            ]

    def event_poll(self, id: Any, params: dict[str, Any]) -> None:
        """One self-contained poll: no per-client state, and only this
        subscription's occurrences. The cursor is a position in the global
        history, so two subscriptions to different names may each see their
        own occurrences from the same position."""
        server = self.mcp_server
        name = params.get("name")
        if server.events_poll_delay:
            time.sleep(server.events_poll_delay)  # noqa: AL030 -- fake poll delay
        if not self._validate_event_poll(id, name, params):
            return None
        with server.answered:
            log = list(server.event_log)
            floor = server.event_floor
        max_events = params.get("maxEvents")
        limit = max_events if max_events is not None else 50
        selected, position, truncated, has_more = self._select_poll_events(
            log, floor, name, params.get("cursor"), params.get("maxAgeMs"), limit
        )
        body: dict[str, Any] = {
            "resultType": server.event_result_type,
            "events": selected,
            "cursor": f"cursor-{position}",
            "truncated": truncated,
            "hasMore": has_more,
            "nextPollMs": server.events_next_poll_ms,
        }
        self._apply_poll_faults(name, body)
        return self.json(id, body)

    def event_stream(self, id: Any, params: dict[str, Any]) -> None:
        """One push subscription, held until the client closes it, the
        server stops, or a test ends it with a signal."""
        server = self.mcp_server
        name = params.get("name")
        if not self._validate_subscription(id, name, params) or self._planted_error(id):
            return
        with server.answered:
            history, floor = len(server.event_log), server.event_floor
        position, truncated, age_floor = replay_start(
            history, floor, params.get("cursor"), params.get("maxAgeMs")
        )
        stream = PushStream(self, id, name, position, age_floor)
        with server.answered:
            server.event_streams += 1
            server.answered.notify_all()
        self.start_events()
        try:
            stream.send(
                "notifications/events/active",
                cursor=stream.cursor(),
                truncated=truncated,
                heartbeatMs=server.event_heartbeat_ms,
            )
            stream.run()
        except OSError:
            # The client closed the response: that cancels the subscription.
            with server.answered:
                server.closed_streams += 1
                server.answered.notify_all()
        finally:
            with server.answered:
                server.event_streams -= 1
                server.answered.notify_all()

    def accepted(self) -> None:
        self.empty(202)

    def empty(self, status: int) -> None:
        self.send_response(status)
        self.send_header("content-length", "0")
        self.end_headers()

    def json(
        self,
        id: Any,
        result: Any = None,
        session: str | None = None,
        error: Any = None,
        status: int = 200,
    ) -> None:
        body = json.dumps(reply(id, result, error)).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        if session:
            self.send_header("mcp-session-id", session)
        self.end_headers()
        self.wfile.write(body)

    def start_events(self) -> None:
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("connection", "close")
        self.end_headers()
        self.close_connection = True

    def event(self, message: dict[str, Any], event_id: str | None = None) -> None:
        head = f"id: {event_id}\n".encode() if event_id else b""
        self.wfile.write(
            head + b"event: message\ndata: " + json.dumps(message).encode() + b"\n\n"
        )
        self.wfile.flush()

    def events(self, messages: Iterable[dict[str, Any]]) -> None:
        self.start_events()
        for message in messages:
            self.event(message)


def carries(asked: dict[str, Any] | None, tag: Any, message: dict[str, Any]) -> bool:
    """Whether a stream that acknowledged `asked` for listen request `tag`
    carries a pushed message."""
    watched = (asked or {}).get("resourceSubscriptions")
    if watched is None:
        return message.get("method") != "notifications/resources/updated"
    if "method" not in message:
        return message.get("id") == tag
    uri = (message.get("params") or {}).get("uri")
    return message["method"] == "notifications/resources/updated" and uri in watched


class PushStream:
    """What one held `events/stream` has sent: its position in the history,
    and how many of the test's signals it has acted on."""

    def __init__(
        self,
        handler: Handler,
        id: Any,
        name: Any,
        position: int,
        age_floor: int | None,
    ) -> None:
        self.handler = handler
        self.server = handler.mcp_server
        self.id = id
        self.name = name
        self.position = position
        self.age_floor = age_floor
        self.signalled = len(self.server.stream_signals)

    def send(self, method: str, **params: Any) -> None:
        params["_meta"] = {SUBSCRIPTION_ID: self.id}
        self.handler.event(notification(method, **params))

    def run(self) -> None:
        """Sends each later occurrence of its type, or a heartbeat when
        `heartbeatMs` passes without one, until the server stops or a signal
        ends the stream."""
        server = self.server
        while True:
            with server.answered:
                server.answered.wait_for(self.ready, server.event_heartbeat_ms / 1000)
                if server.stopping:
                    return
                log = list(server.event_log)
                signals = server.stream_signals[self.signalled :]
                self.signalled = len(server.stream_signals)
                silent = server.streams_silent
            if silent and not signals:
                continue
            if not self.signal(signals):
                return
            if not self.occurrences(log) and not signals:
                self.send("notifications/events/heartbeat", cursor=self.cursor())

    def ready(self) -> bool:
        """Whether there is something to send; the caller holds the lock."""
        server = self.server
        unsent = len(server.event_log) > self.position and not server.streams_silent
        signalled = len(server.stream_signals) > self.signalled
        return server.stopping or signalled or unsent

    def cursor(self) -> str | None:
        if self.server.event_null_cursor:
            return None
        return f"cursor-{self.position}"

    def signal(self, signals: list[dict[str, Any]]) -> bool:
        """Sends what the test asked for; False once that ended the stream."""
        for signal in signals:
            if "flood" in signal:
                # Heartbeats back to back, each padded by `pad` bytes.
                pad = "x" * signal.get("pad", 0)
                for _ in range(signal["flood"]):
                    self.send(
                        "notifications/events/heartbeat", cursor=self.cursor(), pad=pad
                    )
                continue
            if "result" in signal:
                final = {"resultType": "complete", "_meta": {SUBSCRIPTION_ID: self.id}}
                self.handler.event(reply(self.id, final))
                return False
            method, error = next(iter(signal.items()))
            self.send(method, error=error)
            if method == "notifications/events/terminated":
                return False
        return True

    def occurrences(self, log: list[dict[str, Any]]) -> bool:
        """Sends the occurrences of its type past its position, each with the
        cursor after it; True when it sent any."""
        sent = False
        while self.position < len(log):
            item = log[self.position]
            self.position += 1
            late = self.age_floor is not None and timestamp_ms(item) < self.age_floor
            if item.get("name") == self.name and not late:
                fields = {key: value for key, value in item.items() if key != "_meta"}
                self.send("notifications/events/event", **fields, cursor=self.cursor())
                sent = True
        return sent


def now_ms() -> int:
    return int(time.time() * 1000)


def utc_now() -> str:
    """RFC 3339 UTC text with millisecond precision."""
    return (
        time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + f".{now_ms() % 1000:03d}Z"
    )


def replay_start(
    history: int, floor: int, cursor: str | None, max_age: Any
) -> tuple[int, bool, int | None]:
    """Where a subscription's replay starts in a history of `history`
    occurrences, whether that skipped history, and the oldest timestamp
    `maxAgeMs` lets through."""
    # `maxAgeMs` is ignored for a null cursor, which already starts now.
    age_floor = (
        now_ms() - max_age if cursor is not None and isinstance(max_age, int) else None
    )
    if cursor is None:
        return history, False, age_floor
    position = int(cursor.removeprefix("cursor-"))
    if position < floor:
        return floor, True, age_floor
    return position, False, age_floor


def timestamp_ms(occurrence: dict[str, Any]) -> int:
    """Milliseconds since the epoch for an occurrence's ISO 8601 timestamp."""
    text = occurrence.get("timestamp") or ""
    try:
        return int(
            datetime.datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
            * 1000
        )
    except ValueError:
        return 0


def progress_updates(pattern: str, token: Any, step: int) -> list[dict[str, Any]]:
    """The notifications one step of a progress pattern sends."""

    def update(token: Any, progress: int, **extra: Any) -> dict[str, Any]:
        params = {"progressToken": token, "progress": progress, **extra}
        return {"jsonrpc": "2.0", "method": "notifications/progress", "params": params}

    if pattern == "progress":
        return [update(token, step, total=10, message=f"step {step} of 10")]
    if pattern == "stalled":
        return [update(token, 1), update(token + 1000, step)]
    return [update(token, step)]


def echoed(params: dict[str, Any], roots: Any = None) -> dict[str, Any]:
    """A call's echo; its `structured` argument comes back as the result's
    `structuredContent`."""
    arguments = params["arguments"]
    text = json.dumps(
        {
            "echoed": arguments.get("message"),
            "tool": params["name"],
            "roots": roots,
        }
    )
    result: dict[str, Any] = {"content": [{"type": "text", "text": text}]}
    if "structured" in arguments:
        result["structuredContent"] = arguments["structured"]
    return result


def notification(method: str, **params: Any) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "method": method, "params": params}


def reply(id: Any, result: Any = None, error: Any = None) -> dict[str, Any]:
    body: dict[str, Any] = {"jsonrpc": "2.0", "id": id}
    body["error" if error else "result"] = error or result
    return body


_SERVER_ATTR_COMMANDS = (
    "tools",
    "event_result_type",
    "event_oversize",
    "event_catalog_pad",
    "event_types",
    "event_heartbeat_ms",
    "event_null_cursor",
    "events_next_poll_ms",
)

# Commands a server method answers, given the command's value.
_SERVER_METHOD_COMMANDS: dict[str, Callable[[Server, Any], Any]] = {
    "stream_signal": Server.signal_streams,
    "streams_silent": Server.silence_streams,
    "event_streams": Server.wait_for_event_streams,
    "closed_streams": lambda server, wanted: (
        server.closed_stream_count()
        if wanted is None
        else server.wait_for_closed_streams(wanted)
    ),
}


def serve(arguments: Sequence[str] | None) -> None:
    """Runs one server for a test in another process (the Gleam MCP client
    conformance suite): prints its URL, then answers one JSON command per
    stdin line with one JSON line. Commands: {"push": message},
    {"tools": [...]}, {"seen": null}, {"answer": id}, {"streams": null},
    {"expire": null}. Events: {"emit_event": occurrence} appends one to the
    history, {"event_gap": true} drops replay behind the current watermark,
    {"event_cursor": null} is the watermark's cursor, {"event_error": {...}}
    makes the next poll or stream fail, then lists the descriptors in its
    optional "event_types_after", {"event_result_type": "..."} sets the next
    results' resultType, {"event_oversize": n} makes the next poll's one
    occurrence's data `n` bytes, {"event_mismatch": true} makes the next poll
    return an occurrence of another type, {"event_catalog_pad": n} makes
    events/list answer one descriptor with an `n`-byte description, and
    {"event_types": [...]} replaces the descriptors, and
    {"events_next_poll_ms": n} sets the `nextPollMs` every poll answers
    with. Push streams:
    {"event_heartbeat_ms": n} sets the heartbeat later streams are granted,
    {"stream_signal": {method: error}} has every open stream send that
    notification (`notifications/events/terminated` then ends it) and
    {"stream_signal": {"result": null}} has each end with its result,
    {"stream_signal": {"flood": n, "pad": m}} has each send n heartbeats at
    once, each padded with m bytes, {"event_null_cursor": bool} makes streams
    send `cursor: null`, as a type without replay does,
    {"streams_silent": bool} stops or restarts everything open streams send,
    {"event_streams": n} waits until n streams are open,
    {"closed_streams": null} counts the streams the client closed, and
    {"closed_streams": n} waits until it has closed n. EOF stops
    it."""
    parser = argparse.ArgumentParser()
    parser.add_argument("--modern", action="store_true")
    parser.add_argument("--no-get", action="store_true")
    parser.add_argument("--tools")
    parser.add_argument("--resources")
    parser.add_argument("--resource-subscribe", action="store_true")
    parser.add_argument("--events", action="store_true")
    parser.add_argument("--no-events-list-changed", action="store_true")
    parser.add_argument("--events-page-size", type=int, default=1)
    parser.add_argument("--events-poll-delay", type=float, default=0.0)
    parser.add_argument("--unacknowledged", action="store_true")
    parser.add_argument("--channel", action="store_true")
    options = parser.parse_args(arguments)
    server = Server(
        modern=options.modern,
        get=not options.no_get,
        tools=json.loads(options.tools) if options.tools else None,
        resources=json.loads(options.resources) if options.resources else None,
        resource_subscribe=options.resource_subscribe,
        events=options.events,
        event_list_changed=not options.no_events_list_changed,
        events_page_size=options.events_page_size,
        events_poll_delay=options.events_poll_delay,
        acknowledge=not options.unacknowledged,
        channel=options.channel,
    ).start()
    print(json.dumps(server.url), flush=True)
    for line in sys.stdin:
        command = json.loads(line)
        print(json.dumps(server.handle_command(command)), flush=True)
    server.stop()


if __name__ == "__main__":
    import sys

    serve(sys.argv[1:])
