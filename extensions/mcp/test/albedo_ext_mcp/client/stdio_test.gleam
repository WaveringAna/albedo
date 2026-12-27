//// Both local transports feed one framing state machine: a real stdio
//// program answers the handshake and a request over its port, as the socket
//// test's server does over a socket. The opening handshake follows the
//// server's era: a modern server is opened by the `server/discover` probe
//// alone, an older one that ignores the probe gets a legacy `initialize`
//// well inside the startup timeout, and a server that refuses to open fails
//// the start for its refusal, even one inside a batch, and is left with its
//// stdin closed so nothing keeps running. A refused `initialize` waits for a
//// probe still open until the startup timeout. A paginated listing
//// is read a page at a time and no further than its fold asks.

import albedo_clock
import albedo_ext_mcp/client
import albedo_ext_mcp/client/client_progress
import albedo_ext_mcp/protocol/progress
import albedo_file
import albedo_ports
import albedo_ports/subprocess
import albedo_property/poll
import albedo_protect
import albedo_sdk/mcp_check
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should

const startup_ms = 5000

const call_ms = 5000

pub fn stdio_transport_completes_the_handshake_and_answers_a_request_test() -> Nil {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let assert Ok(connection) =
    client.start(
      client.Stdio(
        python,
        ["-c", legacy_server()],
        subprocess.exact_environment([], ["PATH", "HOME", "TMPDIR"]),
      ),
      startup_ms,
      process.self(),
    )
  client.modern(connection) |> should.be_false

  let assert Ok(page) = client.request(connection, "tools/list", "{}", call_ms)
  let assert Ok(names) =
    decode.run(
      page,
      decode.at(["tools"], decode.list(decode.at(["name"], decode.string))),
    )
  names |> should.equal(["echo"])
  client.close(connection)
  await_end(client.pid(connection))
}

/// A 2026-07-28 server answers the probe and refuses `initialize`, so the
/// probe alone must open it.
pub fn a_modern_server_is_opened_by_the_probe_alone_test() -> Nil {
  let connection = start(server("modern"), [], startup_ms)
  let assert Ok(connection) = connection
  client.modern(connection) |> should.be_true
  client.request(connection, "tools/list", "{}", call_ms) |> should.be_ok
  client.close(connection)
  await_end(client.pid(connection))
}

/// An older server may ignore a method it does not know before
/// `initialize`. The probe waits about a second for it, not the startup
/// timeout, and then offers a concrete legacy revision, which this server
/// checks.
pub fn a_server_that_ignores_the_probe_gets_a_legacy_initialize_soon_test() -> Nil {
  let started = albedo_clock.monotonic_ms()
  let assert Ok(connection) = start(server("silent"), [], 20_000)
  { albedo_clock.monotonic_ms() - started < 10_000 } |> should.be_true
  client.modern(connection) |> should.be_false
  client.request(connection, "tools/list", "{}", call_ms) |> should.be_ok
  client.close(connection)
  await_end(client.pid(connection))
}

/// A modern server that refuses the probed version while listing it is
/// probed once more (2026-07-28 basic/versioning). One that refuses it again
/// fails the start rather than being probed until it gives in.
pub fn a_refused_probe_is_sent_again_once_test() -> Nil {
  let assert Ok(connection) = start(server("unsupported"), ["1"], startup_ms)
  client.modern(connection) |> should.be_true
  client.close(connection)
  await_end(client.pid(connection))

  assert start(server("unsupported"), ["2"], startup_ms)
    == Error(client.Failed(
      "the MCP server refused protocol 2026-07-28 though it lists it as supported",
      mcp_check.Incompatible,
    ))
}

/// The same refusal listing only a legacy revision still says the server is
/// modern, so the start fails rather than falling back to `initialize`, which
/// this server would accept.
pub fn a_refusal_listing_only_legacy_versions_is_not_downgraded_test() -> Nil {
  let reason =
    "the MCP server refused every protocol albedo speaks with it; it lists 2025-11-25"
  assert start(server("legacy-listed"), [], startup_ms)
    == Error(client.Failed(reason, mcp_check.Incompatible))
}

