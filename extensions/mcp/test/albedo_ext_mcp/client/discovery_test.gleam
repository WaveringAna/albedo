//// Why a server that opens or lists badly is refused reaches the dial: a
//// server that opens and then refuses a list for want of a sign-in, an
//// optional one included, is refused as SignIn, so the first dial asks for
//// one; any other failure, opening or listing, is Unavailable for what went
//// wrong, without what the server was sent.
//// Only the streamable HTTP client turns a 401 into a sign-in, so a loopback
//// Python server plays the MCP server.

import albedo_bytes/ids
import albedo_bytes/scalars
import albedo_clock
import albedo_env
import albedo_ext_mcp/client
import albedo_ext_mcp/oauth
import albedo_ext_mcp/protocol/progress
import albedo_ext_mcp/servers/endpoint
import albedo_file
import albedo_ports
import albedo_protect
import albedo_sdk/mcp_check
import gleam/bit_array
import gleam/dynamic
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/json
import gleam/option.{None, Some}
import gleam/string

pub fn a_list_refused_for_want_of_a_sign_in_asks_for_one_test() -> Nil {
  assert discover("unauthorized")
    == Error(endpoint.SignIn("the server asks you to sign in"))
  assert discover("prompts")
    == Error(endpoint.SignIn("the server asks you to sign in"))
  assert discover("malformed")
    == Error(
      endpoint.Unavailable(mcp_check.Failure(
        mcp_check.Malformed,
        "the MCP server listed a malformed catalogue",
      )),
    )
}

/// A server that names no protocol version albedo speaks is refused with
/// the versions it named, which the session's warning repeats (2026-07-28
/// basic/versioning: surface an error when no compatible version exists).
pub fn a_server_with_no_version_of_ours_is_refused_naming_them_test() -> Nil {
  let #(server, url) = fake("versions")
  let config =
    dynamic.properties([
      #(dynamic.string("type"), dynamic.string("http")),
      #(dynamic.string("url"), dynamic.string(url)),
      #(dynamic.string("oauth"), dynamic.bool(False)),
    ])
  let opened =
    endpoint.open(
      "fake",
      config,
      dynamic.properties([]),
      endpoint.Owner(process.self()),
      None,
    )
  albedo_ports.close(server)
  assert opened
    == Error(
      endpoint.Unavailable(mcp_check.Failure(
        mcp_check.Incompatible,
        "the MCP server refused every protocol albedo speaks with it; it lists 2027-01-01",
      )),
    )
}

/// A server that never answers the opening probe did not answer in time.
pub fn a_server_that_never_answers_timed_out_test() -> Nil {
  let previous = albedo_clock.scale()
  albedo_clock.set_scale(10)
  use <- albedo_protect.finally(after: fn() { albedo_clock.set_scale(previous) })
  let #(server, url) = fake("mute")
  let config =
    dynamic.properties([
      #(dynamic.string("type"), dynamic.string("http")),
      #(dynamic.string("url"), dynamic.string(url)),
      #(dynamic.string("oauth"), dynamic.bool(False)),
      #(dynamic.string("startupTimeoutMs"), dynamic.int(1000)),
    ])
  let opened =
    endpoint.open(
      "fake",
      config,
      dynamic.properties([]),
      endpoint.Owner(process.self()),
      None,
    )
  albedo_ports.close(server)
  let assert Error(endpoint.Unavailable(mcp_check.Failure(mcp_check.TimedOut, _))) =
    opened
  Nil
}

/// A server that repeats the key it was sent in its error is refused for
/// what it said, without the key: the reason reaches a user and the model.
pub fn a_key_the_server_repeats_is_left_out_of_why_test() -> Nil {
  let #(server, url) = fake("echo")
  let config =
    dynamic.properties([
      #(dynamic.string("type"), dynamic.string("http")),
      #(dynamic.string("url"), dynamic.string(url)),
      #(dynamic.string("oauth"), dynamic.bool(False)),
    ])
  let secrets =
    dynamic.properties([
      #(
        dynamic.string("headers"),
        dynamic.properties([
          #(dynamic.string("x-api-key"), dynamic.string("key-for-the-echo")),
        ]),
      ),
    ])
  let connected =
    endpoint.connect(
      "fake",
      config,
      secrets,
      endpoint.Owner(process.self()),
      None,
      endpoint.seams(),
    )
  albedo_ports.close(server)
  assert connected
    == Error(
      endpoint.Unavailable(mcp_check.Failure(
        mcp_check.Refused,
        "the MCP server refused to list what it offers: bad key [redacted]",
      )),
    )
}

