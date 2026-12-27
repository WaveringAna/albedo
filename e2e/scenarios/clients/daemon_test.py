"""The daemon process: its listener over real sockets, restarts under load,
its open-file limit, and the boot code it keeps when its install changes.

Each scenario needs the daemon's own VM and listener. A property over request
framing writes generated requests over one real connection, which is the only
place mist's parsing, the router's body reads and the connection's reuse meet.
History paging, transcript healing, the shutdown drain's deadline, body
framing and chunked decoding are checked without a daemon in
apps/albedo/test/albedo/http and apps/albedo/test/albedo/lifecycle.
"""

import contextlib
import http.client
import http.server
import json
import os
import resource
import select
import shutil
import socket
import threading
import urllib.parse
from collections import Counter
from collections.abc import Callable
from dataclasses import dataclass
from itertools import accumulate, pairwise
from pathlib import Path
from typing import Any, override

from hypothesis import HealthCheck, given, settings
from hypothesis import strategies as st

import hypothesis_profiles
import subproc
from harness import (
    ROOT,
    Albedo,
    Provider,
    Reply,
    operation_id,
    python,
    text,
    wait_until,
)
from scenario_support.inspect_support import Inspection

# More client connections than a macOS shell's default open-file limit.
CONNECTIONS = 300


@dataclass
class HeldCatalog:
    url: str
    release: Callable[[], None]


def held_catalog() -> HeldCatalog:
    """A local models catalog whose every request waits until it is released."""
    released = threading.Event()

    class Handler(http.server.BaseHTTPRequestHandler):
        @override
        def log_message(self, *args: Any, **kwargs: Any) -> None:
            pass

        def do_GET(self) -> None:
            released.wait()

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()

    def release() -> None:
        released.set()
        server.shutdown()
        server.server_close()

    return HeldCatalog(f"http://127.0.0.1:{server.server_port}/api.json", release)


# ---- request framing over one connection -----------------------------------
#
# The rule, from RFC 9112 and docs/http-api-design.md: each complete,
# well-formed request gets exactly one response, in order. A request whose
# framing is ambiguous, unsupported, malformed, or over its route's limit, or
# that fails the host, origin or bearer check, gets one refusal with
# `Connection: close`, and nothing after it on the connection is read as a
# request. The daemon may end any response with `Connection: close`, which it
# does when bytes arrive behind a request so the client resends them, but it
# never closes silently while complete requests remain. A head mist cannot
# parse, or a body the client stops sending, ends with at most one 400.

# docs/http-api-design.md: ordinary JSON request bodies allow up to 64 KiB.
ORDINARY_LIMIT = 65_536
# Each occurrence becomes a fresh UUIDv7 when sent: a visit refuses a stale one.
IDENTITY = b"00000000-0000-7000-8000-00000000cafe"
# A complete request without credentials, inside generated bodies. Answered,
# it is a 401 where no generated request expects one.
SMUGGLED = b"GET /server HTTP/1.1\r\nHost: smuggled\r\n\r\n"
# How long a daemon may take to answer or close. Mist itself gives a head or a
# body 15 s.
DEADLINE = 30


@dataclass(frozen=True)
class Answer:
    """A complete, well-formed request: one response with this status."""

    status: int
    close: bool = False


@dataclass(frozen=True)
class Refuse:
    """One refusal with this status and `Connection: close`, for this fault."""

    status: int
    fault: str


@dataclass(frozen=True)
class Drop:
    """An unparsable head or a cut body: a 400 refusal or nothing."""


type Outcome = Answer | Refuse | Drop


@dataclass(frozen=True)
class Step:
    wire: bytes
    outcome: Outcome


@dataclass(frozen=True)
class Exchange:
    """Steps written over one connection, in pieces split at `cuts`, waiting
    for the response to each step `waits` marks. Unless it aborts, the client
    half-closes after its last byte and reads until the daemon closes."""

    steps: tuple[Step, ...]
    waits: tuple[bool, ...]
    cuts: tuple[int, ...]
    abort: bool


@dataclass(frozen=True)
class Response:
    status: int
    close: bool


def expected(steps: tuple[Step, ...]) -> list[Outcome]:
    """The steps a connection answers: up to the first one that ends it."""
    outcomes: list[Outcome] = []
    for step in steps:
        outcomes.append(step.outcome)
        if not isinstance(step.outcome, Answer) or step.outcome.close:
            break
    return outcomes