/// A 2026-07-28 server slow to answer the probe that refuses the fallback
/// `initialize` meanwhile still opens once it answers the probe.
pub fn a_slow_modern_server_that_refuses_initialize_still_opens_test() -> Nil {
  use <- scaled
  let assert Ok(connection) = start(server("slow-modern"), [], 20_000)
  client.modern(connection) |> should.be_true
  client.close(connection)
  await_end(client.pid(connection))
}

/// Regression: a refused `initialize` waited for the probe sent again after
/// a version refusal only as long as that probe's own short timer, which
/// kept running, so a server slow to answer it failed to open.
pub fn a_probe_sent_again_is_waited_for_until_the_start_ends_test() -> Nil {
  use <- scaled
  let assert Ok(connection) = start(server("reprobe-slow"), [], 20_000)
  client.modern(connection) |> should.be_true
  client.close(connection)
  await_end(client.pid(connection))
}

/// An error of nothing but escape codes still says what happened.
pub fn a_refusal_with_nothing_readable_still_says_so_test() -> Nil {
  let assert Ok(connection) = start(server("escape-error"), [], startup_ms)
  assert client.request(connection, "tools/list", "{}", call_ms)
    == Error(client.Rejected(-32_603, "the MCP server refused the request"))
  client.close(connection)
  await_end(client.pid(connection))
}

/// A server that ignores the probe and refuses `initialize` fails the start
/// when its time is up, for that refusal rather than as a timeout.
pub fn a_server_that_ignores_the_probe_and_refuses_initialize_is_refused_test() -> Nil {
  use <- scaled
  let assert Error(client.Failed(reason, mcp_check.Refused)) =
    start(server("ignore-refuse"), [], 20_000)
  assert reason == "the MCP server refused to initialize: no"
}

/// Regression: a refused probe and an accepted `initialize` in one batch
/// opened the server, since the refusal was noted and the batch read on.
pub fn a_batch_that_refuses_the_probe_does_not_open_test() -> Nil {
  use <- scaled
  let assert Error(client.Failed(_, mcp_check.Refused)) =
    start(server("batch"), [], 20_000)
  Nil
}

/// A server that refuses `initialize` fails the start as Refused, and its
/// stdin is closed so the program ends instead of outliving the refusal.
pub fn a_server_that_refuses_to_open_is_left_with_its_stdin_closed_test() -> Nil {
  let closed =
    "/tmp/albedo-mcp-refused-"
    <> int.to_string(unique_integer([atom.create("positive")]))
  let _ = albedo_file.delete_tree(closed)
  let assert Error(client.Failed(_, mcp_check.Refused)) =
    start(server("refuse"), [closed], startup_ms)
  wait_file(closed, 10_000) |> should.be_true
  let _ = albedo_file.delete_tree(closed)
  Nil
}

/// A program that cannot be run is a server that cannot start here, and one
/// that never answers did not answer in time.
pub fn a_stdio_server_that_cannot_answer_fails_as_its_kind_test() -> Nil {
  let assert Error(client.Failed(_, mcp_check.Unstartable)) =
    client.start(
      client.Stdio(
        "/nonexistent/albedo-mcp-server",
        [],
        subprocess.exact_environment([], ["PATH"]),
      ),
      startup_ms,
      process.self(),
    )
  use <- scaled
  let assert Error(client.Failed(_, mcp_check.TimedOut)) =
    start("import sys\nfor line in sys.stdin:\n    pass", [], 1500)
  Nil
}

/// Runs `body` with timers ten times faster, so a test of a deadline does not
/// wait it out.
fn scaled(body: fn() -> a) -> a {
  let previous = albedo_clock.scale()
  albedo_clock.set_scale(10)
  use <- albedo_protect.finally(after: fn() { albedo_clock.set_scale(previous) })
  body()
}

fn start(
  script: String,
  arguments: List(String),
  startup: Int,
) -> Result(client.Client, client.StartError) {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  client.start(
    client.Stdio(
      python,
      ["-c", script, ..arguments],
      subprocess.exact_environment([], ["PATH", "HOME", "TMPDIR"]),
    ),
    startup,
    process.self(),
  )
}

