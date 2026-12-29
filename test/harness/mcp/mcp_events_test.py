"""The `mcp.events` binding: reserved mint name, host mapping, defaults, filters;
and how `mcp.search` and `mcp.describe` merge the `mcp` and `editor_mcp` routes.

`mcp.events` reads the daemon's `mcp_events` routes and never polls itself:
`list`, `subscribe`, `unsubscribe`, and `subscriptions` each map to one route
with the documented arguments, which the daemon validates. A defect sends the
wrong route or argument, defaults `arguments` to something other than an empty
object, lets the host's failure escape as something other than McpError, or
lets a configured server named `events` (or `search`) shadow the binding when
the boot catalogue is minted. A stub host reaches all of it; the daemon's own
validation of `max_age_ms`, the event contract, and the poll loops belong to
the in-process events_wire_test and events_manager_test under
apps/albedo/test/albedo/assembly/composition/mcp/ and the
ledger's model tests
(apps/albedo/test/albedo/assembly/composition/mcp/ledger/mcp_events_ledger_test.gleam).

Filters reach the daemon the same way: `set_filter` and `clear_filter` map to
their routes and install or drop the callable only once the daemon has
answered, and the kernel's `mcp_event_batch` handler runs the installed filter
over a batch and answers `decide` or `filter_lost`. A defect installs a filter
the daemon never saved, decides a batch twice, or notifies the agent about
occurrences a filter rejected.
"""

import asyncio
import contextlib
import sys
from collections.abc import Awaitable, Callable, Generator
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, cast, override

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

import hypothesis_profiles
import subproc
from albedo_api import HostError, PythonApi, saved_source, scoped_host
from albedo_plugins import mcp as binding
from albedo_plugins import mcp_schema
from albedo_protocol import Event

PYTHON = Path(__file__).resolve().parents[3] / "python"


EDITOR_SUBSCRIPTION_ROUTES = (
    "editor_mcp_events",
    "editor_mcp_channels",
    "editor_mcp_resources",
)


@dataclass
class Stub:
    """The daemon's routes, answering `answers` and keeping every call. A
    route in `refusing` fails with that code, and one under `absent` as a
    session without its extension does; by default the session has no
    editor's subscription routes."""

    answers: dict[str, object] = field(default_factory=dict)
    failing: str | None = None
    refusing: dict[str, str] = field(default_factory=dict)
    absent: tuple[str, ...] = EDITOR_SUBSCRIPTION_ROUTES
    calls: list[tuple[str, dict[str, object]]] = field(default_factory=list)

    async def __call__(self, route: str, args: dict[str, object]) -> object:
        self.calls.append((route, args))
        if route == self.failing or route.split(".", 1)[0] in self.absent:
            raise HostError("unavailable", f"{route} is unavailable")
        if route in self.refusing:
            raise HostError(self.refusing[route], f"{route} refused")
        return self.answers.get(route, {})


@dataclass
class Api:
    """What `setup(api)` reads."""

    host: Stub
    HostError: type[Exception] = HostError
    on_event: Callable[[str, Callable[[Event], Awaitable[None]]], None] | (None) = (
        lambda *_: None
    )
    owns_resources: Callable[[Callable[[], bool]], None] = lambda *_: None
    host_now: Callable[[str, dict[str, object]], object] | None = None
    cleanups: list[Callable[[], object]] = field(default_factory=list)

    namespace: dict[str, object] = field(default_factory=dict)

    @staticmethod
    async def bounded[T](call: Callable[[], Awaitable[T]], seconds: float) -> T:
        return await asyncio.wait_for(call(), seconds)

    def __post_init__(self) -> None:
        if self.host_now is None:
            self.host_now = lambda route, args: binding._finished(
                self.host(route, args)
            )

    def on_shutdown(self, cleanup: Callable[[], object]) -> None:
        self.cleanups.append(cleanup)


def api(stub: Stub) -> PythonApi:
    return cast("PythonApi", Api(stub))


def page(operations: list[Any]) -> dict[str, object]:
    """A last `mcp.list` page holding `operations`."""
    return {"operations": operations, "next": None}


SUBSCRIPTION = {
    "id": "sub-1",
    "server": "docs",
    "name": "documents/changed",
    "delivery": "poll",
    "arguments": {"folder": "specs"},
    "cursor": "c-1",
    "max_age_ms": 5000,
    "next_at": 1700000000000,
    "status": "active",
    "detail": None,
    "truncated": False,
}


@contextlib.contextmanager
def plugin_state(*, host: bool = False) -> Generator[Stub]:
    """A stub daemon, with no filter installed or batch in flight before or
    after; with ``host``, the one the batch handler answers."""
    binding._FILTERS.clear()
    binding._INFLIGHT.clear()
    stub = Stub()
    if host:
        run(binding.setup(api(stub)))
    try:
        yield stub
    finally:
        binding._FILTERS.clear()
        binding._INFLIGHT.clear()