def _response_mismatch(
    index: int, outcome: Outcome, response: Response, *, is_last: bool
) -> str | None:
    match outcome:
        case Answer(status=status, close=close):
            if response.status != status:
                return f"response {index} is {response.status}, not {status}"
            if close and not response.close:
                return f"response {index} keeps a connection the client closed"
        case Refuse(status=status):
            if response != Response(status, True):
                return f"response {index} is {response}, not a {status} refusal"
        case Drop():
            if response != Response(400, True):
                return f"response {index} is {response}, not a 400 refusal"
    if response.close and not is_last:
        return f"response {index} said close, and more responses followed"
    return None


def mismatch(outcomes: list[Outcome], responses: list[Response]) -> str | None:
    """How `responses` break the rule for `outcomes`, or None."""
    if len(responses) > len(outcomes):
        return "more responses than requests: bytes were read as a request"
    last_index = len(responses) - 1
    for index, (outcome, response) in enumerate(zip(outcomes, responses, strict=False)):
        problem = _response_mismatch(
            index, outcome, response, is_last=index == last_index
        )
        if problem is not None:
            return problem
    if len(responses) < len(outcomes):
        if (responses and responses[-1].close) or isinstance(
            outcomes[len(responses)], Drop
        ):
            return None
        return f"closed without answering request {len(responses)}"
    return None


class Reader:
    """Final responses read off one connection, one at a time."""

    def __init__(self, connection: socket.socket) -> None:
        self.connection = connection
        self.data = b""
        self.closed = False

    def fill(self) -> None:
        try:
            chunk = self.connection.recv(65536)
        except ConnectionResetError:
            chunk = b""
        except TimeoutError:
            raise AssertionError(f"no response or close in {DEADLINE} s") from None
        self.closed = not chunk
        self.data += chunk

    def _read_head(self) -> bytes | None:
        while b"\r\n\r\n" not in self.data and not self.closed:
            self.fill()
        if b"\r\n\r\n" not in self.data:
            if self.data:
                raise AssertionError(f"truncated response {self.data[:200]!r}")
            return None
        head, self.data = self.data.split(b"\r\n\r\n", 1)
        return head

    def _consume_body(self, length: int) -> None:
        while len(self.data) < length and not self.closed:
            self.fill()
        if len(self.data) < length:
            raise AssertionError("response body cut short")
        self.data = self.data[length:]

    def next(self) -> Response | None:
        """The next final response, or None once the daemon has closed."""
        while (response := self.read_response()) is not None:
            if response.status >= 200:
                return response
        return None

    def read_response(self) -> Response | None:
        """Read one wire response, including provisional statuses."""
        head = self._read_head()
        if head is None:
            return None
        lines = head.split(b"\r\n")
        status = int(lines[0].split(b" ")[1])
        fields = {
            name.strip().lower(): value.strip().lower()
            for name, _, value in (line.partition(b":") for line in lines[1:])
        }
        self._consume_body(int(fields.get(b"content-length", b"0")))
        return Response(status, b"close" in fields.get(b"connection", b""))

    def accept_fragment_reply(self) -> None:
        """Give the listener a chance to process this fragment before sending more."""
        ready, _, _ = select.select([self.connection], [], [], 0.002)
        if ready:
            self.fill()


def _exchange_wire_plan(exchange: Exchange) -> tuple[bytes, set[int], list[int]]:
    wires = []
    for step in exchange.steps:
        wire = step.wire
        while IDENTITY in wire:
            wire = wire.replace(IDENTITY, operation_id().encode(), 1)
        wires.append(wire)
    wire = b"".join(wires)
    ends = list(accumulate(len(part) for part in wires))
    waits = {
        end
        for end, step, wait in zip(ends, exchange.steps, exchange.waits, strict=False)
        if wait and isinstance(step.outcome, Answer)
    }
    cuts = {cut % (len(wire) + 1) for cut in exchange.cuts}
    bounds = sorted({0, *cuts, *waits, len(wire)})
    return wire, waits, bounds


def _send_exchange_chunks(
    connection: socket.socket,
    reader: Reader,
    wire: bytes,
    bounds: list[int],
    waits: set[int],
    responses: list[Response],
) -> None:
    for start, end in pairwise(bounds):
        connection.sendall(wire[start:end])
        if end not in waits:
            reader.accept_fragment_reply()
            if reader.closed:
                return
            continue
        response = reader.next()
        if response is None:
            return
        responses.append(response)
        if response.close:
            return


def converse(app: Albedo, exchange: Exchange) -> list[Response] | None:
    """Write the exchange and read its responses; None when it aborts.

    After a step it waits for, the client reads that step's response before
    writing on; other steps follow at once, pipelined."""
    address = urllib.parse.urlsplit(app.base)
    wire, waits, bounds = _exchange_wire_plan(exchange)
    responses: list[Response] = []
    with socket.create_connection(
        (address.hostname, address.port), timeout=DEADLINE
    ) as connection:
        connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        reader = Reader(connection)
        try:
            _send_exchange_chunks(connection, reader, wire, bounds, waits, responses)
            if exchange.abort:
                return None
            connection.shutdown(socket.SHUT_WR)
        except OSError:
            # The daemon refused and closed while the client still wrote.
            if exchange.abort:
                return None
        while (response := reader.next()) is not None:
            responses.append(response)
        return responses


