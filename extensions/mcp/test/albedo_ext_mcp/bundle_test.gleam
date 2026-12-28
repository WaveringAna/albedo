//// What the routes answer when a server's connector does not: a timeout,
//// not an unknown operation, so a model told to try again does not
//// conclude the tool is gone. An unadopted connector
//// queues every lookup, so it stands in for one that never answers. And how
//// a listing larger than the kernel's 8 MiB frame is paged across the
//// connectors that hold it.
////
//// Defects: a silent connector reported as an unknown operation by
//// describe or call, or as an empty result when its server alone is listed
//// or searched; a lookup across every server that fails because one is
//// silent; a name on a server the session lacks reported as a timeout; a
//// listing answered in one reply the kernel would refuse; a cursor that
//// skips or repeats operations where one server's ends; a reply whose
//// wrapper and cursor take it past its bound, or that adds the next
//// server's entry to a page another server filled; a cursor that, after a
//// refresh inserted or removed an operation before it, repeats or skips one;
//// a removed tool still called; or a huge query split into words whole,
//// past the lookup deadline.

import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/client
import albedo_ext_mcp/host/bundle
import albedo_ext_mcp/servers/connection
import albedo_ext_mcp/servers/endpoint
import albedo_ext_mcp/servers/preparation
import albedo_ext_mcp/servers/watcher
import albedo_ports
import albedo_ports/subprocess
import albedo_property
import albedo_property/poll
import albedo_sdk/extension
import albedo_sdk/worker
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import qcheck

fn timed_out(answer: Result(a, #(String, String))) -> Bool {
  case answer {
    Error(#("timeout", message)) -> string.contains(message, "'uber'")
    _ -> False
  }
}

fn empty(answer: Result(json.Json, #(String, String))) -> Bool {
  result.map(answer, json.to_string) == Ok("[]")
}

fn empty_page(answer: Result(json.Json, #(String, String))) -> Bool {
  result.map(answer, json.to_string) == Ok("{\"operations\":[],\"next\":null}")
}

/// Each check in its own process, so the lookups wait out the connector's
/// deadline together.
fn all_hold(checks: List(#(String, fn() -> Bool))) -> List(String) {
  let results = process.new_subject()
  list.each(checks, fn(check) {
    process.spawn(fn() { process.send(results, #(check.0, check.1())) })
  })
  list.filter_map(checks, fn(_) {
    let assert Ok(#(name, held)) = process.receive(results, 15_000)
    case held {
      True -> Error(Nil)
      False -> Ok(name)
    }
  })
}

pub fn a_silent_connector_times_out_rather_than_being_unknown_test() -> Nil {
  let owner = extension.preparation_owner(process.self())
  let assert Ok(config) =
    json.parse("{\"type\":\"stdio\",\"command\":\"true\"}", decode.dynamic)
  let assert Ok(watching) = watcher.start(owner, [], 30_000)
  let found = #([], catalogue.Summary("", [], [], [], []))
  let assert Ok(link) =
    connection.start(
      "uber",
      config,
      config,
      found,
      0,
      preparation.Check(found, "fingerprint", fn(_, _, _) { Nil }),
      watching,
      owner,
      None,
      endpoint.seams(),
    )
  let served = bundle.with_links([link])
  let failed =
    all_hold([
      #("describe server/tool", fn() {
        timed_out(bundle.describe(served, "uber/tool"))
      }),
      #("describe advertised", fn() {
        timed_out(bundle.describe(
          served,
          catalogue.advertised("uber", "tool", catalogue.Tool),
        ))
      }),
      #("call", fn() {
        timed_out(
          bundle.call(served, "uber/tool", dict.new(), "", fn(_) { Nil }),
        )
      }),
      #("search one server", fn() {
        timed_out(bundle.search(served, "tool", Some("uber"), 10))
      }),
      #("list one server", fn() {
        timed_out(bundle.definitions(served, False, Some("uber"), None))
      }),
      #("search every server", fn() {
        empty(bundle.search(served, "tool", None, 10))
      }),
      #("list every server", fn() {
        empty_page(bundle.definitions(served, False, None, None))
      }),
      #("another server", fn() {
        bundle.describe(served, "other/tool")
        == Error(#(
          "not_found",
          "MCP server other is not available in this session",
        ))
      }),
    ])
  worker.close_all(
    [connection.handle(link), watcher.handle(watching)],
    endpoint.close_ms,
  )
  assert failed == []
}