def run(call: Any) -> Any:
    return asyncio.run(call)


def test_list_asks_the_daemon_for_one_server() -> None:
    stub = Stub()
    events = binding.Mcp(stub, HostError).events
    found = [
        {
            "name": "documents/changed",
            "description": "a document changed",
            "delivery": ["poll"],
            "inputSchema": {"type": "object", "properties": {"folder": {}}},
            "payloadSchema": {"type": "object"},
        }
    ]
    stub.answers["mcp_events.list"] = found
    listed = run(events.list("docs"))
    assert stub.calls == [("mcp_events.list", {"server": "docs"})]
    assert [event.name for event in listed] == ["documents/changed"]
    # Nested objects are records too, so a cell reads `event.inputSchema.type`.
    assert listed[0].inputSchema.type == "object"


def test_subscribe_fills_in_the_documented_defaults() -> None:
    stub = Stub()
    events = binding.Mcp(stub, HostError).events
    stub.answers["mcp_events.subscribe"] = SUBSCRIPTION
    subscription = run(events.subscribe("docs", "documents/changed"))
    assert stub.calls == [
        (
            "mcp_events.subscribe",
            {
                "server": "docs",
                "name": "documents/changed",
                "arguments": {},
                "max_age_ms": None,
            },
        )
    ]
    assert subscription.id == "sub-1"
    assert subscription.arguments.folder == "specs"
    assert not subscription.truncated


def test_subscribe_forwards_arguments_and_max_age() -> None:
    stub = Stub()
    events = binding.Mcp(stub, HostError).events
    stub.answers["mcp_events.subscribe"] = SUBSCRIPTION
    run(
        events.subscribe(
            "docs",
            "documents/changed",
            {"folder": "specs", "limit": 5},
            max_age_ms=5000,
        )
    )
    _, args = stub.calls[0]
    assert args["arguments"] == {"folder": "specs", "limit": 5}
    assert args["max_age_ms"] == 5000
    # The daemon owns the range rule: an out-of-range age is forwarded.
    run(events.subscribe("docs", "documents/changed", max_age_ms=10**12))
    assert stub.calls[1][1]["max_age_ms"] == 10**12


def test_unsubscribe_subscriptions_and_resume_map_to_their_routes() -> None:
    stub = Stub()
    events = binding.Mcp(stub, HostError).events
    # The signature promises a bool, not whatever the host answered.
    stub.answers["mcp_events.unsubscribe"] = 1
    stub.answers["mcp_events.subscriptions"] = [SUBSCRIPTION]
    stub.answers["mcp_events.resume"] = SUBSCRIPTION
    assert run(events.unsubscribe("sub-1")) is True
    listed = run(events.subscriptions())
    resumed = run(events.resume("sub-1"))
    # A session without the editor's routes is asked on them and skips them.
    assert stub.calls == [
        ("mcp_events.unsubscribe", {"id": "sub-1"}),
        ("editor_mcp_events.unsubscribe", {"id": "sub-1"}),
        ("mcp_events.subscriptions", {}),
        ("editor_mcp_events.subscriptions", {}),
        ("mcp_events.resume", {"id": "sub-1"}),
    ]
    assert resumed.status == "active"
    assert [sub.status for sub in listed] == ["active"]


def test_a_server_the_configured_route_does_not_know_is_asked_of_the_editors() -> None:
    stub = Stub(absent=())
    events = binding.Mcp(stub, HostError).events
    stub.refusing["mcp_events.subscribe"] = "not_found"
    stub.answers["editor_mcp_events.subscribe"] = {**SUBSCRIPTION, "origin": "editor"}
    subscription = run(events.subscribe("docs", "documents/changed"))
    assert [route for route, _ in stub.calls] == [
        "mcp_events.subscribe",
        "editor_mcp_events.subscribe",
    ]
    assert subscription.origin == "editor"
    # Any other refusal is the answer: the editor's route is not asked.
    stub.calls.clear()
    stub.refusing["mcp_events.subscribe"] = "failed"
    with pytest.raises(HostError):
        run(events.subscribe("docs", "documents/changed"))
    assert [route for route, _ in stub.calls] == ["mcp_events.subscribe"]


def test_subscriptions_join_both_routes_and_unsubscribe_asks_each() -> None:
    stub = Stub(absent=())
    events = binding.Mcp(stub, HostError).events
    editors = {**SUBSCRIPTION, "id": "sub-2", "origin": "editor"}
    stub.answers["mcp_events.subscriptions"] = [SUBSCRIPTION]
    stub.answers["editor_mcp_events.subscriptions"] = [editors]
    assert [sub.id for sub in run(events.subscriptions())] == ["sub-1", "sub-2"]
    stub.answers["mcp_events.unsubscribe"] = False
    stub.answers["editor_mcp_events.unsubscribe"] = True
    assert run(events.unsubscribe("sub-2")) is True
    # A session without one of the routes lists and removes through the other.
    stub.absent = ("mcp_events",)
    assert [sub.id for sub in run(events.subscriptions())] == ["sub-2"]
    assert run(events.unsubscribe("sub-2")) is True