@dataclass(frozen=True)
class Site:
    """Where the exchanges go: the daemon's address, token and a session."""

    host: str
    token: str
    session: str


@dataclass(frozen=True)
class Target:
    method: str
    path: str
    status: int
    # The route takes a JSON body, which `{}` satisfies.
    json: bool = False
    limit: int = ORDINARY_LIMIT


def targets(site: Site) -> list[Target]:
    """Routes an answered request may take: reads and a recorded visit."""
    return [
        Target("GET", "/server", 200),
        Target("GET", "/missing", 404),
        Target("POST", "/missing", 404),
        Target(
            "PUT", f"/sessions/{site.session}/visits/{IDENTITY.decode()}", 200, True
        ),
    ]


def refused_targets(site: Site) -> list[Target]:
    """Answered routes, and one that would start a turn: input admission,
    whose limit docs/http-api-design.md gives."""
    inputs = f"/sessions/{site.session}/inputs/{IDENTITY.decode()}"
    return [*targets(site), Target("PUT", inputs, 0, True, 100_200_000)]


type Fields = list[tuple[str, str]]


def head(site: Site, target: Target, fields: Fields, host: bool = True) -> bytes:
    lines = [f"{target.method} {target.path} HTTP/1.1"]
    if host:
        lines.append(f"Host: {site.host}")
    lines += [f"{name}: {text}" for name, text in fields]
    return ("\r\n".join(lines) + "\r\n\r\n").encode()


def name(field: str) -> st.SearchStrategy[str]:
    """A field name in any case: names are case-insensitive."""
    return st.sampled_from([field, field.lower(), field.upper()])


def padded(text: str) -> st.SearchStrategy[str]:
    """A field value with optional whitespace around it."""
    return st.tuples(st.sampled_from(["", " ", "\t"]), st.sampled_from(["", " "])).map(
        lambda pad: pad[0] + text + pad[1]
    )


@st.composite
def content(draw: st.DrawFn, target: Target) -> bytes:
    """Body bytes full of framing: CRLFs, chunk ends, and a whole request
    that only a smuggling bug would answer. Sometimes the limit exactly."""
    if target.json:
        return b"{}"
    if target.method == "GET":
        return draw(st.sampled_from([b"", b"{}", SMUGGLED]))
    pieces = [b"{}", b"\r\n", b"0\r\n\r\n", SMUGGLED, b"a" * 100]
    data = b"".join(draw(st.lists(st.sampled_from(pieces), max_size=8)))
    if draw(st.integers(0, 9)) == 9:
        data = (data + b"b" * target.limit)[: target.limit]
    return data


@st.composite
def chunked(draw: st.DrawFn, data: bytes) -> bytes:
    """`data` as a valid chunked body: any chunk sizes, size digits in either
    case or zero-padded, chunk extensions, and trailers that frame nothing."""
    cuts = draw(st.sets(st.integers(1, max(1, len(data) - 1)), max_size=4))
    bounds = [0, *sorted(cut for cut in cuts if cut < len(data)), len(data)]
    wire = b""
    for start, end in pairwise(bounds):
        if start < end:
            size = end - start
            digits = draw(st.sampled_from([f"{size:x}", f"{size:X}", f"00{size:x}"]))
            extension = draw(st.sampled_from(["", ";a=b", ";flag", ';q="x y"']))
            wire += f"{digits}{extension}\r\n".encode() + data[start:end] + b"\r\n"
    trailers = draw(st.lists(st.sampled_from(["X-Sum: 1", "Expires: 0"]), max_size=2))
    return wire + b"0\r\n" + "".join(t + "\r\n" for t in trailers).encode() + b"\r\n"


@st.composite
def framed(draw: st.DrawFn, target: Target) -> tuple[Fields, bytes]:
    """A valid framing of a generated body for the target."""
    data = draw(content(target))
    style = draw(st.sampled_from(["length", "chunked", "none"]))
    if style == "none" and not data:
        return [], b""
    if style == "chunked":
        coding = draw(padded(draw(st.sampled_from(["chunked", "Chunked"]))))
        return [(draw(name("Transfer-Encoding")), coding)], draw(chunked(data))
    fields = [(draw(name("Content-Length")), draw(padded(str(len(data)))))]
    if data and draw(st.booleans()):
        fields.append(("Expect", "100-continue"))
    return fields, data