/// An event stream that ends before the probe's answer is not an MCP
/// answer, so the server is refused as Malformed rather than unreachable.
pub fn a_stream_that_ends_unanswered_is_malformed_test() -> Nil {
  let #(server, url) = fake("empty-stream")
  let started = client.start(client.Http(url, [], None), 5000, process.self())
  albedo_ports.close(server)
  let assert Error(client.Failed(_, mcp_check.Malformed)) = started
  Nil
}

/// A bearer token albedo attached, a refreshed one included, is left out of
/// why a server did not open: the definition never holds it.
pub fn a_token_albedo_attached_is_left_out_of_why_it_did_not_open_test() -> Nil {
  let #(server, url) = fake("auth-refuse")
  let started =
    client.start(client.Http(url, [], Some(refreshing())), 5000, process.self())
  albedo_ports.close(server)
  let assert Error(client.Failed(reason, mcp_check.Refused)) = started
  assert reason
    == "the MCP server refused server/discover: bad header Bearer [redacted]"
}

/// The same holds for why a server that opened did not list what it offers.
pub fn a_token_albedo_attached_is_left_out_of_why_a_list_failed_test() -> Nil {
  let #(server, url) = fake("auth-echo")
  let assert Ok(connection) =
    client.start(client.Http(url, [], Some(refreshing())), 5000, process.self())
  let opened =
    endpoint.Endpoint("fake", connection, 5000, dynamic.properties([]))
  let found = endpoint.discover(opened)
  endpoint.close(opened)
  albedo_ports.close(server)
  assert found
    == Error(
      endpoint.Unavailable(mcp_check.Failure(
        mcp_check.Refused,
        "the MCP server refused to list what it offers: bad token Bearer [redacted]",
      )),
    )
}

/// Regression: a refused stream that repeated the token reached a list still
/// waiting as it was, since the client gave that list its own reason as it
/// shut and only the endpoint took tokens out, from a client already gone.
pub fn a_refused_stream_tells_a_waiting_list_no_token_test() -> Nil {
  let #(server, url) = fake("stream-echo")
  let auth =
    client.Auth(token: fn(_) { Ok(Some("stream-secret-token")) }, challenged: {
      fn(_, challenge) { "the server refused the stream: " <> challenge }
    })
  let assert Ok(connection) =
    client.start(client.Http(url, [], Some(auth)), 5000, process.self())
  let listed = client.request(connection, "tools/list", "{}", 10_000)
  albedo_ports.close(server)
  let assert Error(client.Lost(reason)) = listed
  assert string.starts_with(reason, "the server refused the stream: Bearer")
  assert !string.contains(reason, "secret")
}

/// A token one worker attached is left out of a failure another worker
/// hears: here the list's refreshed token, repeated in the refusal of a
/// stream that carried a later one.
pub fn a_token_another_worker_attached_is_left_out_test() -> Nil {
  let #(server, url) = fake("crossed")
  let refreshes = counter()
  let auth =
    client.Auth(
      token: fn(refused) {
        case refused {
          None -> Ok(Some("token-one"))
          Some(_) ->
            case process.call(refreshes, 1000, fn(reply) { reply }) {
              0 -> Ok(Some("token-two"))
              _ -> Ok(Some("token-three"))
            }
        }
      },
      challenged: fn(_, challenge) {
        "the server refused the stream: " <> challenge
      },
    )
  let assert Ok(connection) =
    client.start(client.Http(url, [], Some(auth)), 5000, process.self())
  let listed = client.request(connection, "tools/list", "{}", 10_000)
  albedo_ports.close(server)
  let assert Error(client.Lost(reason)) = listed
  assert string.starts_with(reason, "the server refused the stream: Bearer")
  assert !string.contains(reason, "token-")
}