fn tools(server: String, count: Int) -> List(catalogue.Operation) {
  let own = string.repeat("x", 4000)
  int.range(count, 0, [], fn(found, n) {
    let raw = "tool" <> int.to_string(n)
    [
      catalogue.Operation(
        catalogue.advertised(server, raw, catalogue.Tool),
        server,
        catalogue.Tool,
        raw,
        5000,
        own,
        dynamic.properties([]),
        [],
        None,
        catalogue.no_annotations,
        None,
      ),
      ..found
    ]
  })
}

/// A connector adopted by this process, serving `operations`.
fn serving(
  name: String,
  operations: List(catalogue.Operation),
  watching: watcher.Watcher,
) -> connection.Link {
  let owner = extension.preparation_owner(process.self())
  let assert Ok(config) =
    json.parse("{\"type\":\"stdio\",\"command\":\"true\"}", decode.dynamic)
  let found = #(operations, catalogue.Summary("", [], [], [], []))
  let assert Ok(link) =
    connection.start(
      name,
      config,
      config,
      found,
      list.length(operations),
      preparation.Check(found, "fingerprint", fn(_, _, _) { Nil }),
      watching,
      owner,
      None,
      endpoint.seams(),
    )
  let assert Ok(Nil) = worker.adopt_handle(connection.handle(link))
  link
}

type Page {
  Page(names: List(String), next: Option(bundle.Cursor), bytes: Int)
}

fn read_page(
  served: bundle.Servers,
  cursor: Option(bundle.Cursor),
  bytes: Int,
) -> Page {
  let assert Ok(reply) =
    bundle.definitions_within(served, False, None, cursor, bytes)
  let text = json.to_string(reply)
  let decoder = {
    use names <- decode.field(
      "operations",
      decode.list(decode.at(["name"], decode.string)),
    )
    use next <- decode.field(
      "next",
      decode.optional({
        use server <- decode.field("server", decode.string)
        use offset <- decode.field("offset", decode.int)
        use generation <- decode.field("generation", decode.int)
        decode.success(bundle.Cursor(server, offset, generation))
      }),
    )
    decode.success(#(names, next))
  }
  let assert Ok(#(names, next)) = json.parse(text, decoder)
  Page(names, next, string.code_unit_size(text))
}

fn read_all(
  served: bundle.Servers,
  cursor: Option(bundle.Cursor),
  pages: List(Page),
  bytes: Int,
) -> List(Page) {
  let page = read_page(served, cursor, bytes)
  case page.next {
    None -> list.reverse([page, ..pages])
    next -> read_all(served, next, [page, ..pages], bytes)
  }
}

/// The kernel refuses a frame over 8 MiB (`albedo_link.MAX_FRAME`).
const kernel_frame = 8_388_608

pub fn a_listing_past_the_kernel_frame_is_paged_across_servers_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let owner = extension.preparation_owner(process.self())
  let assert Ok(watching) = watcher.start(owner, [], 30_000)
  let alpha = tools("alpha", 1100)
  let beta = tools("beta", 1100)
  let links = [
    serving("alpha", alpha, watching),
    serving("beta", beta, watching),
  ]
  let pages = read_all(bundle.with_links(links), None, [], catalogue.page_bytes)
  worker.close_all(
    [watcher.handle(watching), ..list.map(links, connection.handle)],
    endpoint.close_ms,
  )
  let whole =
    list.map(list.append(alpha, beta), catalogue.definition(_, False))
    |> json.preprocessed_array
    |> json.to_string
  // One reply would not cross the frame; every page does.
  assert string.code_unit_size(whole) > kernel_frame
  assert list.length(pages) > 1
  list.each(pages, fn(page) {
    assert page.bytes <= catalogue.page_bytes
  })
  assert list.flat_map(pages, fn(page) { page.names })
    == list.map(list.append(alpha, beta), fn(operation) { operation.advertised })
}

/// Splitting a 32 MiB query into words took 9 s, past the 5 s lookup
/// deadline; a query is cut to 4 KiB first.
pub fn a_huge_query_is_cut_before_the_lookup_deadline_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let owner = extension.preparation_owner(process.self())
  let assert Ok(watching) = watcher.start(owner, [], 30_000)
  let link = serving("big", tools("big", catalogue.server_bound), watching)
  let query =
    "tool9999 " <> string.repeat("lorem ipsum dolor sit amet ", 1_250_000)
  let found = bundle.search(bundle.with_links([link]), query, None, 3)
  worker.close_all(
    [watcher.handle(watching), connection.handle(link)],
    endpoint.close_ms,
  )
  let assert Ok(found) = found
  let assert Ok([first, ..]) =
    json.parse(
      json.to_string(found),
      decode.list(decode.at(["tool"], decode.string)),
    )
  assert first == "tool9999"
}