@st.composite
def answered(draw: st.DrawFn, site: Site) -> Step:
    """A complete, well-formed request."""
    target = draw(st.sampled_from(targets(site)))
    fields, data = draw(framed(target))
    fields.append(("Authorization", f"Bearer {site.token}"))
    if target.json:
        fields.append(("Content-Type", "application/json"))
    if draw(st.booleans()):
        fields.append(("Content-Encoding", "identity"))
    option = draw(st.sampled_from([None, "keep-alive", "close", "Close"]))
    if option:
        fields.append((draw(name("Connection")), option))
    # Repeated and long fields that frame nothing.
    fields += [("X-Note", "a")] * draw(st.integers(0, 2))
    if draw(st.integers(0, 9)) == 9:
        fields.append(("X-Pad", "p" * draw(st.integers(1000, 40_000))))
    fields = list(draw(st.permutations(fields)))
    close = option is not None and option.lower() == "close"
    return Step(head(site, target, fields) + data, Answer(target.status, close))


FRAMING = ("content-length", "transfer-encoding", "expect")


# Each way a request can break one rule, grouped in the documented order of
# the checks: mist refuses the host before the daemon sees the request, and
# the daemon checks the origin before routing, and the bearer before it
# touches the body (docs/http-api-design.md).
FAULTS = {
    "host": ["no host", "two hosts"],
    "origin": ["foreign origin"],
    "bearer": ["no bearer", "wrong bearer"],
    "body": [
        "content coding",
        "length and chunked",
        "two lengths",
        "two codings",
        "other coding",
        "bad length",
        "length over limit",
        "bad chunk size",
        "bad chunk end",
        "framing trailer",
        "chunks over limit",
    ],
}
RULES = list(FAULTS)
# Fields the body faults replace.
FRAMING = ("content-length", "transfer-encoding", "expect")


@st.composite
def misframed(
    draw: st.DrawFn, fault: str, target: Target, data: bytes
) -> tuple[Fields, bytes, int]:
    """The framing fields and body of a body fault, and its refusal status."""
    length, coding = draw(name("Content-Length")), draw(name("Transfer-Encoding"))
    match fault:
        case "content coding":
            fields = [(length, str(len(data)))]
            fields.append(("Content-Encoding", draw(st.sampled_from(["gzip", "br"]))))
            return fields, data, 415
        case "length and chunked":
            body = draw(chunked(data))
            fields = [(length, str(len(body))), (coding, "chunked")]
            return list(draw(st.permutations(fields))), body, 400
        case "two lengths":
            other = draw(st.sampled_from([len(data), 0, len(data) + 2]))
            fields = [(length, str(len(data))), (length, str(other))]
            return list(draw(st.permutations(fields))), data, 400
        case "two codings":
            first = draw(st.sampled_from(["chunked", "gzip", "identity"]))
            return [(coding, first), (coding, "chunked")], draw(chunked(data)), 400
        case "other coding":
            other = draw(
                st.sampled_from(
                    ["gzip", "identity", "gzip, chunked", "chunked, chunked"]
                )
            )
            return [(coding, other)], data, 400
        case "bad length":
            bad = draw(st.sampled_from(["+2", "-1", "1x", "2, 2", "0x2", "1 0", ""]))
            return [(length, bad)], data, 400
        case "length over limit":
            declared = draw(st.integers(target.limit + 1, 10**15))
            return [(length, str(declared))], data, 413
        case "bad chunk size":
            size = draw(st.sampled_from(["zz", "", "-2", "0x2", " 2", "1" * 17]))
            return [(coding, "chunked")], f"{size}\r\n{{}}\r\n0\r\n\r\n".encode(), 400
        case "bad chunk end":
            return [(coding, "chunked")], b"2\r\n{}XX0\r\n\r\n" + data, 400
        case "framing trailer":
            trailer = draw(
                st.sampled_from(
                    ["Content-Length: 2", "Transfer-Encoding: chunked", "Host: y"]
                )
            )
            body = f"2\r\n{{}}\r\n0\r\n{trailer}\r\n\r\n".encode()
            return [(coding, "chunked")], body, 400
        case _:
            assert fault == "chunks over limit"
            body = draw(chunked(data + b"c" * (target.limit + 1 - len(data))))
            return [(coding, "chunked")], body, 413