fn wait_file(path: String, left: Int) -> Bool {
  poll.eventually(left, 50, fn() { result.is_ok(albedo_file.read(path)) })
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(atom.Atom)) -> Int

/// Waits for the client to end, so a test leaves nothing running.
fn await_end(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(2000)
  Nil
}

/// A server in `mode`, one JSON frame per line: "modern" answers the probe
/// as a 2026-07-28 server and refuses `initialize`; "unsupported" does too,
/// after refusing as many probes as its first argument says with an
/// UnsupportedProtocolVersionError that lists 2026-07-28; "legacy-listed"
/// refuses every probe with one that lists only 2025-11-25 and accepts a
/// legacy `initialize`; "silent" ignores the probe and accepts only a legacy
/// revision; "ignore-refuse" ignores the probe and refuses `initialize`;
/// "batch" ignores the probe until `initialize` comes, then refuses the probe
/// and accepts `initialize` in one batch; "refuse" refuses both and, once its
/// stdin ends, writes the file its first argument names.
fn server(mode: String) -> String {
  [
    "import json, sys, time",
    "mode = " <> string.inspect(mode),
    "probes = []",
    "legacy = {'2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05'}",
    "refusals = int(sys.argv[1]) if mode == 'unsupported' else 0",
    "def send(o):",
    "    sys.stdout.write(json.dumps(o) + '\\n')",
    "    sys.stdout.flush()",
    "def fail(i):",
    "    send({'jsonrpc': '2.0', 'id': i, 'error': {'code': -32601, 'message': 'no'}})",
    "for line in sys.stdin:",
    "    m = json.loads(line)",
    "    i = m.get('id')",
    "    method = m.get('method')",
    "    if i is None:",
    "        continue",
    "    if method == 'server/discover':",
    "        probe = i",
    "        probes.append(i)",
    "        if mode == 'slow-modern' or (mode == 'reprobe-slow' and len(probes) == 1):",
    "            continue",
    "        if mode == 'reprobe-slow':",
    "            time.sleep(0.5)",
    "        if refusals > 0:",
    "            refusals -= 1",
    "            send({'jsonrpc': '2.0', 'id': i, 'error': {'code': -32022, 'message': 'Unsupported protocol version', 'data': {'supported': ['2026-07-28'], 'requested': '2026-07-28'}}})",
    "        elif mode == 'legacy-listed':",
    "            send({'jsonrpc': '2.0', 'id': i, 'error': {'code': -32022, 'message': 'Unsupported protocol version', 'data': {'supported': ['2025-11-25'], 'requested': '2026-07-28'}}})",
    "        elif mode in ('modern', 'unsupported', 'reprobe-slow', 'escape-error'):",
    "            send({'jsonrpc': '2.0', 'id': i, 'result': {'resultType': 'complete', 'supportedVersions': ['2026-07-28'], 'capabilities': {'tools': {}}}})",
    "        elif mode == 'refuse':",
    "            fail(i)",
    "    elif method == 'initialize':",
    "        version = m['params']['protocolVersion']",
    "        if mode == 'batch':",
    "            refused = {'jsonrpc': '2.0', 'id': probe, 'error': {'code': -32020, 'message': 'header mismatch'}}",
    "            opened = {'jsonrpc': '2.0', 'id': i, 'result': {'protocolVersion': version, 'capabilities': {}, 'serverInfo': {'name': 'fake', 'version': '1'}}}",
    "            sys.stdout.write(json.dumps([refused, opened]) + '\\n')",
    "            sys.stdout.flush()",
    "        elif mode == 'slow-modern':",
    "            fail(i)",
    "            send({'jsonrpc': '2.0', 'id': probe, 'result': {'resultType': 'complete', 'supportedVersions': ['2026-07-28'], 'capabilities': {'tools': {}}}})",
    "        elif mode == 'reprobe-slow':",
    "            send({'jsonrpc': '2.0', 'id': probe, 'error': {'code': -32022, 'message': 'Unsupported protocol version', 'data': {'supported': ['2026-07-28'], 'requested': '2026-07-28'}}})",
    "            fail(i)",
    "        elif mode in ('silent', 'legacy-listed') and version in legacy:",
    "            send({'jsonrpc': '2.0', 'id': i, 'result': {'protocolVersion': version, 'capabilities': {'tools': {}}, 'serverInfo': {'name': 'fake', 'version': '1'}}})",
    "        else:",
    "            fail(i)",
    "    elif method == 'tools/list' and mode == 'escape-error':",
    "        send({'jsonrpc': '2.0', 'id': i, 'error': {'code': -32603, 'message': '\\x1b[31m\\x1b[0m'}})",
    "    elif method == 'tools/list':",
    "        send({'jsonrpc': '2.0', 'id': i, 'result': {'tools': []}})",
    "    else:",
    "        fail(i)",
    "if mode == 'refuse':",
    "    open(sys.argv[1], 'w').close()",
  ]
  |> string.join("\n")
}