/// Operations of `server` whose descriptions are `lengths` bytes long.
fn sized(server: String, lengths: List(Int)) -> List(catalogue.Operation) {
  list.index_map(lengths, fn(length, n) {
    let raw = "tool" <> int.to_string(n)
    catalogue.Operation(
      catalogue.advertised(server, raw, catalogue.Tool),
      server,
      catalogue.Tool,
      raw,
      5000,
      string.repeat("d", length),
      dynamic.properties([]),
      [],
      None,
      catalogue.no_annotations,
      None,
    )
  })
}

fn names(operations: List(catalogue.Operation)) -> List(String) {
  list.map(operations, fn(operation) { operation.advertised })
}

/// `check` over connectors for `alpha` and `beta`, closed afterwards.
fn with_two(
  alpha: List(catalogue.Operation),
  beta: List(catalogue.Operation),
  check: fn(bundle.Servers) -> a,
) -> a {
  let owner = extension.preparation_owner(process.self())
  let assert Ok(watching) = watcher.start(owner, [], 30_000)
  let links = [
    serving("alpha", alpha, watching),
    serving("beta", beta, watching),
  ]
  let result = check(bundle.with_links(links))
  worker.close_all(
    [watcher.handle(watching), ..list.map(links, connection.handle)],
    endpoint.close_ms,
  )
  result
}

/// The smallest of `low` to `high` for which `holds`, which stays true
/// above it.
fn smallest(low: Int, high: Int, holds: fn(Int) -> Bool) -> Int {
  case low >= high {
    True -> high
    False -> {
      let middle = { low + high } / 2
      case holds(middle) {
        True -> smallest(low, middle, holds)
        False -> smallest(middle + 1, high, holds)
      }
    }
  }
}

/// Every whole reply, wrapper and cursor included, stays within its bound
/// wherever a server's operations end, and the pages hold every operation
/// once, in order.
pub fn every_reply_stays_within_its_bound_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let lengths =
    qcheck.generic_list(qcheck.bounded_int(0, 300), qcheck.bounded_int(0, 8))
  let cases = {
    use alpha <- qcheck.bind(lengths)
    use beta <- qcheck.bind(lengths)
    use bytes <- qcheck.map(qcheck.bounded_int(600, 2400))
    #(sized("alpha", alpha), sized("beta", beta), bytes)
  }
  use #(alpha, beta, bytes) <- albedo_property.run(40, cases)
  let pages = with_two(alpha, beta, read_all(_, None, [], bytes))
  list.each(pages, fn(page) {
    assert page.bytes <= bytes
  })
  assert list.flat_map(pages, fn(page) { page.names })
    == names(list.append(alpha, beta))
}