@st.composite
def refused(draw: st.DrawFn, site: Site, fault: str) -> Step:
    """A request with `fault`, and maybe faults in rules checked after it,
    which the first fault's refusal answers."""
    rule = next(rule for rule in RULES if fault in FAULTS[rule])
    faults = [fault] + [
        draw(st.sampled_from(FAULTS[later]))
        for later in RULES[RULES.index(rule) + 1 :]
        if draw(st.integers(0, 2)) == 2
    ]
    targets = refused_targets(site)
    if "chunks over limit" in faults:
        # Input admission's limit is too large to send past.
        targets = targets[:-1]
    target = draw(st.sampled_from(targets))
    fields, data = draw(framed(target))
    if target.json:
        fields.append(("Content-Type", "application/json"))
    statuses = {"no host": 400, "two hosts": 400, "foreign origin": 403}
    statuses |= {"no bearer": 401, "wrong bearer": 401}
    if "foreign origin" in faults:
        fields.append(("Origin", "https://attacker.example"))
    if "no bearer" not in faults:
        token = "wrong" if "wrong bearer" in faults else site.token
        fields.append(("Authorization", f"Bearer {token}"))
    if faults[-1] in FAULTS["body"]:
        broken, data, statuses[faults[-1]] = draw(misframed(faults[-1], target, data))
        fields = [field for field in fields if field[0].lower() not in FRAMING]
        fields += broken
    if "two hosts" in faults:
        fields.append(("Host", draw(st.sampled_from([site.host, "other.example"]))))
    fields = list(draw(st.permutations(fields)))
    wire = head(site, target, fields, host="no host" not in faults) + data
    return Step(wire, Refuse(statuses[fault], fault))


@st.composite
def dropped(draw: st.DrawFn, site: Site) -> Step:
    """A head mist cannot parse."""
    bearer = f"Authorization: Bearer {site.token}\r\n"
    heads = [
        b"GARBAGE\r\n\r\n",
        b"GET /server\r\n\r\n",
        f"GET /server HTTP/2.0\r\nHost: {site.host}\r\n\r\n".encode(),
        f"GET /server HTTP/1.1\r\nHost: {site.host}\r\nNo colon\r\n\r\n".encode(),
        f"POST /missing HTTP/1.1\r\nHost: {site.host}\r\n{bearer}"
        "Content-Length : 2\r\n\r\n{}".encode(),
    ]
    return Step(draw(st.sampled_from(heads)), Drop())


@st.composite
def cut(draw: st.DrawFn, site: Site) -> Step:
    """A request the client stops sending partway, then half-closes."""
    step = draw(answered(site))
    return Step(step.wire[: draw(st.integers(1, len(step.wire) - 1))], Drop())


@st.composite
def exchanges(draw: st.DrawFn, site: Site, fault: str | None) -> Exchange:
    """Requests over one connection, ending in a refusal for `fault`, or
    without one in any other way."""
    steps = draw(st.lists(answered(site), min_size=0 if fault else 1, max_size=3))
    ends = ["dropped", "cut"]
    last = "refused" if fault else draw(st.sampled_from(["none", *ends]))
    if last == "cut":
        steps.append(draw(cut(site)))
    elif last != "none":
        steps.append(draw(refused(site, fault) if fault else dropped(site)))
        # Bytes after a step that ends the connection are never a request.
        if draw(st.booleans()):
            steps.append(draw(answered(site)))
    # Mostly one request at a time, so steps past the first are reached.
    waited = st.integers(0, 3).map(lambda pick: pick < 3)
    waits = draw(st.lists(waited, min_size=len(steps), max_size=len(steps)))
    cuts = draw(st.lists(st.integers(0, 10**6), max_size=6))
    abort = draw(st.integers(0, 9)) == 9
    return Exchange(tuple(steps), tuple(waits), tuple(cuts), abort)


def served(app: Albedo) -> int:
    """The status of a fresh connection's `GET /server`."""
    address = urllib.parse.urlsplit(app.base)
    assert address.hostname is not None
    connection = http.client.HTTPConnection(
        address.hostname, address.port, timeout=DEADLINE
    )
    try:
        headers = {"Authorization": "Bearer " + app.connection["token"]}
        connection.request("GET", "/server", headers=headers)
        response = connection.getresponse()
        response.read()
        return response.status
    finally:
        connection.close()


def _check_head_and_body_arrive_separately(app: Albedo, site: Site) -> None:
    """The provisional reply proves the listener parsed the head before the body."""
    address = urllib.parse.urlsplit(app.base)
    visit = Target("PUT", f"/sessions/{site.session}/visits/{operation_id()}", 200)
    fields = [
        ("Authorization", f"Bearer {site.token}"),
        ("Content-Type", "application/json"),
        ("Expect", "100-continue"),
        ("Content-Length", "2"),
    ]
    with socket.create_connection(
        (address.hostname, address.port), timeout=DEADLINE
    ) as connection:
        connection.sendall(head(site, visit, fields))
        reader = Reader(connection)
        assert reader.read_response() == Response(100, False)
        connection.sendall(b"{}")
        response = reader.next()
        assert response is not None and response.status == 200