def test_a_host_failure_arrives_as_mcp_error() -> None:
    stub = Stub()
    events = binding.Mcp(stub, HostError).events
    stub.failing = "mcp_events.list"
    with pytest.raises(HostError) as refused:
        run(events.list("docs"))
    assert refused.value.code == "unavailable"
    # setup() hands the daemon's error type to the binding as McpError.
    stub.answers["mcp.list"] = page([])
    stub.answers["editor_mcp.list"] = page([])
    exports = run(binding.setup(api(stub)))
    assert exports["McpError"] is binding.McpError


def only_specs(event: object) -> bool:
    """A synchronous filter: notify only about the specs folder."""
    data = getattr(event, "data", None)
    return isinstance(data, dict) and data.get("folder") == "specs"


async def only_documents(event: object) -> bool:
    """An asynchronous filter, as one that awaits a tool would be."""
    await asyncio.sleep(0)
    return getattr(event, "name", None) == "documents/changed"


OCCURRENCES: list[dict[str, object]] = [
    {
        "eventId": "e1",
        "name": "documents/changed",
        "timestamp": "2026-01-01T00:00:00Z",
        "data": {"folder": "specs"},
    },
    {
        "eventId": "e2",
        "name": "documents/changed",
        "timestamp": "2026-01-01T00:00:01Z",
        "data": {"folder": "drafts"},
    },
]


def batch(nonce: str = "n-1", events: list[dict[str, object]] | None = None) -> Event:
    """One `mcp_event_batch` event frame, as the daemon posts it."""
    return {
        "type": "event",
        "id": "frame-1",
        "name": "mcp_event_batch",
        "payload": {
            "id": "sub-1",
            "nonce": nonce,
            "server": "docs",
            "name": "documents/changed",
            "cursor": "c-2",
            "nextPollMs": 5000,
            "hasMore": False,
            "truncated": False,
            "events": OCCURRENCES if events is None else events,
        },
    }


# The routes that install and drop a subscription's filter.
def test_set_filter_saves_the_source_and_then_installs_it() -> None:
    with plugin_state() as stub:
        events = binding.Events(stub, HostError)
        stub.answers["mcp_events.set_filter"] = SUBSCRIPTION

        record = run(events.set_filter("sub-1", only_specs))
        [(route, args)] = stub.calls
        assert route == "mcp_events.set_filter"
        assert args["id"] == "sub-1"
        # The source is dedented, so a filter written inside a cell or a test
        # reinstalls from the text the daemon saved.
        assert cast("str", args["source"]).startswith("def only_specs("), args
        assert "return isinstance(data" in cast("str", args["source"])
        assert binding._FILTERS["sub-1"] is only_specs
        assert record.id == "sub-1"


def test_a_nested_or_bound_filter_saves_no_source() -> None:
    with plugin_state():

        def nested(event: object) -> bool:
            return True

        assert saved_source(nested) is None
        assert saved_source(lambda event: True) is None
        assert saved_source(only_specs.__call__) is None


def test_a_filter_python_cannot_quote_saves_no_source() -> None:
    with plugin_state() as stub:
        events = binding.Events(stub, HostError)
        # A builtin has no source: the daemon still filters, and the record it
        # shows has nothing to reinstall from.
        run(events.set_filter("sub-1", cast("Any", len)))
        assert stub.calls[0][1]["source"] is None
        assert binding._FILTERS["sub-1"] is len


def test_a_refused_filter_installs_nothing() -> None:
    with plugin_state() as stub:
        events = binding.Events(stub, HostError)
        stub.failing = "mcp_events.set_filter"
        with pytest.raises(HostError):
            run(events.set_filter("sub-1", only_specs))
        assert binding._FILTERS == {}


def test_a_filter_that_is_not_callable_is_refused_before_the_daemon() -> None:
    with plugin_state() as stub:
        events = binding.Events(stub, HostError)
        not_callable: Any = "specs"
        with pytest.raises(TypeError):
            run(events.set_filter("sub-1", not_callable))
        assert stub.calls == []
        assert binding._FILTERS == {}


def test_clear_filter_drops_it_once_the_daemon_answers() -> None:
    with plugin_state() as stub:
        events = binding.Events(stub, HostError)
        stub.answers["mcp_events.clear_filter"] = SUBSCRIPTION
        binding._FILTERS["sub-1"] = only_specs
        record = run(events.clear_filter("sub-1"))
        assert stub.calls == [("mcp_events.clear_filter", {"id": "sub-1"})]
        assert "sub-1" not in binding._FILTERS
        assert record.status == "active"