/// A 2025-11-25 server: it refuses the probe, opens with `initialize`, and
/// answers `tools/list`, one JSON frame per line.
fn legacy_server() -> String {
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
    "        send({'jsonrpc': '2.0', 'id': i, 'result': {'protocolVersion': '2025-11-25', 'capabilities': {}, 'serverInfo': {'name': 'fake', 'version': '1'}}})",
    "    elif method == 'tools/list':",
    "        send({'jsonrpc': '2.0', 'id': i, 'result': {'tools': [{'name': 'echo', 'inputSchema': {'type': 'object'}}]}})",
  ]
  |> string.join("\n")
}

/// A server that keeps reporting progress is cancelled by the client at the
/// call's ceiling. Over stdio nothing else bounds the call: an HTTP worker's
/// own deadline would hide a client that forgot its ceiling.
pub fn progress_cannot_keep_a_stdio_call_past_its_ceiling_test() -> Nil {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let assert Ok(connection) =
    client.start(
      client.Stdio(
        python,
        ["-c", progress_server()],
        subprocess.exact_environment([], ["PATH", "HOME", "TMPDIR"]),
      ),
      startup_ms,
      process.self(),
    )
  let started = albedo_clock.monotonic_ms()
  let outcome =
    client.request_with_progress(
      connection,
      "tools/call",
      "{\"name\":\"endless\",\"arguments\":{}}",
      [],
      500,
      client_progress.Reporting(ceiling: 1500, key: "endless", report: fn(_) {
        Nil
      }),
    )
  let took = albedo_clock.monotonic_ms() - started
  outcome |> should.equal(Error(client.Timeout))
  { took >= 1500 } |> should.be_true
  let assert Ok(cancelled) =
    client.request(
      connection,
      "tools/call",
      "{\"name\":\"cancelled\",\"arguments\":{}}",
      call_ms,
    )
  decode.run(cancelled, decode.at(["cancelled"], decode.int))
  |> should.equal(Ok(1))
  client.close(connection)
  await_end(client.pid(connection))
}