def _restart_load_script(request: dict[str, Any]) -> Reply:
    called = any(message.get("role") == "tool" for message in request["messages"])
    return text("done") if called else python("x = 1")


def _hammer_daemon(
    base: str,
    token: str,
    paths: list[tuple[str, str, Any]],
    stop: threading.Event,
) -> None:
    # One kept-alive connection per worker, reopened only when the
    # daemon drops it: a fresh socket per request exhausts the host's
    # ephemeral ports within seconds, which fails every other
    # connection on the machine, live sessions included.
    address = urllib.parse.urlsplit(base)
    assert address.hostname is not None
    headers = {
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
    }
    connection: http.client.HTTPConnection | None = None
    while not stop.is_set():
        for method, path, body in paths:
            try:
                connection = connection or http.client.HTTPConnection(
                    address.hostname, address.port, timeout=20
                )
                payload = None if body is None else json.dumps(body)
                connection.request(method, path, payload, headers)
                connection.getresponse().read()
            except http.client.HTTPException, OSError:
                if connection:
                    connection.close()
                connection = None
                stop.wait(0.01)
    if connection:
        connection.close()


def test_restarts_under_load_leave_no_crash_loop() -> None:
    # Shutdown closes each session and then the store before the VM halts,
    # and work keeps running meanwhile. Each of these once crashed into a
    # loop the log shows:
    # - requests queued behind the drain died with the registry ("callee
    #   exited"), and later ones found no registry at all;
    # - the supervisor restarted the registry inside the window, and its
    #   init panicked on the closed store until the supervisor gave up;
    # - the Discord manager, which rereads its bots every two seconds,
    #   read the closed store, crashed, and read again at once.
    # Kernels make the drain take a while, a held catalog fetch keeps the
    # VM up past the store, the probe holds the reader pool closing for
    # three seconds so a timer tick lands in the close, and a second
    # shutdown must not start a second drain. A second restart runs with
    # the catalog still held.
    catalog = held_catalog()
    with (
        Provider(_restart_load_script) as provider,
        contextlib.ExitStack() as cleanup,
        Albedo(provider, prepare=lambda app: app.env.update(ALBEDO_INSPECT="1")) as app,
    ):
        cleanup.callback(catalog.release)
        settings = json.loads((app.home / "extensions.json").read_text())
        settings["models"] = {"url": catalog.url}
        (app.home / "extensions.json").write_text(json.dumps(settings))
        (app.home / "models.json").unlink(missing_ok=True)
        sessions = [app.session() for _ in range(3)]
        for session in sessions:
            app.prompt(session, "keep a variable").close()
        for session in sessions:
            app.idle(session)
        log = app.home / "daemon.log"
        before = log.stat().st_size if log.exists() else 0
        probe = Inspection(
            app, ROOT / "e2e/fixtures/probes/albedo_store_close_probe.erl"
        )
        assert probe.call_json("hold_json") == {"held": True}

        stop = threading.Event()
        paths: list[tuple[str, str, Any]] = [
            ("GET", "/sessions", None),
            ("GET", "/providers/fixture/models", None),
        ]
        for session in sessions:
            paths += [
                ("GET", f"/sessions/{session}?tail=0", None),
                ("GET", f"/sessions/{session}/history?view=checkpoints", None),
                ("GET", f"/sessions?parent_id={session}", None),
                ("GET", f"/sessions/{session}/configuration", None),
            ]

        workers = [
            threading.Thread(
                target=_hammer_daemon,
                args=(app.base, app.connection["token"], paths, stop),
            )
            for _ in range(6)
        ]
        for worker in workers:
            worker.start()
        try:
            # restart() asks again while the first drain runs.
            with app.api("/server") as response:
                instance_id = json.load(response)["instance_id"]
            app.api("/server/shutdown", {"instance_id": instance_id}).close()
            app.restart()
        finally:
            stop.set()
            for worker in workers:
                worker.join()
        app.restart()
        tail = log.read_text(errors="replace")[before:]
        for marker in (
            "Noproc",
            "callee exited",
            "Callee subject had no owner",
            "reached_max_restart_intensity",
            "the store stopped",
        ):
            assert marker not in tail