def test_a_refused_clear_keeps_the_filter_installed() -> None:
    with plugin_state() as stub:
        events = binding.Events(stub, HostError)
        binding._FILTERS["sub-1"] = only_specs
        stub.failing = "mcp_events.clear_filter"
        with pytest.raises(HostError):
            run(events.clear_filter("sub-1"))
        assert binding._FILTERS["sub-1"] is only_specs


def test_unsubscribe_drops_the_filter_after_the_daemon_answers() -> None:
    with plugin_state() as stub:
        events = binding.Events(stub, HostError)
        binding._FILTERS["sub-1"] = only_specs
        stub.answers["mcp_events.unsubscribe"] = True
        assert run(events.unsubscribe("sub-1"))
        assert "sub-1" not in binding._FILTERS


def test_setup_registers_the_batch_handler_that_setup_gave_a_host() -> None:
    with plugin_state() as stub:
        registered: dict[str, Callable[[Event], Awaitable[None]]] = {}
        stub.answers["mcp.list"] = page([])
        stub.answers["editor_mcp.list"] = page([])
        api = Api(
            stub,
            on_event=lambda name, handler: registered.update({name: handler}),
        )
        run(binding.setup(cast("PythonApi", api)))
        assert registered["mcp_event_batch"] is binding._handle_batch
        # The handler runs the filter against the host setup() was given.
        binding._FILTERS["sub-1"] = only_specs
        run(registered["mcp_event_batch"](batch()))
        assert stub.calls[-1][0] == "mcp_events.decide"