/// A server that floods progress reaches the caller at most once a
/// `report_gap_ms`, and the newest update still arrives once the flood ends.
pub fn a_burst_of_progress_is_reported_at_most_once_a_gap_test() -> Nil {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let assert Ok(connection) =
    client.start(
      client.Stdio(
        python,
        ["-c", progress_server()],
        subprocess.exact_environment([], ["PATH", "HOME", "TMPDIR"]),
      ),
      startup_ms,
      process.self(),
    )
  let reports = process.new_subject()
  let report = fn(update: progress.Progress) {
    process.send(reports, #(albedo_clock.monotonic_ms(), update.progress))
  }
  let assert Ok(_) =
    client.request_with_progress(
      connection,
      "tools/call",
      "{\"name\":\"burst\",\"arguments\":{}}",
      [],
      call_ms,
      client_progress.Reporting(ceiling: 30_000, key: "burst", report:),
    )
  let reported = received(reports, [])
  let assert Ok(#(_, newest)) = list.last(reported)
  newest |> should.equal(400.0)
  list.window_by_2(reported)
  |> list.all(fn(pair) { pair.1.0 - pair.0.0 >= client_progress.report_gap_ms })
  |> should.be_true
  client.close(connection)
  await_end(client.pid(connection))
}

fn received(subject: process.Subject(a), held: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(item) -> received(subject, [item, ..held])
    Error(Nil) -> list.reverse(held)
  }
}

/// A 2025-11-25 server whose `endless` tool reports progress every 100 ms
/// under its call's token until the client cancels it, whose `burst` tool
/// reports 400 steps at once and answers 1.5 s later, and whose `cancelled`
/// tool answers how many calls the client cancelled.
fn progress_server() -> String {
  [
    "import json, sys, threading, time",
    "lock = threading.Lock()",
    "stops = {}",
    "def send(o):",
    "    with lock:",
    "        sys.stdout.write(json.dumps(o) + '\\n')",
    "        sys.stdout.flush()",
    "def burst(i, token):",
    "    for step in range(1, 401):",
    "        send({'jsonrpc': '2.0', 'method': 'notifications/progress', 'params': {'progressToken': token, 'progress': step}})",
    "    time.sleep(1.5)",
    "    send({'jsonrpc': '2.0', 'id': i, 'result': {'sent': 400}})",
    "def report(token, stop):",
    "    step = 0",
    "    while not stop.wait(0.1):",
    "        step += 1",
    "        send({'jsonrpc': '2.0', 'method': 'notifications/progress', 'params': {'progressToken': token, 'progress': step}})",
    "for line in sys.stdin:",
    "    m = json.loads(line)",
    "    i, method, params = m.get('id'), m.get('method'), m.get('params') or {}",
    "    if method == 'server/discover':",
    "        send({'jsonrpc': '2.0', 'id': i, 'error': {'code': -32601, 'message': 'Method not found'}})",
    "    elif method == 'initialize':",
    "        send({'jsonrpc': '2.0', 'id': i, 'result': {'protocolVersion': '2025-11-25', 'capabilities': {'tools': {}}, 'serverInfo': {'name': 'fake', 'version': '1'}}})",
    "    elif method == 'notifications/cancelled':",
    "        stops[params['requestId']].set()",
    "    elif method == 'tools/call' and params['name'] == 'endless':",
    "        stops[i] = threading.Event()",
    "        threading.Thread(target=report, args=(params['_meta']['progressToken'], stops[i]), daemon=True).start()",
    "    elif method == 'tools/call' and params['name'] == 'burst':",
    "        threading.Thread(target=burst, args=(i, params['_meta']['progressToken']), daemon=True).start()",
    "    elif method == 'tools/call':",
    "        done = sum(stop.is_set() for stop in stops.values())",
    "        send({'jsonrpc': '2.0', 'id': i, 'result': {'cancelled': done}})",
  ]
  |> string.join("\n")
}

/// A server whose `tools/list` never ends: one tool a page, always with a
/// `nextCursor`. `count` answers how many pages it was asked for.
fn endless_server() -> String {
  [
    "import json, sys",
    "asked = 0",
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
    "    elif method == 'tools/list':",
    "        asked += 1",
    "        send({'jsonrpc': '2.0', 'id': i, 'result': {'tools': [{'name': 't%d' % asked}], 'nextCursor': str(asked)}})",
    "    elif method == 'count':",
    "        send({'jsonrpc': '2.0', 'id': i, 'result': {'asked': asked}})",
  ]
  |> string.join("\n")
}

/// Discovery reads a listing a page at a time: once the step stops, the
/// fold returns without asking for another page, however many the server
/// offers.
pub fn a_page_fold_asks_for_no_page_after_it_stops_test() -> Nil {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let assert Ok(connection) =
    client.start(
      client.Stdio(
        python,
        ["-c", endless_server()],
        subprocess.exact_environment([], ["PATH", "HOME", "TMPDIR"]),
      ),
      startup_ms,
      process.self(),
    )
  let assert Ok(pages) =
    client.fold_pages(
      connection,
      "tools/list",
      "tools",
      call_ms,
      0,
      fn(pages, _) {
        case pages + 1 {
          3 -> client.Stop(3)
          read -> client.Continue(read)
        }
      },
    )
  pages |> should.equal(3)
  let assert Ok(asked) = client.request(connection, "count", "{}", call_ms)
  decode.run(asked, decode.at(["asked"], decode.int)) |> should.equal(Ok(3))
  client.close(connection)
  await_end(client.pid(connection))
}