def test_request_framing_over_one_connection() -> None:
    # Body framing, chunked decoding and their refusals are checked in
    # process by body_framing_test.gleam and chunked_body_test.gleam. Only
    # a socket into the assembled listener shows what mist and the router
    # do with the bytes on one connection: which they answer, which they
    # refuse, which they never read, and whether the daemon still serves
    # afterwards. Generated exchanges pipeline requests, split writes at
    # any byte, mix fixed-length and chunked bodies, and end in refusals,
    # unparsable heads, cut bodies, half-closes and aborts; the reference
    # model at `expected` and `mismatch` states what must come back.
    with Provider(lambda _request: text("answer")) as provider:
        seen: Counter[str] = Counter()
        with Albedo(provider) as app:
            session = app.session()
            before = app.history(session)
            site = Site(
                urllib.parse.urlsplit(app.base).netloc,
                app.connection["token"],
                session,
            )
            _check_head_and_body_arrive_separately(app, site)

            def check(exchange: Exchange) -> None:
                responses = converse(app, exchange)
                if responses is not None:
                    outcomes = expected(exchange.steps)
                    problem = mismatch(outcomes, responses)
                    if problem:
                        raise AssertionError(f"{problem}: {responses}")
                    seen["kept alive"] += len(responses) >= 2
                    seen.update(
                        outcome.fault
                        for outcome in outcomes[: len(responses)]
                        if isinstance(outcome, Refuse)
                    )
                    seen["dropped"] += isinstance(outcomes[-1], Drop)
                assert served(app) == 200

            # One property per fault, so the gate's budget reaches each.
            for fault in [None, *[*faults for faults in FAULTS.values()]]:

                @settings(
                    max_examples=hypothesis_profiles.cases(60 if fault is None else 8),
                    suppress_health_check=[
                        HealthCheck.too_slow,
                        HealthCheck.data_too_large,
                    ],
                )
                @given(exchange=exchanges(site, fault))
                def framing(exchange: Exchange) -> None:
                    check(exchange)

                framing()
            # No refused input started a turn.
            assert app.history(session) == before
        assert not provider.requests
        if (
            hypothesis_profiles.PROFILE == "gate"
            and "ALBEDO_PROPERTY_CASES" not in os.environ
        ):
            # The gate's seed must reach kept-alive connections and each fault.
            wanted = {"kept alive", "dropped"} | {*faults for faults in FAULTS.values()}
            assert wanted <= {key for key, count in seen.items() if count}


def test_a_daemon_started_from_a_macos_shell_answers_hundreds_of_connections() -> None:
    # macOS starts a shell at a soft limit of 256 open files. The CLI, like
    # any Go program, lifts its own limit but starts children on the
    # original one, and a few hundred client connections would then run
    # the daemon out of files and take its listener down mid-accept.
    hard = resource.getrlimit(resource.RLIMIT_NOFILE)[1]

    def prepare(app: Albedo) -> None:
        app.daemon.open_files = (256, hard)

    with Albedo(prepare=prepare) as app, contextlib.ExitStack() as cleanup:
        headers = {"Authorization": "Bearer " + app.connection["token"]}
        connections = []
        for _ in range(CONNECTIONS):
            connection = http.client.HTTPConnection(
                "127.0.0.1", app.connection["port"], timeout=20
            )
            connection.connect()
            cleanup.callback(connection.close)
            connections.append(connection)
        for connection in connections:
            connection.request("GET", "/server", headers=headers)
            response = connection.getresponse()
            response.read()
            assert response.status == 200