/// Regression: a frame that answered the server and then failed the start
/// ended the client with the state from before the frame, so the worker
/// posting that answer was not stopped. A worker left like that still sent
/// the token after the client was gone, though the client never noted it.
/// The worker traps exits here, so the client's own end, or its kill, does
/// not take it along: only the client stopping it does.
pub fn a_batch_that_fails_the_start_leaves_no_worker_test() -> Nil {
  let #(server, url) = fake("batch-orphan")
  let asks = counter()
  let workers = process.new_subject()
  let auth =
    client.Auth(
      token: fn(_) {
        case process.call(asks, 1000, fn(reply) { reply }) {
          0 -> Nil
          _ -> {
            process.trap_exits(True)
            let release = process.new_subject()
            process.send(workers, release)
            let _ = process.receive(release, 10_000)
            Nil
          }
        }
        Ok(Some("batch-secret-token"))
      },
      challenged: fn(_, _) { "the server asks you to sign in" },
    )
  let assert Error(client.Failed(_, mcp_check.Incompatible)) =
    client.start(client.Http(url, [], Some(auth)), 5000, process.self())
  // The worker answering the ping asks for its token unless it was already
  // stopped; a stopped one is gone by now, a live one is let go on.
  let left = case process.receive(workers, 1000) {
    Error(Nil) -> False
    Ok(release) -> {
      let assert Ok(worker) = process.subject_owner(release)
      let alive = process.is_alive(worker)
      let monitor = process.monitor(worker)
      process.send(release, Nil)
      let _ =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive(10_000)
      alive
    }
  }
  let posted = albedo_ports.next(server, 500)
  albedo_ports.close(server)
  let assert Error(_) = posted
  assert !left
}

/// A process answering each ask with how many came before it.
fn counter() -> process.Subject(process.Subject(Int)) {
  let made = process.new_subject()
  process.spawn(fn() {
    let asks = process.new_subject()
    process.send(made, asks)
    count(asks, 0)
  })
  let assert Ok(asks) = process.receive(made, 1000)
  asks
}

fn count(asks: process.Subject(process.Subject(Int)), done: Int) -> Nil {
  process.send(process.receive_forever(asks), done)
  count(asks, done + 1)
}

/// Why a server wants a sign-in is server text too, so it reaches the
/// session as one bounded line.
pub fn a_sign_in_reason_is_one_bounded_line_test() -> Nil {
  let #(server, url) = fake("locked")
  let auth =
    client.Auth(token: fn(_) { Ok(None) }, challenged: fn(_, _) {
      "sign in for \u{1B}[31m" <> string.repeat("scope ", 100) <> "\nnext"
    })
  let started =
    client.start(client.Http(url, [], Some(auth)), 5000, process.self())
  albedo_ports.close(server)
  let assert Error(client.NeedsSignIn(reason)) = started
  assert string.starts_with(reason, "sign in for scope scope")
  assert scalars.length(reason) <= progress.message_limit
  assert !string.contains(reason, "\n") && !string.contains(reason, "\u{1B}")
}

/// A sign-in whose first token the server refuses with 401 and whose
/// refreshed one it takes.
fn refreshing() -> client.Auth {
  client.Auth(
    token: fn(refused) {
      case refused {
        None -> Ok(Some("first-token-from-auth"))
        Some(_) -> Ok(Some("fresh-token-from-refresh"))
      }
    },
    challenged: fn(_, _) { "the server asks you to sign in" },
  )
}

/// Opens the fake in `mode` as a 2026-07-28 server and discovers it, signing
/// in through `oauth.auth` in a home that configures it with no sign-in yet.
fn discover(mode: String) -> Result(endpoint.Catalogue, endpoint.Refusal) {
  let #(server, url) = fake(mode)
  use home <- with_home(url)
  let auth = oauth.auth(home, "fake", url, [])
  let assert Ok(connection) =
    client.start(client.Http(url, [], Some(auth)), 5000, process.self())
  let opened =
    endpoint.Endpoint("fake", connection, 5000, dynamic.properties([]))
  let found = endpoint.discover(opened)
  endpoint.close(opened)
  albedo_ports.close(server)
  found
}