/// Where the page after `page` starts: a server and an offset.
fn position(page: Page) -> Option(#(String, Int)) {
  option.map(page.next, fn(cursor) { #(cursor.server, cursor.offset) })
}

/// Where one server's entries fill a page exactly, the next server's first
/// entry starts the next page rather than joining this one.
pub fn a_page_filled_by_one_server_continues_at_the_next_test() -> Nil {
  let alpha = sized("alpha", [120, 75, 33])
  let beta = sized("beta", [10, 10])
  use served <- with_two(alpha, beta)
  let bytes =
    smallest(1, 100_000, fn(bytes) {
      list.length(read_page(served, None, bytes).names) >= 3
    })
  let exact = read_page(served, None, bytes)
  assert exact.names == names(alpha)
  assert position(exact) == Some(#("beta", 0))
  assert exact.bytes <= bytes
  let short = read_page(served, None, bytes - 1)
  assert short.names == names(list.take(alpha, 2))
  assert position(short) == Some(#("alpha", 2))
  assert short.bytes <= bytes - 1
}

/// A 2025-11-25 stdio server that opens and answers a call: the connector's
/// client. Its catalogue comes from the discovery seam.
fn opening_server() -> String {
  [
    "import json, sys",
    "def send(o):",
    "    sys.stdout.write(json.dumps(o) + '\\n')",
    "    sys.stdout.flush()",
    "for line in sys.stdin:",
    "    m = json.loads(line)",
    "    i = m.get('id')",
    "    method = m.get('method')",
    "    if method == 'server/discover':",
    "        send({'jsonrpc': '2.0', 'id': i, 'error': {'code': -32601, 'message': 'Method not found'}})",
    "    elif method == 'initialize':",
    "        send({'jsonrpc': '2.0', 'id': i, 'result': {'protocolVersion': '2025-11-25', 'capabilities': {'tools': {}}, 'serverInfo': {'name': 'fake', 'version': '1'}}})",
    "    elif method == 'tools/call':",
    "        send({'jsonrpc': '2.0', 'id': i, 'result': {'content': [], 'structuredContent': 1}})",
  ]
  |> string.join("\n")
}

/// A connector holding a live client, serving `operations` until the server
/// says its list changed and discovery finds `refreshed`.
fn refreshing(
  operations: List(catalogue.Operation),
  refreshed: List(catalogue.Operation),
  watching: watcher.Watcher,
) -> #(connection.Link, endpoint.Endpoint) {
  let owner = extension.preparation_owner(process.self())
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let assert Ok(opened) =
    client.start(
      client.Stdio(
        python,
        ["-c", opening_server()],
        subprocess.exact_environment([], ["PATH", "HOME", "TMPDIR"]),
      ),
      5000,
      process.self(),
    )
  let assert Ok(config) =
    json.parse("{\"type\":\"stdio\",\"command\":\"true\"}", decode.dynamic)
  let server = endpoint.Endpoint("alpha", opened, 5000, config)
  let summary = catalogue.Summary("", [], [], [], [])
  let seams =
    endpoint.Seams(..endpoint.seams(), discover: fn(_) {
      Ok(#(refreshed, summary))
    })
  let assert Ok(link) =
    connection.start(
      "alpha",
      config,
      config,
      #(operations, summary),
      catalogue.server_bound,
      preparation.Connected(server, "fingerprint", fn(_, _, _) { Nil }),
      watching,
      owner,
      None,
      seams,
    )
  let assert Ok(Nil) = worker.adopt_handle(connection.handle(link))
  #(link, server)
}

/// Lists until the connector serves `expected`, for at most `left` tries.
fn until_serving(
  served: bundle.Servers,
  expected: List(String),
  left: Int,
) -> Nil {
  case
    poll.eventually(left * 20, 20, fn() {
      let listed = read_all(served, None, [], catalogue.page_bytes)
      list.flat_map(listed, fn(page) { page.names }) == expected
    })
  {
    True -> Nil
    False -> panic as "the refreshed catalogue was never served"
  }
}

/// A refresh that inserts or removes an operation before a listing's offset
/// makes the cursor stale: the next page is refused as `changed` rather than
/// repeating or skipping one, a listing from the start serves the new
/// catalogue, and a removed tool is no longer called.
pub fn a_refresh_between_pages_makes_the_cursor_stale_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let before = sized("alpha", [40, 40, 40, 40, 40])
  let assert [removed, ..kept] = before
  let assert [added] = sized("added", [40])
  let added =
    catalogue.Operation(
      ..added,
      advertised: catalogue.advertised("alpha", "added", catalogue.Tool),
      server: "alpha",
      raw: "added",
    )
  list.each([[added, ..before], kept], fn(after) {
    let owner = extension.preparation_owner(process.self())
    let assert Ok(watching) = watcher.start(owner, [], 30_000)
    let #(link, server) = refreshing(before, after, watching)
    let served = bundle.with_links([link])
    let bytes =
      smallest(1, 100_000, fn(bytes) {
        list.length(read_page(served, None, bytes).names) >= 2
      })
    let first = read_page(served, None, bytes)
    assert first.names == names(list.take(before, 2))
    process.send(
      connection.inbox(link),
      connection.ListChanged(endpoint.pid(server)),
    )
    until_serving(served, names(after), 250)
    let stale =
      bundle.definitions_within(served, False, None, first.next, bytes)
    let called =
      bundle.call(served, removed.advertised, dict.new(), "", fn(_) { Nil })
    worker.close_all(
      [watcher.handle(watching), connection.handle(link)],
      endpoint.close_ms,
    )
    let assert Error(#("changed", _)) = stale
    case list.contains(after, removed) {
      True -> Nil
      False -> {
        let assert Error(#("unknown", _)) = called
        Nil
      }
    }
  })
}

@external(erlang, "erlang", "garbage_collect")
fn garbage_collect(pid: process.Pid) -> Bool

@external(erlang, "erlang", "process_info")
fn process_info(pid: process.Pid, item: atom.Atom) -> #(atom.Atom, Dynamic)

/// The memory `pid` holds: its own, and the binaries it refers to.
fn held(pid: process.Pid) -> Int {
  let _ = garbage_collect(pid)
  let assert Ok(own) =
    decode.run(process_info(pid, atom.create("memory")).1, decode.int)
  let assert Ok(binaries) =
    decode.run(
      process_info(pid, atom.create("binary")).1,
      decode.list(decode.at([1], decode.int)),
    )
  own + int.sum(binaries)
}

/// A connector holds one copy of its catalogue, within what discovery may
/// keep of a server: a catalogue copied again, as the check's own copy once
/// was, takes it past the budget.
pub fn a_connector_holds_its_catalogue_within_the_budget_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let schema =
    json.object([
      #("type", json.string("object")),
      #(
        "properties",
        json.object(
          int.range(2000, 0, [], fn(found, n) {
            [
              #(
                "p" <> int.to_string(n),
                json.object([#("type", json.string("string"))]),
              ),
              ..found
            ]
          }),
        ),
      ),
    ])
  let assert Ok(stdio) = json.parse("{\"type\":\"stdio\"}", decode.dynamic)
  let tools =
    int.range(200, 0, [], fn(found, n) {
      let assert Ok(tool) =
        json.parse(
          json.to_string(
            json.object([
              #("name", json.string("s" <> int.to_string(n))),
              #("inputSchema", schema),
            ]),
          ),
          decode.dynamic,
        )
      [tool, ..found]
    })
  let assert client.Stop(Ok(kept)) =
    catalogue.keep_tools(catalogue.no_tools, tools, "big", 5000, stdio)
  let operations = catalogue.kept_operations("big", kept)
  let owner = extension.preparation_owner(process.self())
  let assert Ok(watching) = watcher.start(owner, [], 30_000)
  let link = serving("big", operations, watching)
  let memory = held(worker.pid(connection.handle(link)))
  worker.close_all(
    [watcher.handle(watching), connection.handle(link)],
    endpoint.close_ms,
  )
  assert catalogue.kept_bytes(kept) <= catalogue.discovery_bytes
  assert memory <= catalogue.discovery_bytes + 1_048_576
}

/// A call says whether its server speaks a revision before 2026-07-28, so
/// the kernel can hold its `structuredContent` to a JSON object.
pub fn a_call_says_its_server_is_legacy_test() -> Nil {
  let owner = extension.preparation_owner(process.self())
  let assert Ok(watching) = watcher.start(owner, [], 30_000)
  let tools = sized("alpha", [10])
  let #(link, _) = refreshing(tools, tools, watching)
  let assert [tool] = tools
  let called =
    bundle.call(
      bundle.with_links([link]),
      tool.advertised,
      dict.new(),
      "",
      fn(_) { Nil },
    )
  worker.close_all(
    [watcher.handle(watching), connection.handle(link)],
    endpoint.close_ms,
  )
  let assert Ok(called) = called
  assert called.legacy
  assert called.operation == tool
  assert decode.run(called.result, decode.at(["structuredContent"], decode.int))
    == Ok(1)
}

/// A cancel for a server whose connection dropped answers False and dials
/// nothing: no call of the caller's can be running there.
pub fn a_cancel_for_a_disconnected_server_dials_nothing_test() -> Nil {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let server =
    albedo_ports.open(python, [
      albedo_ports.Args(["-u", "-c", counting_server()]),
      albedo_ports.Line(4096),
      albedo_ports.UseStdio,
      albedo_ports.Binary,
      albedo_ports.ExitStatus,
      albedo_ports.Hide,
    ])
  let assert Ok(albedo_ports.LineData(port, True)) =
    albedo_ports.next(server, 20_000)
  let assert Ok(port) = bit_array.to_string(port)
  let config =
    dynamic.properties([
      #(dynamic.string("type"), dynamic.string("http")),
      #(dynamic.string("url"), dynamic.string("http://127.0.0.1:" <> port)),
      #(dynamic.string("oauth"), dynamic.bool(False)),
    ])
  let owner = extension.preparation_owner(process.self())
  let assert Ok(watching) = watcher.start(owner, [], 30_000)
  // The confirming dial finds the server's one tool.
  let found = #([], catalogue.Summary("", [], [], [], []))
  let assert Ok(link) =
    connection.start(
      "fake",
      config,
      dynamic.properties([]),
      found,
      10,
      preparation.Check(found, "fingerprint", fn(_, _, _) { Nil }),
      watching,
      owner,
      None,
      endpoint.seams(),
    )
  let assert Ok(Nil) = worker.adopt_handle(connection.handle(link))
  let assert Some(opened) = until_current(link, True, 100)
  endpoint.close(opened)
  let assert None = until_current(link, False, 100)
  drain(server)
  assert !bundle.cancel(bundle.with_links([link]), "fake/tool", "k1")
  assert albedo_ports.next(server, 0) == Error(Nil)
  worker.close_all(
    [connection.handle(link), watcher.handle(watching)],
    endpoint.close_ms,
  )
  albedo_ports.close(server)
}

/// The connector's endpoint once it is connected, or once it is not.
fn until_current(
  link: connection.Link,
  connected: Bool,
  left: Int,
) -> Option(endpoint.Endpoint) {
  case
    poll.until(left * 50, 50, fn() {
      let current = connection.current(link)
      case option.is_some(current) == connected {
        True -> Ok(current)
        False -> Error(Nil)
      }
    })
  {
    Ok(current) -> current
    Error(Nil) -> panic as "the connector never changed"
  }
}

/// Every line the server has printed so far.
fn drain(server: Port) -> Nil {
  case albedo_ports.next(server, 200) {
    Ok(_) -> drain(server)
    Error(_) -> Nil
  }
}

/// A streamable HTTP server for a 2026-07-28 client with one tool, which
/// prints its port and then one line per request it receives.
fn counting_server() -> String {
  [
    "import json, sys, threading",
    "from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer",
    "class Handler(BaseHTTPRequestHandler):",
    "    def log_message(self, *args):",
    "        pass",
    "    def answer(self, status, body=b''):",
    "        self.send_response(status)",
    "        self.send_header('content-type', 'application/json')",
    "        self.send_header('content-length', str(len(body)))",
    "        self.end_headers()",
    "        self.wfile.write(body)",
    "    def do_GET(self):",
    "        self.answer(405)",
    "    do_DELETE = do_GET",
    "    def do_POST(self):",
    "        message = json.loads(self.rfile.read(int(self.headers['content-length'])))",
    "        print(message.get('method'), flush=True)",
    "        if 'id' not in message:",
    "            return self.answer(202)",
    "        if message.get('method') == 'server/discover':",
    "            result = {'resultType': 'complete', 'supportedVersions': ['2026-07-28'], 'capabilities': {'tools': {}}, 'serverInfo': {'name': 'fake', 'version': '1'}}",
    "        else:",
    "            result = {'resultType': 'complete', 'tools': [{'name': 'tool', 'inputSchema': {'type': 'object'}}]}",
    "        self.answer(200, json.dumps({'jsonrpc': '2.0', 'id': message['id'], 'result': result}).encode())",
    "server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)",
    "threading.Thread(target=server.serve_forever, daemon=True).start()",
    "print(server.server_address[1], flush=True)",
    "sys.stdin.read()",
  ]
  |> string.join("\n")
}