def test_boot_code_survives_install_changes() -> None:
    # Erlang loads modules on first call, so the daemon keeps a copy of
    # the code it booted with (boot_code). Three changes under a running
    # daemon each once broke it:
    # - a package upgrade deletes the install it started from: the first
    #   settings save afterwards needed a module nothing had loaded,
    #   failed with undef halfway through its publication, and left every
    #   settings read failing until a restart;
    # - a build rewrites a beam in place (Gleam 1.19 writes its compiled
    #   forms to the same inode): a module first loaded afterwards ran the
    #   new code beside the old;
    # - an ordinary text turn must not load the ACP stack, which only an
    #   editor connection needs.
    root = Path(
        subproc.run(
            [
                "erl",
                "-noshell",
                "-eval",
                "io:put_chars(code:root_dir()), halt().",
            ],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
    )

    def compile_probe(app: Albedo, value: str) -> None:
        source = app.root / "albedo_lazy_probe.erl"
        source.write_text(
            f"-module(albedo_lazy_probe). -export([value/0]). value() -> {value}.\n"
        )
        compiled = app.root / "compiled"
        compiled.mkdir(exist_ok=True)
        subproc.run(
            ["erlc", "-o", str(compiled), str(source)],
            check=True,
        )
        (app.root / "probe/ebin/albedo_lazy_probe.beam").write_bytes(
            (compiled / "albedo_lazy_probe.beam").read_bytes()
        )

    def prepare(app: Albedo) -> None:
        install = app.root / "erlang"
        root.copy(install, follow_symlinks=False, preserve_metadata=True)
        # A copy of the nix store keeps its read-only directories.
        for directory, _, _ in os.walk(install):
            Path(directory).chmod(0o755)
        ebin = app.root / "probe/ebin"
        ebin.mkdir(parents=True)
        (ebin / "probe.app").write_text(
            '{application, probe, [{vsn, "1"}, {modules, [albedo_lazy_probe]}]}.\n'
        )
        compile_probe(app, "before")
        # erl finds its root from its own path, but nix's erl is a wrapper
        # that runs the original by absolute path; ERL_ROOTDIR wins in both.
        # This scenario verifies the real upgrade protection, not the test
        # daemon's normal fast boot mode.
        app.daemon.env.pop("ALBEDO_PRELOAD", None)
        app.env["ERL_FLAGS"] += f" -pa {ebin}"
        app.daemon.env.update(
            ALBEDO_INSPECT="1",
            ERL_ROOTDIR=str(install),
            PATH=f"{install / 'bin'}{os.pathsep}{app.daemon.env['PATH']}",
        )

    modules = "['albedo@assembly@acp@acp_session', 'albedo@http@connections@http_acp']"
    with Albedo(prepare=prepare) as app:
        inspection = Inspection(app)

        def preload_outcome() -> str | None:
            result = inspection.evaluate(
                'io:format("~p", [Call(persistent_term, get, '
                "[{albedo_code, preloaded}, pending])])"
            )
            return None if result == "pending" else result

        outcome = wait_until(preload_outcome, 60, "preload never finished")
        assert outcome.startswith("{ok,"), outcome

        # A beam rewritten after boot: the first call loads the boot copy.
        assert (
            inspection.evaluate(
                'io:format("~p", [Call(code, is_loaded, [albedo_lazy_probe])])'
            )
            == "false"
        )
        compile_probe(app, "updated")
        assert (
            inspection.evaluate('io:format("~p", [Call(albedo_lazy_probe, value, [])])')
            == "before"
        )

        # An ordinary text turn leaves the ACP modules, which exist,
        # unloaded.
        unknown = json.loads(
            inspection.evaluate(
                "io:put_chars(json:encode([atom_to_binary(M) || M <- "
                + modules
                + ", Call(code, which, [M]) =:= non_existing]))"
            )
        )
        assert unknown == [], "ACP module names must refer to existing modules"
        session = app.session()
        app.prompt(session, "hello").close()
        app.idle(session)
        loaded = json.loads(
            inspection.evaluate(
                "io:put_chars(json:encode([atom_to_binary(M) || M <- "
                + modules
                + ", Call(code, is_loaded, [M]) =/= false]))"
            )
        )
        assert loaded == [], "ordinary text turns must not load the ACP stack"

        # The install it started from disappears.
        install = app.root / "erlang"
        assert inspection.evaluate("io:put_chars(Call(code, root_dir, []))") == str(
            install
        )
        shutil.rmtree(install)
        # An unused OTP module stays unloaded, but its boot-time beam is
        # still available after the install disappears.
        assert (
            inspection.evaluate('io:format("~p", [Call(code, is_loaded, [snmp_pdus])])')
            == "false"
        )
        assert (
            inspection.evaluate(
                'io:format("~p", [Call(code, ensure_loaded, [snmp_pdus])])'
            )
            == "{module,snmp_pdus}"
        )

        route = "/settings/ui"
        with app.api(route) as response:
            ui = json.load(response)
            etag = response.headers["ETag"]
        # The HTTP field filter is separate from the settings validator. The
        # shared preference can change without rewriting the startup result.
        patch = {"tools": not ui["tools"], "prometheus": not ui["prometheus"]}
        with app.api(
            route, patch, method="PATCH", headers={"If-Match": etag}
        ) as response:
            saved = json.load(response)["resource"]["value"]
            assert saved["tools"] == patch["tools"]
            assert saved["prometheus"] == patch["prometheus"]
            assert saved["prometheus_status"] == ui["prometheus_status"]
        assert not (app.home / ".settings-recovery").exists()
        with app.api("/server") as response:
            notices = json.load(response)["notices"]
        assert "warning" in [
            n["kind"] for n in notices if n["id"].startswith("runtime-removed-")
        ]
        # It still stops on its own and takes its copy of the code with
        # it: the halt once needed an OTP module only the copy still had,
        # after the copy was already deleted.
        assert (app.home / "code-cache").is_dir()
        assert app.daemon._stop(timeout=10), "the daemon never halted"
        assert not (app.home / "code-cache").exists()