/// Runs `body` in a fresh home that configures `fake` at `url`, removed
/// afterwards.
fn with_home(url: String, body: fn(String) -> a) -> a {
  let tmp = albedo_env.lookup("TMPDIR") |> option.unwrap("/tmp")
  let home = albedo_file.join(tmp, "mcp_discovery_" <> ids.random_hex(8))
  let assert Ok(Nil) = albedo_file.make_directory(home)
  let fake =
    json.object([#("type", json.string("http")), #("url", json.string(url))])
  let servers = json.object([#("servers", json.object([#("fake", fake)]))])
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, "extensions.json"),
      bit_array.from_string(json.to_string(json.object([#("mcp", servers)]))),
    )
  albedo_protect.finally(fn() { body(home) }, fn() {
    let _ = albedo_file.delete_tree(home)
    Nil
  })
}

/// The fake in `mode`, and its URL.
fn fake(mode: String) -> #(Port, String) {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let server =
    albedo_ports.open(python, [
      albedo_ports.Args(["-u", "-c", script(), mode]),
      albedo_ports.Line(4096),
      albedo_ports.UseStdio,
      albedo_ports.Binary,
      albedo_ports.ExitStatus,
      albedo_ports.Hide,
    ])
  #(server, "http://127.0.0.1:" <> read_line(server) <> "/mcp")
}

fn read_line(server: Port) -> String {
  case albedo_ports.next(server, 20_000) {
    Ok(albedo_ports.LineData(bytes, True)) -> {
      let assert Ok(text) = bit_array.to_string(bytes)
      text
    }
    other ->
      panic as { "the fake MCP server did not start: " <> string.inspect(other) }
  }
}

/// A streamable HTTP server that answers `server/discover` as a 2026-07-28
/// server and every other request as its mode says: "unauthorized" with
/// 401, "prompts" with 401 from a server that offers only prompts,
/// "malformed" with a tool that is not an object, "echo" with an error that
/// repeats its `x-api-key` header; "versions" refuses `server/discover`
/// itself, listing only 2027-01-01; "mute" answers nothing; "locked" answers
/// every request 401; "empty-stream" answers with an event stream that ends
/// after a comment. "auth-refuse" and "auth-echo" refuse the first token
/// with 401, then repeat the `Authorization` header they get in an error:
/// "auth-refuse" to `server/discover`, "auth-echo" to the list.
/// "batch-orphan" answers `server/discover` with one frame that pings the
/// client and then refuses every version albedo speaks, and prints each
/// answer it gets. "stream-echo" and "crossed" offer tools that change and hold the list
/// open; the list-change stream is refused once the list arrived, repeating
/// the list's `Authorization` header and its own. "crossed" refuses
/// "token-one" with 401 first. It prints its port, then serves until its
/// stdin ends.
fn script() -> String {
  [
    "import json, sys, threading, time",
    "from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer",
    "mode = sys.argv[1]",
    "listed = threading.Event()",
    "seen = []",
    "class Handler(BaseHTTPRequestHandler):",
    "    def log_message(self, *args):",
    "        pass",
    "    def answer(self, status, body=b'', challenge=None):",
    "        self.send_response(status)",
    "        self.send_header('content-type', 'application/json')",
    "        if challenge:",
    "            self.send_header('www-authenticate', challenge)",
    "        self.send_header('content-length', str(len(body)))",
    "        self.end_headers()",
    "        self.wfile.write(body)",
    "    def orphaning(self, message, authorization):",
    "        if message.get('method') == 'server/discover':",
    "            ping = {'jsonrpc': '2.0', 'id': 'ping-1', 'method': 'ping'}",
    "            error = {'code': -32022, 'message': 'Unsupported protocol version', 'data': {'supported': ['2027-01-01']}}",
    "            refused = {'jsonrpc': '2.0', 'id': message['id'], 'error': error}",
    "            return self.answer(200, json.dumps([ping, refused]).encode())",
    "        print('answered ' + authorization, flush=True)",
    "        self.answer(202)",
    "    def listening(self, message, authorization):",
    "        method = message.get('method')",
    "        if method == 'server/discover':",
    "            result = {'resultType': 'complete', 'supportedVersions': ['2026-07-28'], 'capabilities': {'tools': {'listChanged': True}}, 'serverInfo': {'name': 'fake', 'version': '1'}}",
    "            return self.answer(200, json.dumps({'jsonrpc': '2.0', 'id': message['id'], 'result': result}).encode())",
    "        if method == 'subscriptions/listen':",
    "            listed.wait(10)",
    "        if mode == 'crossed' and authorization == 'Bearer token-one':",
    "            return self.answer(401, challenge='Bearer')",
    "        if method == 'tools/list':",
    "            seen.append(authorization)",
    "            listed.set()",
    "            return time.sleep(30)",
    "        self.answer(401, challenge='Bearer error_description=\"' + seen[-1] + ' then ' + authorization + '\"')",
    "    def do_GET(self):",
    "        self.answer(405)",
    "    do_DELETE = do_GET",
    "    def do_POST(self):",
    "        message = json.loads(self.rfile.read(int(self.headers['content-length'])))",
    "        if mode == 'mute':",
    "            return time.sleep(60)",
    "        if 'id' not in message:",
    "            return self.answer(202)",
    "        authorization = self.headers.get('authorization', '')",
    "        if mode == 'batch-orphan':",
    "            return self.orphaning(message, authorization)",
    "        if mode in ('stream-echo', 'crossed'):",
    "            return self.listening(message, authorization)",
    "        if mode == 'locked' or authorization == 'Bearer first-token-from-auth':",
    "            return self.answer(401, challenge='Bearer')",
    "        if mode == 'auth-refuse':",
    "            error = {'code': -32020, 'message': 'bad header ' + authorization}",
    "            return self.answer(400, json.dumps({'jsonrpc': '2.0', 'id': message['id'], 'error': error}).encode())",
    "        if mode == 'empty-stream':",
    "            self.send_response(200)",
    "            self.send_header('content-type', 'text/event-stream')",
    "            self.send_header('content-length', '8')",
    "            self.end_headers()",
    "            return self.wfile.write(b': ping\\n\\n')",
    "        if mode == 'versions':",
    "            error = {'code': -32022, 'message': 'Unsupported protocol version', 'data': {'supported': ['2027-01-01']}}",
    "            return self.answer(400, json.dumps({'jsonrpc': '2.0', 'id': message['id'], 'error': error}).encode())",
    "        if message.get('method') == 'server/discover':",
    "            offered = 'prompts' if mode == 'prompts' else 'tools'",
    "            result = {'resultType': 'complete', 'supportedVersions': ['2026-07-28'], 'capabilities': {offered: {}}, 'serverInfo': {'name': 'fake', 'version': '1'}}",
    "        elif mode in ('unauthorized', 'prompts'):",
    "            return self.answer(401, challenge='Bearer')",
    "        elif mode == 'echo':",
    "            error = {'code': -32603, 'message': 'bad key ' + self.headers.get('x-api-key', '')}",
    "            return self.answer(200, json.dumps({'jsonrpc': '2.0', 'id': message['id'], 'error': error}).encode())",
    "        elif mode == 'auth-echo':",
    "            error = {'code': -32603, 'message': 'bad token ' + authorization}",
    "            return self.answer(200, json.dumps({'jsonrpc': '2.0', 'id': message['id'], 'error': error}).encode())",
    "        else:",
    "            result = {'resultType': 'complete', 'tools': [1]}",
    "        self.answer(200, json.dumps({'jsonrpc': '2.0', 'id': message['id'], 'result': result}).encode())",
    "server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)",
    "threading.Thread(target=server.serve_forever, daemon=True).start()",
    "print(server.server_address[1], flush=True)",
    "sys.stdin.read()",
  ]
  |> string.join("\n")
}