def test_the_plugin_loads_no_filter_code_until_a_filter_is_used() -> None:
    with plugin_state():
        # Every kernel loads the plugin, and few filter: the filter code is
        # memory each of them would otherwise keep.
        probe = (
            "import sys; sys.path.insert(0, sys.argv[1]); import albedo_api; "
            "import albedo_plugins.mcp; "
            "print('albedo_plugins.mcp_filters' in sys.modules)"
        )
        result = subproc.run(
            [sys.executable, "-c", probe, str(PYTHON)],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        assert result.stdout.strip() == "False", result.stderr


def test_an_installed_filter_keeps_the_kernel_from_idling_out() -> None:
    with plugin_state() as stub:
        # A filter lives only in this kernel, so the kernel must not be
        # released as idle while one is installed.
        owners: list[Callable[[], bool]] = []
        stub.answers["mcp.list"] = page([])
        stub.answers["editor_mcp.list"] = page([])
        api = Api(stub, owns_resources=owners.append)
        run(binding.setup(cast("PythonApi", api)))
        [owns] = owners
        binding._FILTERS.clear()
        assert not owns()
        binding._FILTERS["sub-1"] = only_specs
        try:
            assert owns()
        finally:
            binding._FILTERS.clear()


# The kernel's side of one `mcp_event_batch`: decide, or report it lost.
def decided(stub: Stub) -> dict[str, object]:
    [(route, args)] = stub.calls
    assert route == "mcp_events.decide"
    return args


def test_a_synchronous_filter_keeps_only_what_it_accepts() -> None:
    with plugin_state(host=True) as stub:
        binding._FILTERS["sub-1"] = only_specs
        run(binding._handle_batch(batch()))
        assert decided(stub) == {"id": "sub-1", "nonce": "n-1", "keep": ["e1"]}


def test_an_async_filter_is_awaited() -> None:
    with plugin_state(host=True) as stub:
        binding._FILTERS["sub-1"] = only_documents
        run(binding._handle_batch(batch()))
        assert decided(stub)["keep"] == ["e1", "e2"]


def test_a_batch_from_an_editors_server_answers_on_the_editors_route() -> None:
    with plugin_state(host=True) as stub:
        stub.absent = ()
        frame = batch()
        payload = frame["payload"]
        payload["origin"] = "editor"
        binding._FILTERS["sub-1"] = only_specs
        run(binding._handle_batch(frame))
        assert stub.calls == [
            (
                "editor_mcp_events.decide",
                {"id": "sub-1", "nonce": "n-1", "keep": ["e1"]},
            )
        ]
        binding._FILTERS.clear()
        stub.calls.clear()
        run(binding._handle_batch({**frame, "payload": {**payload, "nonce": "n-2"}}))
        assert [route for route, _ in stub.calls] == [
            "editor_mcp_events.subscriptions",
            "editor_mcp_events.filter_lost",
        ]


def test_a_batch_without_its_filter_is_reported_lost() -> None:
    with plugin_state(host=True) as stub:
        # What a kernel restart leaves: the daemon keeps polling a subscription
        # whose filter is gone, so it has to pause it and tell the agent.
        run(binding._handle_batch(batch()))
        [(lookup, _), (route, args)] = stub.calls
        assert lookup == "mcp_events.subscriptions"
        assert route == "mcp_events.filter_lost"
        assert args["id"] == "sub-1"
        assert "restart" in cast("str", args["reason"])
        assert not binding._INFLIGHT


def test_a_failing_filter_is_reported_lost() -> None:
    with plugin_state(host=True) as stub:

        def broken(event: object) -> bool:
            raise ValueError("no route matches /specs")

        binding._FILTERS["sub-1"] = broken
        run(binding._handle_batch(batch()))
        [(route, args)] = stub.calls
        assert route == "mcp_events.filter_lost"
        assert args["reason"] == "filter failed: no route matches /specs"
        assert "sub-1" not in binding._FILTERS
        # The batch is no longer in flight, so a later poll can decide.
        assert not binding._INFLIGHT


def test_a_non_boolean_filter_result_is_reported_lost() -> None:
    with plugin_state(host=True) as stub:
        binding._FILTERS["sub-1"] = lambda event: 1
        run(binding._handle_batch(batch()))
        [(route, args)] = stub.calls
        assert route == "mcp_events.filter_lost"
        assert "int" in cast("str", args["reason"])
        assert "sub-1" not in binding._FILTERS


def test_a_filter_slower_than_the_deadline_is_reported_lost() -> None:
    with plugin_state(host=True) as stub:

        async def stuck(event: object) -> bool:
            await asyncio.Event().wait()
            return True

        binding._FILTERS["sub-1"] = stuck
        original = binding.FILTER_TIMEOUT_S
        binding.FILTER_TIMEOUT_S = 0.01
        try:
            run(binding._handle_batch(batch()))
        finally:
            binding.FILTER_TIMEOUT_S = original
        [(route, args)] = stub.calls
        assert route == "mcp_events.filter_lost"
        assert args["reason"] == "filter failed: TimeoutError"
        assert not binding._INFLIGHT


def test_a_resent_batch_is_decided_once() -> None:
    with plugin_state(host=True) as stub:
        # The daemon resends a batch it has not been answered for. Running the
        # filter twice would notify the agent twice about one occurrence.
        started, release = asyncio.Event(), asyncio.Event()
        runs: list[object] = []

        async def slow(event: object) -> bool:
            runs.append(getattr(event, "eventId", ""))
            started.set()
            await release.wait()
            return True

        binding._FILTERS["sub-1"] = slow

        async def scenario() -> None:
            first = asyncio.get_running_loop().create_task(
                binding._handle_batch(batch())
            )
            await started.wait()
            release.set()
            await binding._handle_batch(batch())  # the resend, still in flight
            await first

        run(scenario())
        assert runs == ["e1", "e2"]
        assert [route for route, _ in stub.calls] == ["mcp_events.decide"]


CATALOGUE = [
    {
        "name": "events/list",
        "server": "events",
        "kind": "tool",
        "tool": "list_documents",
        "description": "list documents",
        "parameters": {"type": "object", "properties": {}},
    },
    {
        "name": "events/search",
        "server": "events",
        "kind": "tool",
        "tool": "search",
        "description": "search documents",
        "parameters": {"type": "object", "properties": {}},
    },
    {
        "name": "search/find",
        "server": "search",
        "kind": "tool",
        "tool": "find",
        "description": "find in the catalogue",
        "parameters": {"type": "object", "properties": {}},
    },
    {
        "name": "docs/get",
        "server": "docs",
        "kind": "tool",
        "tool": "get",
        "description": "read a document",
        "parameters": {"type": "object", "properties": {"id": {}}},
    },
    {
        "name": "docs/name",
        "server": "docs",
        "kind": "tool",
        "tool": "name",
        "description": "a tool whose identifier is the Server's own",
        "parameters": {},
    },
]


def test_a_server_or_tool_named_like_a_binding_is_not_minted() -> None:
    stub = Stub({"mcp.list": page(CATALOGUE), "editor_mcp.list": page([])})
    exports = run(binding.setup(api(stub)))
    mcp = exports["mcp"]
    assert isinstance(mcp.events, binding.Events)
    # `events` and `search` are the binding's own names.
    assert not isinstance(mcp.events, binding.Server)
    assert not isinstance(mcp.search, binding.Server)
    # A mintable server keeps its other tools.
    assert isinstance(mcp.docs, binding.Server)
    assert mcp.docs.get.__name__ == "get"
    # A tool named like the Server attribute `name` stays un-minted, so
    # the server's own name is still there.
    assert mcp.docs.name == "docs"
    assert not callable(mcp.docs.name)
    # Everything stays reachable through the catalogue and call().
    assert "events/list" in [row.name for row in run(mcp.tools())]
    assert exports["McpError"] is binding.McpError


def booted(stub: Stub) -> tuple[Any, list[tuple[str, object]]]:
    """The binding over `stub`, whose editor has no servers, and the server
    each blocking listing asked for."""
    stub.absent = (*stub.absent, "editor_mcp")
    looked: list[tuple[str, object]] = []

    def host_now(route: str, args: dict[str, object]) -> object:
        if route == "mcp.list":
            looked.append((route, args["server"]))
        return asyncio.run(stub(route, args))

    exports = run(binding.setup(cast("PythonApi", Api(stub, host_now=host_now))))
    return exports["mcp"], looked


def test_a_name_added_after_boot_is_minted_when_first_used() -> None:
    # A reload rebinds a running kernel's routes without booting it, so a
    # binding that minted only at boot would lack the new names (#437).
    with plugin_state() as stub:
        stub.answers["mcp.list"] = page([found("docs", "get", 0)])
        mcp, looked = booted(stub)
        assert stub.calls == []
        docs = mcp.docs
        assert looked == [("mcp.list", None)]
        looked.clear()
        kept = docs.get
        assert not hasattr(mcp, "_private")
        assert not hasattr(docs, "_private")
        # A keyword cannot be minted, so a string probe asks nothing.
        assert not hasattr(docs, "class")
        assert looked == []

        stub.answers["mcp.list"] = page(
            [found("docs", "put", 0), found("late", "echo", 0), found("other", "x", 0)]
        )
        # A server's own miss asks only that server.
        assert docs.put.__qualname__ == "mcp.docs.put"
        assert mcp.late.echo.__qualname__ == "mcp.late.echo"
        assert looked == [("mcp.list", "docs"), ("mcp.list", None)]
        # Names that exist ask nothing, and what was not asked for is not kept.
        assert mcp.late.echo is mcp.late.echo
        assert docs.get is kept
        assert len(looked) == 2
        assert "other" not in vars(mcp)
        with pytest.raises(AttributeError, match="no MCP server 'absent'"):
            _ = mcp.absent
        with pytest.raises(AttributeError, match="'docs' has no operation 'absent'"):
            _ = docs.absent


def test_a_handle_never_calls_another_server_with_its_identifier() -> None:
    # `doc-site` and `doc_site` are both legal names with one identifier.
    with plugin_state() as stub:
        stub.answers["mcp.list"] = page([found("doc-site", "read", 0)])
        mcp, _ = booted(stub)
        site = mcp.doc_site

        class Filtered(Stub):
            """Answers one server's listing with that server's operations."""

            @override
            async def __call__(self, route: str, args: dict[str, object]) -> object:
                listed = [found("doc-site", "read", 0), found("doc_site", "write", 0)]
                asked = args.get("server")
                return page([i for i in listed if asked in {None, i["server"]}])

        filtered = Filtered()
        binding._STATE.host_now = lambda route, args: asyncio.run(filtered(route, args))
        assert not hasattr(site, "write")
        assert not hasattr(mcp.doc_site, "write")

    # Servers that share an identifier from the start stay apart too.
    both = page([found("doc-site", "read", 0), found("doc_site", "write", 0)])
    stub = Stub({"mcp.list": both, "editor_mcp.list": page([])})
    site = run(binding.setup(api(stub)))["mcp"].doc_site
    assert site.name == "doc-site"
    assert "write" not in vars(site)


def test_a_silent_daemon_makes_a_missing_name_an_attribute_error() -> None:
    # hasattr and getattr with a default probe values the model binds, and
    # only expect AttributeError.
    with plugin_state() as stub:
        stub.answers["mcp.list"] = page([found("docs", "get", 0)])
        mcp, _ = booted(stub)
        docs = mcp.docs
        stub.refusing["mcp.list"] = "timeout"
        assert getattr(docs, "nbytes", None) is None
        with pytest.raises(AttributeError, match="did not answer: mcp.list refused"):
            _ = mcp.late


def test_minting_keeps_the_events_binding_usable() -> None:
    stub = Stub({"mcp.list": page(CATALOGUE), "editor_mcp.list": page([])})
    stub.answers["mcp_events.subscriptions"] = []
    mcp = run(binding.setup(api(stub)))["mcp"]
    assert run(mcp.events.subscriptions()) == []


def found(server: str, tool: str, score: int) -> dict[str, object]:
    return {
        "name": f"mcp_{server}_{tool}",
        "server": server,
        "kind": "tool",
        "tool": tool,
        "description": f"{tool} things",
        "score": score,
    }


def test_search_merges_both_sources_by_score_then_name() -> None:
    # Each source ranks its own servers; the binding merges them. A merge
    # that kept source order, ignored the score, or skipped the limit
    # would answer differently.
    stub = Stub(
        {
            "mcp.search": [found("b", "x", 3), found("a", "y", 1)],
            "editor_mcp.search": [found("a", "z", 3)],
        }
    )
    mcp = binding.Mcp(stub, HostError)
    results = run(mcp.search("things", server="a", limit=2))
    assert [row.name for row in results] == ["a/z", "b/x"]
    assert results[0].description == "z things"
    assert stub.calls[0] == (
        "mcp.search",
        {"query": "things", "server": "a", "limit": 2},
    )
    run(mcp.search("things", limit=500))
    assert stub.calls[-1][1]["limit"] == binding.SEARCH_LIMIT


def test_tools_reads_every_page_passing_each_cursor_back() -> None:
    # A binding that stopped at the first page, or sent a cursor other than
    # the one the daemon gave, would list fewer operations.
    later = {"server": "b", "offset": 1}
    pages = {
        None: {"operations": [found("a", "x", 0)], "next": later},
        "b": {"operations": [found("b", "y", 0)], "next": None},
    }

    class Paged(Stub):
        @override
        async def __call__(self, route: str, args: dict[str, object]) -> object:
            self.calls.append((route, args))
            if route == "editor_mcp.list":
                return page([])
            cursor = cast("dict[str, object] | None", args["cursor"])
            return pages[None if cursor is None else cast("str", cursor["server"])]

    stub = Paged()
    listed = run(binding.Mcp(stub, HostError).tools())
    assert [row.tool for row in listed] == ["x", "y"]
    assert [args["cursor"] for route, args in stub.calls if route == "mcp.list"] == [
        None,
        later,
    ]


def test_a_listing_the_catalogue_changed_under_starts_over() -> None:
    # A binding that kept the first page after `changed`, or gave up, would
    # list a mix of two catalogues or nothing.
    stale = {"server": "a", "offset": 1, "generation": 1}
    answers: list[object] = [
        {"operations": [found("a", "x", 0)], "next": stale},
        CHANGED,
        {"operations": [found("a", "w", 0), found("a", "x", 0)], "next": None},
    ]

    class Changing(Stub):
        @override
        async def __call__(self, route: str, args: dict[str, object]) -> object:
            self.calls.append((route, args))
            if route == "editor_mcp.list":
                return page([])
            answer = answers.pop(0)
            if isinstance(answer, HostError):
                raise answer
            return answer

    stub = Changing()
    listed = run(binding.Mcp(stub, HostError).tools())
    assert [row.tool for row in listed] == ["w", "x"]
    assert [args["cursor"] for route, args in stub.calls if route == "mcp.list"] == [
        None,
        stale,
        None,
    ]


def test_minting_skips_a_catalogue_that_keeps_changing() -> None:
    # Attribute lookup stops after the catalogue retry budget.
    class Churning(Stub):
        @override
        async def __call__(self, route: str, args: dict[str, object]) -> object:
            self.calls.append((route, args))
            if route == "mcp.list":
                raise CHANGED
            return page([])

    stub = Churning()
    exports = run(binding.setup(api(stub)))
    assert not hasattr(exports["mcp"], "missing")
    assert [route for route, _ in stub.calls].count("mcp.list") == (
        binding.LIST_ATTEMPTS
    )


def test_tool_metadata_reaches_python_as_the_daemon_sends_it() -> None:
    # The routes carry a tool's title, annotations and outputSchema (their
    # JSON is tested in the mcp package); a binding that dropped or renamed
    # them, changed a call's structuredContent, or did not check it against
    # the outputSchema the call route answers would answer otherwise.
    hints = {"readOnlyHint": True, "openWorldHint": False}
    schema = {"type": "array", "items": {"type": "string"}}
    listed = {**found("fake", "echo", 2), "title": "Echo it", "annotations": hints}
    stub = Stub(
        {
            "mcp.list": page([listed]),
            "editor_mcp.list": page([]),
            "mcp.search": [listed],
            "editor_mcp.search": [],
            "mcp.describe": {
                **listed,
                "parameters": {"type": "object"},
                "outputSchema": schema,
            },
            "mcp.call": {
                "result": {"content": [], "structuredContent": ["a", "b"]},
                "outputSchema": schema,
            },
        }
    )
    mcp = binding.Mcp(stub, HostError)
    described = run(mcp.describe("fake/echo"))
    assert [described.title, described.annotations, described.outputSchema] == [
        "Echo it",
        hints,
        schema,
    ]
    row = run(mcp.tools(server="fake"))[0]
    assert [row.title, row.annotations] == ["Echo it", hints]
    hit = run(mcp.search("echo it", server="fake"))[0]
    assert [hit.title, hit.annotations.readOnlyHint] == ["Echo it", True]

    async def calls() -> tuple[Any, Any]:
        # One loop for both, so they share one checker process.
        mcp_schema._HELPER = mcp_schema.Helper()
        try:
            matching = await mcp.call("fake/echo", message="hi")
            stub.answers["mcp.call"] = {
                "result": {"content": [], "structuredContent": [1]},
                "outputSchema": schema,
            }
            return matching, await mcp.call("fake/echo", message="hi")
        finally:
            process = mcp_schema._HELPER.process
            mcp_schema._HELPER.discard()
            if process is not None:
                await process.wait()

    matching, wrong = run(calls())
    assert matching.structuredContent == ["a", "b"]
    assert [matching.structuredContentValid, wrong.structuredContentValid] == [
        True,
        False,
    ]


NOT_FOUND = HostError("not_found", "unknown MCP operation; mcp.tools() lists them")
CHANGED = HostError(
    "changed",
    "the MCP catalogue changed while it was listed; list it again from the start",
)
ABSENT = HostError("unavailable", "extension capability unavailable")
SILENT = HostError(
    "timeout",
    "MCP server 'uber' did not answer; its operations could not be looked up. "
    "Try again.",
)


class Routes(Stub):
    """Routes that fail as `failures` says, and otherwise answer the name
    they were asked for."""

    def __init__(self, failures: dict[str, HostError]) -> None:
        super().__init__()
        self.failures = failures

    @override
    async def __call__(self, route: str, args: dict[str, object]) -> object:
        self.calls.append((route, args))
        if route in self.failures:
            raise self.failures[route]
        return {"name": args.get("name"), "parameters": {"type": "object"}}


def test_describe_asks_the_next_source_for_a_name_one_does_not_know() -> None:
    stub = Routes({"mcp.describe": NOT_FOUND})
    described = run(binding.Mcp(stub, HostError).describe("editor/echo"))
    assert described.parameters == {"type": "object"}
    assert [route for route, _ in stub.calls] == [
        "mcp.describe",
        "editor_mcp.describe",
    ]


# A server whose connector did not answer is a timeout, never an unknown
# operation and never an empty listing, while a source the session lacks is
# still skipped.


def scoped_mcp(failures: dict[str, HostError]) -> binding.Mcp:
    return binding.Mcp(
        scoped_host(Routes(failures), binding.McpError), binding.McpError
    )


@pytest.mark.parametrize("method", ["describe", "call"])
def test_a_silent_server_outranks_a_name_no_source_knows(method: str) -> None:
    mcp = scoped_mcp({f"mcp.{method}": SILENT, f"editor_mcp.{method}": NOT_FOUND})
    call = mcp.describe("uber/tool") if method == "describe" else mcp.call("uber/tool")
    with pytest.raises(binding.McpError, match="'uber' did not answer") as raised:
        run(call)
    assert raised.value.code == "timeout"


def test_a_name_no_present_source_knows_is_unknown() -> None:
    mcp = scoped_mcp({"mcp.describe": NOT_FOUND, "editor_mcp.describe": ABSENT})
    with pytest.raises(LookupError):
        run(mcp.describe("uber/missing"))


def test_listing_a_silent_server_raises_and_an_absent_source_is_skipped() -> None:
    mcp = scoped_mcp({"mcp.list": SILENT, "editor_mcp.list": ABSENT})
    with pytest.raises(binding.McpError):
        run(mcp.tools(server="uber"))
    listed = scoped_mcp({"editor_mcp.list": ABSENT, "mcp.list": ABSENT})
    assert run(listed.tools()) == []


WORD = st.text(alphabet="abcXYZ_-/ ", min_size=1, max_size=12)
VALUE = st.recursive(
    st.none() | st.booleans() | st.integers() | st.text(max_size=8),
    lambda inner: (
        st.lists(inner, max_size=3) | st.dictionaries(WORD, inner, max_size=3)
    ),
    max_leaves=5,
)


@settings(max_examples=hypothesis_profiles.cases(100))
@given(
    WORD.filter(str.strip),
    WORD.filter(str.strip),
    st.dictionaries(WORD, VALUE, max_size=4),
    st.none() | st.integers(),
)
def test_subscribe_forwards_exactly_what_it_was_given(
    server: str,
    name: str,
    arguments: dict[str, Any],
    max_age: int | None,
) -> None:
    stub = Stub({"mcp_events.subscribe": {"id": "sub-1"}})
    events = binding.Events(stub, HostError)
    run(events.subscribe(server, name, arguments, max_age_ms=max_age))
    assert stub.calls == [
        (
            "mcp_events.subscribe",
            {
                "server": server,
                "name": name,
                "arguments": arguments,
                "max_age_ms": max_age,
            },
        )
    ]


@settings(max_examples=hypothesis_profiles.cases(100))
@given(
    st.lists(
        st.fixed_dictionaries(
            {"name": WORD, "server": WORD, "kind": st.just("tool"), "tool": WORD}
        ),
        max_size=8,
    )
)
def test_no_minted_name_shadows_a_binding_member(items: list[dict[str, Any]]) -> None:
    catalogue = [
        {**item, "description": "", "parameters": {"type": "object"}} for item in items
    ]
    stub = Stub({"mcp.list": page(catalogue), "editor_mcp.list": page([])})
    reserved = set(dir(binding.Mcp)) | set(vars(binding.Mcp))
    exports = run(binding.setup(api(stub)))
    mcp = exports["mcp"]
    assert isinstance(mcp.events, binding.Events)
    minted = set(vars(mcp)) - {"_host", "events"}
    assert minted & reserved == set()
