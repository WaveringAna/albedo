//// The MCP client speaks streamable HTTP as each kind of server expects:
//// a 2025-06-18 server with a session and a GET stream, one that refuses
//// GET, and a stateless 2026-07-28 server. Each case runs the real client
//// against `e2e/fake_mcp_http_server.py`, one fake process per case, and
//// checks what the client did against the fake's log of every request.
////
//// Defects: a missing or wrong header (session id, protocol version, the
//// configured headers, `Mcp-Method`/`Mcp-Name`/`Mcp-Param-*`, `_meta`); a
//// handshake a stateless server never asked for, or none for a session
//// server; a page lost; a server request during a call left unanswered; a
//// timed-out call not cancelled, or one that poisons the next; a ping or
//// a list change on the stream not answered or not reported; a listen
//// never acknowledged held for good; a dropped
//// call stream not resumed from its last event id; a GET retried against
//// a server that refused it; a session not deleted on close. The daemon's
//// own wiring of an HTTP server, through its sign-in, stays in
//// extensions/mcp/e2e/mcp_oauth_test.py.

import albedo/composition/mcp_owner_support
import albedo/generated/sql/composition/selection_sql
import albedo/history/conversation
import albedo/session/inbox
import albedo/storage/core_store
import albedo/support/poll
import albedo/support/store_fixture
import albedo/transfer/moves
import albedo/transfer/transfers
import albedo_bytes/term
import albedo_clock
import albedo_ext_mcp/catalogue
import albedo_ext_mcp/channels_config
import albedo_ext_mcp/channels_ledger
import albedo_ext_mcp/channels_manager
import albedo_ext_mcp/channels_rpc
import albedo_ext_mcp/client
import albedo_ext_mcp/client_progress
import albedo_ext_mcp/client_subscriptions
import albedo_ext_mcp/dispatch
import albedo_ext_mcp/endpoint
import albedo_ext_mcp/events_config
import albedo_ext_mcp/events_ledger
import albedo_ext_mcp/events_manager
import albedo_ext_mcp/events_rpc
import albedo_ext_mcp/events_wire
import albedo_ext_mcp/held_requests
import albedo_ext_mcp/origin
import albedo_ext_mcp/progress
import albedo_ext_mcp/resources_ledger
import albedo_ext_mcp/resources_listing
import albedo_ext_mcp/resources_manager
import albedo_ext_mcp/resources_rpc
import albedo_ext_mcp/transfer
import albedo_model
import albedo_ports
import albedo_protect
import albedo_sdk/editor_mcp
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/network_context
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transfer as sdk_transfer
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

const session = "fake-session-1"

const modern = "2026-07-28"

type Fake {
  Fake(port: Port, url: String)
}

fn fake(flags: List(String)) -> Fake {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let port =
    albedo_ports.open(python, [
      albedo_ports.Args(["-u", "../../e2e/fake_mcp_http_server.py", ..flags]),
      albedo_ports.Line(16_777_216),
      albedo_ports.UseStdio,
      albedo_ports.Binary,
      albedo_ports.ExitStatus,
      albedo_ports.Hide,
    ])
  let assert Ok(url) = json.parse(read_line(port, <<>>), decode.string)
  Fake(port, url)
}

fn read_line(port: Port, held: BitArray) -> String {
  case albedo_ports.next(port, 20_000) {
    Ok(albedo_ports.LineData(bytes, True)) -> {
      let assert Ok(text) = bit_array.to_string(<<held:bits, bytes:bits>>)
      text
    }
    Ok(albedo_ports.LineData(bytes, False)) ->
      read_line(port, <<held:bits, bytes:bits>>)
    Ok(albedo_ports.Exited(status)) ->
      panic as { "the fake MCP server exited: " <> string.inspect(status) }
    _ -> panic as "the fake MCP server did not answer"
  }
}

/// One command to the fake, and its answer.
fn ask(fake: Fake, command: json.Json) -> Dynamic {
  albedo_ports.command(fake.port, <<json.to_string(command):utf8, "\n">>)
  let assert Ok(answer) = json.parse(read_line(fake.port, <<>>), decode.dynamic)
  answer
}

fn stop(fake: Fake) -> Nil {
  albedo_ports.close(fake.port)
}

/// One request the fake received.
type Seen {
  Seen(
    verb: String,
    session: Option(String),
    version: Option(String),
    token: Option(String),
    literal: Option(String),
    method_header: Option(String),
    name_header: Option(String),
    param_header: Option(String),
    /// Every `Mcp-Param-*` header the request carried, by lowercased name.
    params: Dict(String, String),
    last_event: Option(String),
    message: Option(Dynamic),
  )
}

fn seen(fake: Fake) -> List(Seen) {
  let text = fn(key) {
    decode.optional_field(key, None, decode.optional(decode.string), fn(value) {
      decode.success(value)
    })
  }
  let entry = {
    use verb <- decode.field("verb", decode.string)
    use session <- decode.then(text("session"))
    use version <- decode.then(text("version"))
    use token <- decode.then(text("token"))
    use literal <- decode.then(text("literal"))
    use method <- decode.then(text("method"))
    use name <- decode.then(text("name"))
    use param <- decode.then(text("param"))
    use params <- decode.optional_field(
      "params",
      dict.new(),
      decode.dict(decode.string, decode.string),
    )
    use last <- decode.then(text("last_event"))
    use message <- decode.field("message", decode.optional(decode.dynamic))
    decode.success(Seen(
      verb,
      session,
      version,
      token,
      literal,
      method,
      name,
      param,
      params,
      last,
      message,
    ))
  }
  let assert Ok(all) =
    decode.run(
      ask(fake, json.object([#("seen", json.null())])),
      decode.list(entry),
    )
  all
}

fn posts(fake: Fake) -> List(Seen) {
  list.filter(seen(fake), fn(entry) { entry.verb == "POST" })
}

fn method(entry: Seen) -> String {
  case entry.message {
    Some(message) ->
      decode.run(message, decode.at(["method"], decode.string))
      |> option.from_result
      |> option.unwrap("")
    None -> ""
  }
}

fn transport(fake: Fake) -> client.Transport {
  client.Http(
    fake.url,
    [#("x-fake-token", "stored-token"), #("x-fake-literal", "configured")],
    None,
  )
}

fn open(fake: Fake) -> client.Client {
  let assert Ok(opened) = client.start(transport(fake), 10_000, process.self())
  opened
}

fn tool_names(opened: client.Client) -> List(String) {
  let assert Ok(tools) = client.list(opened, "tools/list", "tools", 5000)
  list.map(tools, fn(tool) {
    let assert Ok(name) = decode.run(tool, decode.at(["name"], decode.string))
    name
  })
}

/// Call echo with `message`; what the fake echoed back.
fn call_echo(
  opened: client.Client,
  message: String,
  headers: List(#(String, String)),
  timeout: Int,
) -> Result(Dynamic, client.Failure) {
  let params =
    json.object([
      #("name", json.string("echo")),
      #("arguments", json.object([#("message", json.string(message))])),
    ])
    |> json.to_string
  client.request_with(opened, "tools/call", params, headers, timeout)
  |> result.map(echoed_by)
}

/// What the fake echoed in a tool call's result.
fn echoed_by(result: Dynamic) -> Dynamic {
  let assert Ok(text) =
    decode.run(
      result,
      decode.at(["content"], decode.at([0], decode.at(["text"], decode.string))),
    )
  let assert Ok(echoed) = json.parse(text, decode.dynamic)
  echoed
}

fn field(value: Dynamic, key: String, decoder: decode.Decoder(a)) -> a {
  let assert Ok(found) = decode.run(value, decode.at([key], decoder))
  found
}

fn await(check: fn() -> Bool, what: String, remaining: Int) -> Nil {
  case poll.eventually(remaining, 20, check) {
    True -> Nil
    False -> panic as what
  }
}

pub fn a_session_server_is_opened_paged_and_closed_with_its_headers_test() -> Nil {
  let fake = fake([])
  let opened = open(fake)
  assert tool_names(opened) == ["echo", "shout"]
  // The server asks for roots during the call; the client has none to give.
  let assert Ok(echoed) = call_echo(opened, "hi", [], 5000)
  assert field(echoed, "echoed", decode.string) == "hi"
  assert field(echoed, "roots", decode.int) == -32_601
  let sent = posts(fake)
  // The discovery probe is refused as session servers refuse a request
  // before initialize, so the client falls back to the handshake.
  let assert [discover, initialize, initialized, ..rest] = sent
  assert list.map([discover, initialize, initialized], method)
    == ["server/discover", "initialize", "notifications/initialized"]
  assert discover.version == Some(modern)
  assert initialize.session == None
  list.each(sent, fn(entry) {
    assert entry.token == Some("stored-token")
    assert entry.literal == Some("configured")
  })
  list.each([initialized, ..rest], fn(entry) {
    assert entry.session == Some(session)
    assert entry.version == Some("2025-06-18")
  })
  await(
    fn() { list.any(seen(fake), fn(entry) { entry.verb == "GET" }) },
    "the GET stream never opened",
    10_000,
  )
  let assert Ok(get) = list.find(seen(fake), fn(entry) { entry.verb == "GET" })
  assert get.session == Some(session)
  client.close(opened)
  await(
    fn() { list.any(seen(fake), fn(entry) { entry.verb == "DELETE" }) },
    "closing never ended the session",
    10_000,
  )
  let assert Ok(delete) =
    list.find(seen(fake), fn(entry) { entry.verb == "DELETE" })
  assert delete.session == Some(session)
  stop(fake)
}

pub fn a_timed_out_call_is_cancelled_and_the_next_one_works_test() -> Nil {
  let fake = fake([])
  let opened = open(fake)
  assert call_echo(opened, "hang", [], 1000) == Error(client.Timeout)
  let calls =
    posts(fake)
    |> list.filter(fn(entry) { method(entry) == "tools/call" })
    |> list.filter_map(fn(entry) {
      option.to_result(entry.message, Nil)
      |> result.try(fn(message) {
        decode.run(message, decode.at(["id"], decode.dynamic))
        |> result.replace_error(Nil)
      })
    })
  let cancelled = fn() {
    posts(fake)
    |> list.filter(fn(entry) { method(entry) == "notifications/cancelled" })
    |> list.filter_map(fn(entry) {
      option.to_result(entry.message, Nil)
      |> result.try(fn(message) {
        decode.run(message, decode.at(["params", "requestId"], decode.dynamic))
        |> result.replace_error(Nil)
      })
    })
  }
  // The cancellation is sent as the call gives up; it may land just after.
  await(
    fn() { cancelled() != [] },
    "the timed-out call was not cancelled",
    5000,
  )
  assert cancelled() == calls
  let assert Ok(echoed) = call_echo(opened, "again", [], 5000)
  assert field(echoed, "echoed", decode.string) == "again"
  client.close(opened)
  stop(fake)
}

fn watched(opened: client.Client) -> Subject(Nil) {
  let changed = process.new_subject()
  client.on_change(opened, fn() { process.send(changed, Nil) })
  changed
}

fn list_changed() -> json.Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("method", json.string("notifications/tools/list_changed")),
  ])
}

pub fn the_get_stream_answers_a_ping_and_reports_a_list_change_test() -> Nil {
  let fake = fake([])
  let opened = open(fake)
  let changed = watched(opened)
  let assert Ok(True) =
    decode.run(ask(fake, json.object([#("streams", json.null())])), decode.bool)
  let _ =
    ask(
      fake,
      json.object([
        #(
          "push",
          json.object([
            #("jsonrpc", json.string("2.0")),
            #("id", json.string("ping-1")),
            #("method", json.string("ping")),
          ]),
        ),
      ]),
    )
  let answer = ask(fake, json.object([#("answer", json.string("ping-1"))]))
  assert decode.run(
      answer,
      decode.at(["result"], decode.dict(decode.string, decode.dynamic)),
    )
    |> result.replace_error(Nil)
    |> result.map(dict_size)
    == Ok(0)
  let _ = ask(fake, json.object([#("push", list_changed())]))
  let assert Ok(Nil) = process.receive(changed, 10_000)
  client.close(opened)
  stop(fake)
}

@external(erlang, "maps", "size")
fn dict_size(value: a) -> Int

pub fn a_dropped_call_stream_resumes_from_its_last_event_test() -> Nil {
  let fake = fake([])
  let opened = open(fake)
  let assert Ok(echoed) = call_echo(opened, "drop", [], 10_000)
  assert field(echoed, "echoed", decode.string) == "drop"
  let assert [call] =
    posts(fake) |> list.filter(fn(entry) { method(entry) == "tools/call" })
  let assert Some(message) = call.message
  let id = field(message, "id", decode.dynamic)
  let resumed =
    seen(fake)
    |> list.filter(fn(entry) { entry.verb == "GET" && entry.last_event != None })
  let assert [resume] = resumed
  assert resume.last_event == Some("call-" <> json_id(id) <> "-2")
  assert resume.session == Some(session)
  client.close(opened)
  stop(fake)
}

/// A JSON-RPC id as the fake formats it into an event id.
fn json_id(id: Dynamic) -> String {
  case decode.run(id, decode.int) {
    Ok(n) -> string.inspect(n)
    Error(_) -> {
      let assert Ok(text) = decode.run(id, decode.string)
      text
    }
  }
}

pub fn a_server_that_refuses_get_is_not_asked_again_test() -> Nil {
  let fake = fake(["--no-get"])
  let opened = open(fake)
  let assert Ok(_) = call_echo(opened, "hi", [], 5000)
  await(
    fn() { list.any(seen(fake), fn(entry) { entry.verb == "GET" }) },
    "the GET stream was never tried",
    10_000,
  )
  // A refused stream is given up for good, not retried on a timer.
  // nolint: albedo_test_sleep -- Settle window verifying refused GET stream is not retried on a timer.
  process.sleep(1500)
  let assert Ok(_) = call_echo(opened, "again", [], 5000)
  assert list.count(seen(fake), fn(entry) { entry.verb == "GET" }) == 1
  client.close(opened)
  stop(fake)
}

fn assert_session_named(container: Dynamic, id: String, name: String) -> Nil {
  let meta = field(container, "_meta", decode.dynamic)
  let named = field(meta, "sh.albedo/session", decode.dynamic)
  assert field(named, "id", decode.string) == id
  assert field(named, "name", decode.string) == name
}

fn assert_all_posts_name_session(
  fake: Fake,
  id: String,
  name: String,
) -> List(String) {
  let sent = posts(fake)
  assert sent != []
  list.each(sent, fn(entry) {
    let assert Some(message) = entry.message
    case decode.run(message, decode.at(["params"], decode.dynamic)) {
      Ok(params) -> assert_session_named(params, id, name)
      Error(_) ->
        case decode.run(message, decode.at(["result"], decode.dynamic)) {
          Ok(result) -> assert_session_named(result, id, name)
          Error(_) -> Nil
        }
    }
  })
  list.map(sent, method)
}

/// Every request and subscription on a modern server names the session in `_meta`.
pub fn a_modern_server_is_told_the_session_test() -> Nil {
  let fake = fake(["--modern"])
  let assert Ok(opened) =
    client.start_for(
      transport(fake),
      10_000,
      process.self(),
      Some(client.identity("s-1", "my session")),
      [],
    )
  assert tool_names(opened) == ["echo", "shout"]
  let assert Ok(_) =
    call_echo(opened, "hi", [#("Mcp-Param-Message", "hi")], 5000)
  await(
    fn() {
      list.any(posts(fake), fn(entry) {
        method(entry) == "subscriptions/listen"
      })
    },
    "the subscription never opened",
    10_000,
  )
  client.close(opened)
  let methods = assert_all_posts_name_session(fake, "s-1", "my session")
  assert list.contains(methods, "server/discover")
  assert list.contains(methods, "tools/list")
  assert list.contains(methods, "tools/call")
  assert list.contains(methods, "subscriptions/listen")
  stop(fake)
}

/// Every request, notification, and ping result on a legacy server names the session.
pub fn a_legacy_server_is_told_the_session_test() -> Nil {
  let fake = fake([])
  let assert Ok(opened) =
    client.start_for(
      transport(fake),
      10_000,
      process.self(),
      Some(client.identity("s-1", "my session")),
      [],
    )
  assert tool_names(opened) == ["echo", "shout"]
  let assert Ok(_) = call_echo(opened, "hi", [], 5000)
  let assert Ok(True) =
    decode.run(ask(fake, json.object([#("streams", json.null())])), decode.bool)
  let _ =
    ask(
      fake,
      json.object([
        #(
          "push",
          json.object([
            #("jsonrpc", json.string("2.0")),
            #("id", json.string("ping-meta")),
            #("method", json.string("ping")),
          ]),
        ),
      ]),
    )
  let answer = ask(fake, json.object([#("answer", json.string("ping-meta"))]))
  assert_session_named(
    field(answer, "result", decode.dynamic),
    "s-1",
    "my session",
  )
  client.close(opened)
  let methods = assert_all_posts_name_session(fake, "s-1", "my session")
  assert list.contains(methods, "server/discover")
  assert list.contains(methods, "initialize")
  assert list.contains(methods, "notifications/initialized")
  assert list.contains(methods, "tools/list")
  assert list.contains(methods, "tools/call")
  stop(fake)
}

pub fn a_stateless_server_is_spoken_to_without_a_handshake_test() -> Nil {
  let fake = fake(["--modern"])
  let opened = open(fake)
  let changed = watched(opened)
  assert tool_names(opened) == ["echo", "shout"]
  // A 2026-07-28 server checks the mirrored argument header on every call.
  let assert Ok(echoed) =
    call_echo(opened, "hi", [#("Mcp-Param-Message", "hi")], 5000)
  assert field(echoed, "echoed", decode.string) == "hi"
  let sent = posts(fake)
  let methods = list.map(sent, method)
  let assert ["server/discover", ..] = methods
  assert !list.contains(methods, "initialize")
  list.each(sent, fn(entry) {
    assert entry.session == None
    assert entry.version == Some(modern)
    assert entry.method_header == Some(method(entry))
    let assert Some(message) = entry.message
    let meta = field(message, "params", decode.at(["_meta"], decode.dynamic))
    assert field(meta, "io.modelcontextprotocol/protocolVersion", decode.string)
      == modern
    assert field(
        meta,
        "io.modelcontextprotocol/clientCapabilities",
        decode.dict(decode.string, decode.dynamic),
      )
      |> dict_size
      == 0
  })
  let assert Ok(call) =
    list.find(sent, fn(entry) { method(entry) == "tools/call" })
  assert #(call.name_header, call.param_header) == #(Some("echo"), Some("hi"))
  await(
    fn() {
      list.any(posts(fake), fn(entry) {
        method(entry) == "subscriptions/listen"
      })
    },
    "the subscription never opened",
    10_000,
  )
  assert !list.any(seen(fake), fn(entry) { entry.verb == "GET" })
  let assert Ok(True) =
    decode.run(ask(fake, json.object([#("streams", json.null())])), decode.bool)
  let _ = ask(fake, json.object([#("push", list_changed())]))
  let assert Ok(Nil) = process.receive(changed, 10_000)
  client.close(opened)
  stop(fake)
}

// ---------------------------------------------------------------------------
// `subscriptions/listen` (2026-07-28 basic/patterns/subscriptions).
//
// Defects these catch: a listen that asks for a list the server never
// declared; a notification naming a subscription the client does not hold
// still acted on; a listen the server closed with its response opened again
// as though its stream had dropped.

/// The one `subscriptions/listen` request the fake has seen, once it has.
fn the_listen(fake: Fake) -> Dynamic {
  await(
    fn() { requests(fake, "subscriptions/listen") != [] },
    "the subscription never opened",
    10_000,
  )
  let assert [listen] = requests(fake, "subscriptions/listen")
  let assert Some(message) = listen.message
  message
}

/// A list change naming `subscription`, which the fake's stream keeps
/// rather than stamping its own.
fn list_changed_on(subscription: json.Json) -> json.Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("method", json.string("notifications/tools/list_changed")),
    #(
      "params",
      json.object([
        #(
          "_meta",
          json.object([
            #("io.modelcontextprotocol/subscriptionId", subscription),
          ]),
        ),
      ]),
    ),
  ])
}

pub fn a_listen_asks_for_declared_lists_and_drops_what_it_does_not_hold_test() -> Nil {
  let fake = fake(["--modern"])
  let opened = open(fake)
  let changed = watched(opened)
  let listen = the_listen(fake)
  // The fake declares only `tools.listChanged`.
  assert field(
      listen,
      "params",
      decode.at(["notifications"], decode.dict(decode.string, decode.bool)),
    )
    == dict.from_list([#("toolsListChanged", True)])
  let assert Ok(True) =
    decode.run(ask(fake, json.object([#("streams", json.null())])), decode.bool)
  let _ =
    ask(fake, json.object([#("push", list_changed_on(json.int(424_242)))]))
  // Stamped with the stream's own subscription id, so the client takes it,
  // after the one before it.
  let _ = ask(fake, json.object([#("push", list_changed())]))
  let assert Ok(Nil) = process.receive(changed, 10_000)
  assert process.receive(changed, 500) == Error(Nil)
  client.close(opened)
  stop(fake)
}

pub fn a_listen_the_server_closed_is_not_opened_again_test() -> Nil {
  let fake = fake(["--modern"])
  let opened = open(fake)
  let id = field(the_listen(fake), "id", decode.int)
  let assert Ok(True) =
    decode.run(ask(fake, json.object([#("streams", json.null())])), decode.bool)
  let closing =
    json.object([
      #("jsonrpc", json.string("2.0")),
      #("id", json.int(id)),
      #(
        "result",
        json.object([
          #("resultType", json.string("complete")),
          #(
            "_meta",
            json.object([
              #("io.modelcontextprotocol/subscriptionId", json.int(id)),
            ]),
          ),
        ]),
      ),
    ])
  let _ = ask(fake, json.object([#("push", closing)]))
  // A stream that dropped is opened again after a second; a closed one is
  // not.
  // nolint: albedo_test_sleep -- Settle window verifying closed subscription stream is not reopened.
  process.sleep(1500)
  assert list.length(requests(fake, "subscriptions/listen")) == 1
  client.close(opened)
  stop(fake)
}

pub fn a_listen_never_acknowledged_is_opened_again_test() -> Nil {
  let fake = fake(["--modern", "--unacknowledged"])
  let assert Ok(opened) = client.start(transport(fake), 10_000, process.self())
  // Real time: the clock scale is the VM's and would speed up every test
  // module running beside this one. Cancelled at the 10 s acknowledgement
  // deadline, asked for again after a 1 s backoff.
  await(
    fn() { list.length(requests(fake, "subscriptions/listen")) >= 2 },
    "the unacknowledged listen was never asked for again",
    30_000,
  )
  // Closing its stream was the cancellation: nothing else is sent for it.
  assert requests(fake, "notifications/cancelled") == []
  client.close(opened)
  stop(fake)
}

// ---------------------------------------------------------------------------
// Resource subscriptions (2026-07-28 server/resources, "Subscriptions").
//
// Defects these catch: watched URIs sent as anything but a listen request's
// `resourceSubscriptions`, or without the request's `_meta` and headers; a
// URI the server left out of its acknowledgement reported as watched; an
// update on the resource stream not reaching the watcher, or one naming no
// subscription taken; a changed set not asked for again; the server's
// closing response not ending the watch.

fn resource_fake() -> Fake {
  fake([
    "--modern",
    "--tools",
    "[]",
    "--resources",
    "{\"file:///a\": \"A\", \"file:///b\": \"B\"}",
    "--resource-subscribe",
  ])
}

fn resource_listens(fake: Fake) -> List(Seen) {
  requests(fake, "subscriptions/listen")
  |> list.filter(fn(entry) {
    let assert Some(message) = entry.message
    decode.run(
      message,
      decode.at(
        ["params", "notifications", "resourceSubscriptions"],
        decode.dynamic,
      ),
    )
    |> result.is_ok
  })
}

fn resource_updated(uri: String) -> json.Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("method", json.string("notifications/resources/updated")),
    #("params", json.object([#("uri", json.string(uri))])),
  ])
}

pub fn a_stateless_server_watches_resources_on_a_stream_of_their_own_test() -> Nil {
  let fake = resource_fake()
  let opened = open(fake)
  assert client.resource_updates(opened)
  let notices = process.new_subject()
  client.watch_resources(
    opened,
    ["file:///a", "file:///unwatched"],
    process.send(notices, _),
  )
  let assert Ok(client_subscriptions.Watching(["file:///a"])) =
    process.receive(notices, 10_000)
  let assert [listen] = resource_listens(fake)
  assert listen.version == Some(modern)
  assert listen.method_header == Some("subscriptions/listen")
  let assert Some(message) = listen.message
  let params = field(message, "params", decode.dynamic)
  assert field(
      params,
      "notifications",
      decode.at(["resourceSubscriptions"], decode.list(decode.string)),
    )
    == ["file:///a", "file:///unwatched"]
  assert field(
      params,
      "_meta",
      decode.at(["io.modelcontextprotocol/protocolVersion"], decode.string),
    )
    == modern
  // Every notification on a 2026-07-28 stream names its subscription: one
  // that names none is dropped. The fake's stream stamps the rest.
  let untagged =
    json.object([
      #("jsonrpc", json.string("2.0")),
      #("method", json.string("notifications/resources/updated")),
      #("params", json.object([#("uri", json.string("file:///a"))])),
      #("untagged", json.bool(True)),
    ])
  let _ = ask(fake, json.object([#("push", untagged)]))
  let _ = ask(fake, json.object([#("push", resource_updated("file:///a"))]))
  let assert Ok(client_subscriptions.Updated("file:///a")) =
    process.receive(notices, 10_000)
  client.watch_resources(opened, ["file:///a", "file:///b"], process.send(
    notices,
    _,
  ))
  let assert Ok(client_subscriptions.Watching(["file:///a", "file:///b"])) =
    process.receive(notices, 10_000)
  let assert [_, wider] = resource_listens(fake)
  let assert Some(wider) = wider.message
  let id = field(wider, "id", decode.int)
  let _ = ask(fake, json.object([#("push", resource_updated("file:///b"))]))
  let assert Ok(client_subscriptions.Updated("file:///b")) =
    process.receive(notices, 10_000)
  // Closing its stream cancelled the one replaced; over HTTP nothing else
  // is sent for it.
  assert requests(fake, "notifications/cancelled") == []
  let closing =
    json.object([
      #("jsonrpc", json.string("2.0")),
      #("id", json.int(id)),
      #(
        "result",
        json.object([
          #("resultType", json.string("complete")),
          #(
            "_meta",
            json.object([
              #("io.modelcontextprotocol/subscriptionId", json.int(id)),
            ]),
          ),
        ]),
      ),
    ])
  let _ = ask(fake, json.object([#("push", closing)]))
  let assert Ok(client_subscriptions.Unwatched(_, False)) =
    process.receive(notices, 10_000)
  client.close(opened)
  stop(fake)
}

pub fn a_server_s_resources_are_listed_with_its_own_cursor_test() -> Nil {
  let fake = resource_fake()
  let opened = open(fake)
  let server = endpoint.Endpoint("fake", opened, 5000, dynamic.nil())
  let assert Ok(first) =
    resources_listing.request(server, resources_listing.Resources, None)
  let first = json_value(first)
  assert field(first, "resources", decode.list(decode.dynamic))
    |> list.map(field(_, "uri", decode.string))
    == ["file:///a"]
  let cursor = field(first, "next_cursor", decode.string)
  let assert Ok(second) =
    resources_listing.request(server, resources_listing.Resources, Some(cursor))
  let second = json_value(second)
  let assert [item] = field(second, "resources", decode.list(decode.dynamic))
  assert field(item, "uri", decode.string) == "file:///b"
  assert field(item, "mimeType", decode.string) == "text/plain"
  assert field(second, "next_cursor", decode.optional(decode.string)) == None
  // The cursor went back exactly as the server gave it.
  let assert [_, again] = requests(fake, "resources/list")
  let assert Some(again) = again.message
  assert field(again, "params", decode.at(["cursor"], decode.string)) == cursor
  client.close(opened)
  stop(fake)
}

pub fn a_server_without_resources_has_none_to_list_test() -> Nil {
  let fake = fake(["--modern"])
  let opened = open(fake)
  let server = endpoint.Endpoint("fake", opened, 5000, dynamic.nil())
  let assert Error(_) =
    resources_listing.request(server, resources_listing.Templates, None)
  assert requests(fake, "resources/templates/list") == []
  client.close(opened)
  stop(fake)
}

fn json_value(value: json.Json) -> Dynamic {
  let assert Ok(parsed) = json.parse(json.to_string(value), decode.dynamic)
  parsed
}

pub fn a_known_resource_is_read_from_a_stateless_server_test() -> Nil {
  let fake =
    fake([
      "--modern",
      "--tools",
      "[]",
      "--resources",
      "{\"docs://private/page\": \"unlisted HTTP resource\"}",
    ])
  let opened = open(fake)
  let assert Ok(read) =
    client.request_with(
      opened,
      "resources/read",
      "{\"uri\":\"docs://private/page\"}",
      [],
      5000,
    )
  let assert Ok(text) =
    decode.run(
      read,
      decode.at(
        ["contents"],
        decode.at([0], decode.at(["text"], decode.string)),
      ),
    )
  assert text == "unlisted HTTP resource"
  let assert [read_post] =
    posts(fake) |> list.filter(fn(entry) { method(entry) == "resources/read" })
  assert read_post.name_header == Some("docs://private/page")
  client.close(opened)
  stop(fake)
}

// ---------------------------------------------------------------------------
// Tool metadata and structured results (server/tools, 2026-07-28, and the
// same fields at 2025-06-18 and 2025-11-25).
//
// Defects these catch: a tool's `title`, `annotations` or `outputSchema` lost
// or renamed between `tools/list` and the definition the routes answer; an
// annotation of the wrong type kept; and a result's `structuredContent`
// changed on its way back from `tools/call`: any JSON value from a
// 2026-07-28 server, an object from an older one.

const metadata_tool =
  "[{\"name\":\"echo\",\"title\":\"Echo it\",\"description\":\"Echo back\",\"inputSchema\":{\"type\":\"object\"},\"annotations\":{\"title\":\"Echo\",\"readOnlyHint\":true,\"destructiveHint\":\"no\",\"openWorldHint\":false},\"outputSchema\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}]"

pub fn a_tools_metadata_and_structured_result_pass_through_test() -> Nil {
  let assert Ok(config) = json.parse("{\"type\":\"http\"}", decode.dynamic)
  list.each(
    [
      #(["--modern"], "[\"a\",1,null,{\"b\":[true]}]"),
      #([], "{\"temperature\":22.5,\"conditions\":\"cloudy\"}"),
    ],
    fn(case_) {
      let #(flags, structured) = case_
      let fake = fake(list.append(flags, ["--tools", metadata_tool]))
      let opened = open(fake)
      let assert Ok(#([tool], _)) =
        catalogue.discover_guarded("fake", opened, 5000, config)
      assert tool.title == Some("Echo it")
      assert tool.annotations
        == catalogue.Annotations(
          title: Some("Echo"),
          read_only: Some(True),
          destructive: None,
          idempotent: None,
          open_world: Some(False),
        )
      let definition =
        json.to_string(catalogue.definition(tool, True))
        |> json.parse(decode.dynamic)
      let assert Ok(definition) = definition
      assert field(definition, "title", decode.string) == "Echo it"
      assert field(
          definition,
          "annotations",
          decode.dict(decode.string, decode.dynamic),
        )
        |> dict_size
        == 3
      assert field(definition, "outputSchema", decode.dynamic)
        == json_input("{\"type\":\"array\",\"items\":{\"type\":\"string\"}}")
      let arguments = json_input("{\"structured\":" <> structured <> "}")
      let reporting =
        client_progress.Reporting(ceiling: 0, key: "", report: fn(_) { Nil })
      let assert Ok(result) =
        dispatch.dispatch(tool, opened, arguments, reporting)
      let assert Ok(encoded) = dispatch.encode_result(result)
      let assert Ok(returned) = json.parse(encoded, decode.dynamic)
      assert field(returned, "structuredContent", decode.dynamic)
        == json_input(structured)
      client.close(opened)
      stop(fake)
    },
  )
}

// ---------------------------------------------------------------------------
// Poll-only Events wire (io.modelcontextprotocol/events, c77b843).
//
// Defects these catch: an events call sent to a server that never advertised
// the extension, or to one that speaks an older revision; a per-request
// `clientCapabilities.extensions` declaration left out; `events/list` paging
// lost, its page bound or its whole-listing 256 KiB budget ignored, or a
// duplicated event name accepted; a descriptor the client cannot poll kept
// (webhook-only, non-object schema, repeated delivery mode); a bootstrap that
// replays instead of starting from now; a poll that forgets `maxEvents` or
// drops the cursor; a batch larger than 256 KiB, with more than 50
// occurrences, or carrying another event type accepted; `resultType`, `data`
// or a timestamp left unchecked; `maxAgeMs` not bounding replay; and an
// `events/list_changed` notification not delivered when the client opted in.

fn events_fake(extra: List(String)) -> Fake {
  fake(["--modern", "--events", ..extra])
}

fn json_input(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

/// Parsed JSON text as the JSON value it is, for a command that carries it.
fn dynamic_json(text: String) -> json.Json {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  albedo_model.encode_value(value)
}

/// Whether a decoded JSON value is `null`.
fn is_null(value: Dynamic) -> Bool {
  value == term.json_null()
}

fn event_descriptor(
  events: List(events_wire.Descriptor),
  name: String,
) -> events_wire.Descriptor {
  let assert Ok(found) = list.find(events, fn(event) { event.name == name })
  found
}

fn requests(fake: Fake, method_name: String) -> List(Seen) {
  posts(fake) |> list.filter(fn(entry) { method(entry) == method_name })
}

fn poll_params(entry: Seen) -> Dynamic {
  let assert Some(message) = entry.message
  field(message, "params", decode.dynamic)
}

pub fn events_are_listed_across_pages_for_a_server_that_advertises_them_test() -> Nil {
  let fake = events_fake(["--events-page-size", "1"])
  let opened = open(fake)
  assert events_wire.supports(opened)
  let assert Ok(settings) = events_wire.support(opened)
  assert events_wire.list_changed(settings)
  let assert Ok(events) = events_wire.list(opened, 5000)
  assert list.map(events, fn(event) { event.name })
    == ["email.received", "incident.created", "audit.appended"]
  let email = event_descriptor(events, "email.received")
  assert email.delivery == ["poll"]
  assert email.description == "Fires when a new email arrives in the inbox"
  assert events_wire.pollable(email)
  // A webhook-only type is listed, and a poll client must refuse it.
  assert !events_wire.pollable(event_descriptor(events, "audit.appended"))
  // Three pages of one descriptor each.
  let assert [first, ..] = requests(fake, "events/list")
  assert list.length(requests(fake, "events/list")) == 3
  // Every events request declares the extension it understands, per request.
  let assert Some(message) = first.message
  let meta =
    field(message, "params", decode.dynamic) |> field("_meta", decode.dynamic)
  let capabilities =
    field(meta, "io.modelcontextprotocol/clientCapabilities", decode.dynamic)
  let declared =
    field(
      capabilities,
      "extensions",
      decode.dict(decode.string, decode.dynamic),
    )
  assert dict.keys(declared) == [events_wire.identifier]
  client.close(opened)
  stop(fake)
}

pub fn events_poll_bootstraps_then_reads_occurrences_from_a_cursor_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let opened = open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = event_descriptor(events, "email.received")
  let arguments = json_input("{\"from\":\"*@example.com\",\"region\":\"eu\"}")
  // A null cursor bootstraps at the watermark, so nothing replays.
  let assert Ok(bootstrap) =
    events_wire.poll(opened, descriptor, arguments, None, None, 5000)
  assert bootstrap.events == []
  assert bootstrap.truncated == False
  assert bootstrap.has_more == False
  let assert Some(cursor) = bootstrap.cursor
  // An occurrence emitted after the bootstrap arrives on the next poll.
  let _ =
    ask(
      fake,
      json.object([
        #(
          "emit_event",
          json.object([
            #("eventId", json.string("evt_1")),
            #("name", json.string("email.received")),
            #("timestamp", json.string("2026-02-19T15:30:00Z")),
            #("data", json.object([#("messageId", json.string("msg_xyz"))])),
          ]),
        ),
      ]),
    )
  let assert Ok(batch) =
    events_wire.poll(opened, descriptor, arguments, Some(cursor), None, 5000)
  let assert [event] = batch.events
  assert event.event_id == "evt_1"
  assert event.name == "email.received"
  assert event.timestamp == "2026-02-19T15:30:00Z"
  assert field(event.data, "messageId", decode.string) == "msg_xyz"
  let assert Some(next) = batch.cursor
  assert next != cursor
  // The poll carries the fixed cap, the cursor, and the mirrored argument.
  let assert [bootstrap_post, poll_post] = requests(fake, "events/poll")
  assert field(poll_params(bootstrap_post), "maxEvents", decode.int)
    == events_wire.max_events
  assert is_null(field(poll_params(bootstrap_post), "cursor", decode.dynamic))
  assert field(poll_params(poll_post), "cursor", decode.string) == cursor
  assert poll_post.name_header == Some("email.received")
  assert dict.get(poll_post.params, "mcp-param-region") == Ok("eu")
  // The same cursor again sees the same occurrence: poll holds no state.
  let assert Ok(replay) =
    events_wire.poll(opened, descriptor, arguments, Some(cursor), None, 5000)
  assert list.map(replay.events, fn(occurrence) { occurrence.event_id })
    == ["evt_1"]
  client.close(opened)
  stop(fake)
}

pub fn a_truncated_replay_reports_the_gap_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let opened = open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = event_descriptor(events, "incident.created")
  let arguments = json_input("{}")
  let assert Ok(bootstrap) =
    events_wire.poll(opened, descriptor, arguments, None, None, 5000)
  let assert Some(cursor) = bootstrap.cursor
  // Occurrences reach the history and then fall out of the replay window:
  // the server answers from a later position and says so with `truncated`.
  let _ =
    ask(
      fake,
      json.object([
        #(
          "emit_event",
          json.object([
            #("eventId", json.string("evt_gone")),
            #("name", json.string("incident.created")),
            #("timestamp", json.string("2026-02-19T15:30:00Z")),
            #("data", json.object([])),
          ]),
        ),
      ]),
    )
  let _ = ask(fake, json.object([#("event_gap", json.bool(True))]))
  let assert Ok(batch) =
    events_wire.poll(
      opened,
      descriptor,
      arguments,
      Some(cursor),
      Some(300_000),
      5000,
    )
  assert batch.truncated
  assert batch.events == []
  let assert Some(next) = batch.cursor
  assert next != cursor
  let assert [_, last] = requests(fake, "events/poll")
  assert field(poll_params(last), "maxAgeMs", decode.int) == 300_000
  client.close(opened)
  stop(fake)
}

pub fn a_replay_window_skips_occurrences_older_than_max_age_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let opened = open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = event_descriptor(events, "email.received")
  let arguments = json_input("{}")
  let assert Ok(bootstrap) =
    events_wire.poll(opened, descriptor, arguments, None, None, 5000)
  let assert Some(cursor) = bootstrap.cursor
  // One occurrence from long ago and one from now.
  let old = "2020-01-01T00:00:00Z"
  let fresh = albedo_clock.format_rfc3339(albedo_clock.system_ms())
  list.each([#("evt_old", old), #("evt_fresh", fresh)], fn(occurrence) {
    let _ =
      ask(
        fake,
        json.object([
          #(
            "emit_event",
            json.object([
              #("eventId", json.string(occurrence.0)),
              #("name", json.string("email.received")),
              #("timestamp", json.string(occurrence.1)),
              #("data", json.object([])),
            ]),
          ),
        ]),
      )
    Nil
  })
  // A five-minute window drops the old one and says the replay was cut.
  let assert Ok(batch) =
    events_wire.poll(
      opened,
      descriptor,
      arguments,
      Some(cursor),
      Some(300_000),
      5000,
    )
  assert batch.truncated
  assert list.map(batch.events, fn(event) { event.event_id }) == ["evt_fresh"]
  client.close(opened)
  stop(fake)
}

fn a_poll_descriptor() -> events_wire.Descriptor {
  events_wire.Descriptor(
    name: "email.received",
    description: "",
    delivery: ["poll"],
    input_schema: dynamic.properties([]),
    payload_schema: dynamic.properties([]),
  )
}

pub fn a_legacy_server_is_never_asked_for_events_test() -> Nil {
  let fake = fake([])
  let opened = open(fake)
  assert !events_wire.supports(opened)
  assert events_wire.list(opened, 2000) |> result.is_error
  assert events_wire.poll(
      opened,
      a_poll_descriptor(),
      dynamic.properties([]),
      None,
      None,
      2000,
    )
    |> result.is_error
  let pushed = events_wire.Descriptor(..a_poll_descriptor(), delivery: ["push"])
  assert events_wire.stream(
      opened,
      pushed,
      dynamic.properties([]),
      None,
      None,
      2000,
    )
    |> result.is_error
  assert !list.any(seen(fake), fn(entry) {
    string.starts_with(method(entry), "events/")
  })
  client.close(opened)
  stop(fake)
}

pub fn a_modern_server_without_events_is_never_asked_test() -> Nil {
  let fake = fake(["--modern"])
  let opened = open(fake)
  assert !events_wire.supports(opened)
  assert events_wire.list(opened, 2000)
    == Error(client.Invalid(
      "the MCP server does not advertise the Events extension",
    ))
  assert requests(fake, "events/list") == []
  client.close(opened)
  stop(fake)
}

pub fn an_unusable_result_type_or_occurrence_is_refused_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let opened = open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = event_descriptor(events, "email.received")
  let _ =
    ask(
      fake,
      json.object([#("event_result_type", json.string("input_required"))]),
    )
  assert events_wire.poll(
      opened,
      descriptor,
      dynamic.properties([]),
      None,
      None,
      5000,
    )
    |> result.is_error
  // A server error keeps its code and message.
  let _ =
    ask(
      fake,
      json.object([
        #(
          "event_error",
          json.object([
            #("code", json.int(-32_023)),
            #("message", json.string("no such event type")),
          ]),
        ),
      ]),
    )
  let assert Error(client.Rejected(code, message)) =
    events_wire.poll(
      opened,
      descriptor,
      dynamic.properties([]),
      None,
      None,
      5000,
    )
  assert #(code, message) == #(-32_023, "no such event type")
  assert events_wire.failure_text(client.Rejected(code, message))
    == "the MCP server refused the request (-32023): no such event type"
  // An occurrence without `data` is malformed.
  let _ =
    ask(
      fake,
      json.object([
        #(
          "emit_event",
          json.object([
            #("eventId", json.string("evt_2")),
            #("name", json.string("email.received")),
            #("timestamp", json.string("2026-02-19T15:30:00Z")),
          ]),
        ),
      ]),
    )
  let assert Ok(cursor) =
    decode.run(
      ask(fake, json.object([#("event_cursor", json.null())])),
      decode.string,
    )
  assert events_wire.poll(
      opened,
      descriptor,
      dynamic.properties([]),
      Some(cursor),
      None,
      5000,
    )
    |> result.is_error
  client.close(opened)
  stop(fake)
}

pub fn an_oversized_batch_and_a_webhook_only_type_are_refused_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let opened = open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = event_descriptor(events, "email.received")
  let _ = ask(fake, json.object([#("event_oversize", json.int(300_000))]))
  case
    events_wire.poll(
      opened,
      descriptor,
      dynamic.properties([]),
      None,
      None,
      5000,
    )
  {
    Error(client.Invalid(reason)) -> {
      assert string.contains(reason, "256 KiB")
    }
    other ->
      panic as {
        "expected an oversized batch to fail: " <> string.inspect(other)
      }
  }
  // A type that does not offer poll is refused before any request is sent.
  let before = list.length(requests(fake, "events/poll"))
  assert events_wire.poll(
      opened,
      event_descriptor(events, "audit.appended"),
      dynamic.properties([]),
      None,
      None,
      5000,
    )
    |> result.is_error
  assert list.length(requests(fake, "events/poll")) == before
  client.close(opened)
  stop(fake)
}

pub fn an_oversized_or_duplicated_catalogue_is_refused_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let opened = open(fake)
  // A descriptor list far past the 256 KiB budget is refused, not kept.
  let _ = ask(fake, json.object([#("event_catalog_pad", json.int(300_000))]))
  case events_wire.list(opened, 5000) {
    Error(client.Invalid(reason)) -> {
      assert string.contains(reason, "256 KiB")
    }
    other ->
      panic as {
        "expected an oversized catalogue to fail: " <> string.inspect(other)
      }
  }
  // The oversized catalogue is a one-off; clear it before the next case.
  let _ = ask(fake, json.object([#("event_catalog_pad", json.int(0))]))
  // Two descriptors of the same name would make a header binding ambiguous.
  let same_type =
    json.object([
      #("name", json.string("a")),
      #("delivery", json.array(["poll"], json.string)),
      #("inputSchema", json.object([])),
      #("payloadSchema", json.object([])),
    ])
  let _ =
    ask(
      fake,
      json.object([
        #(
          "event_types",
          json.array([same_type, same_type], fn(value) { value }),
        ),
      ]),
    )
  assert events_wire.list(opened, 5000)
    == Error(client.Invalid("events/list listed an event type twice"))
  // A descriptor whose schema is not an object, or whose delivery list
  // repeats or invents a mode, is malformed rather than quietly narrowed.
  let malformed = [
    "{\"name\":\"a\",\"delivery\":[\"poll\"],\"inputSchema\":\"x\",\"payloadSchema\":{}}",
    "{\"name\":\"a\",\"delivery\":[\"poll\"],\"inputSchema\":{},\"payloadSchema\":\"x\"}",
    "{\"name\":\"a\",\"delivery\":[\"poll\",\"poll\"],\"inputSchema\":{},\"payloadSchema\":{}}",
    "{\"name\":\"a\",\"delivery\":[\"carrier-pigeon\"],\"inputSchema\":{},\"payloadSchema\":{}}",
  ]
  list.each(malformed, fn(descriptor) {
    let _ =
      ask(
        fake,
        json.object([
          #(
            "event_types",
            json.array([descriptor], fn(text) { dynamic_json(text) }),
          ),
        ]),
      )
    assert events_wire.list(opened, 5000) |> result.is_error
  })
  client.close(opened)
  stop(fake)
}

pub fn an_occurrence_of_another_event_type_is_refused_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let opened = open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = event_descriptor(events, "email.received")
  let _ = ask(fake, json.object([#("event_mismatch", json.bool(True))]))
  assert events_wire.poll(
      opened,
      descriptor,
      dynamic.properties([]),
      None,
      None,
      5000,
    )
    == Error(client.Invalid(
      "events/poll returned an occurrence of another event type",
    ))
  client.close(opened)
  stop(fake)
}

pub fn a_modern_events_server_has_its_list_changes_watched_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let opened = open(fake)
  let changed = process.new_subject()
  client.on_events_change(opened, fn() { process.send(changed, Nil) })
  let assert Ok(True) =
    decode.run(ask(fake, json.object([#("streams", json.null())])), decode.bool)
  // The listen request opted in to events list changes, and was acknowledged.
  await(
    fn() {
      list.any(requests(fake, "subscriptions/listen"), fn(entry) {
        case entry.message {
          Some(message) ->
            decode.run(
              message,
              decode.at(
                ["params", "notifications", "eventsListChanged"],
                decode.bool,
              ),
            )
            == Ok(True)
          None -> False
        }
      })
    },
    "the listen request did not opt in to events list changes",
    10_000,
  )
  let _ =
    ask(
      fake,
      json.object([
        #(
          "push",
          json.object([
            #("jsonrpc", json.string("2.0")),
            #("method", json.string("notifications/events/list_changed")),
          ]),
        ),
      ]),
    )
  let assert Ok(Nil) = process.receive(changed, 10_000)
  client.close(opened)
  stop(fake)
}

/// The daemon loop must keep polling when there is no session actor or kernel,
/// and a replacement manager must resume from the durable cursor, not null.
pub fn events_manager_resumes_an_idle_subscription_after_restart_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let opened = open(fake)
  let assert Ok(descriptors) = events_wire.list(opened, 5000)
  let descriptor = event_descriptor(descriptors, "email.received")
  let arguments = json_input("{\"region\":\"eu\"}")
  let assert Ok(bootstrap) =
    events_wire.poll(opened, descriptor, arguments, None, None, 5000)
  client.close(opened)

  // Batches reach only sessions where `mcp` is enabled.
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp"])
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  let owner = "idle-events-session"
  let assert Ok(_) =
    conversation.create(
      db,
      session_info.Info(
        owner,
        "events",
        "/tmp",
        "scripted",
        "m",
        albedo_model.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  let scope = storage.new(db, "mcp", events_ledger.tables)
  let assert Ok(_) = inbox.extension_inbox().initialise(scope)
  let assert Ok(_) = events_ledger.initialise(scope)
  let assert Ok(subscription) =
    events_ledger.create(
      scope,
      owner,
      origin.Configured,
      "fake",
      "fingerprint",
      descriptor.name,
      "{\"region\":\"eu\"}",
      None,
      events_wire.Batch(..bootstrap, next_poll_ms: 1),
      events_ledger.default_limits(),
    )
  let config =
    events_config.Config(
      json_input(
        "{\"type\":\"http\",\"url\":\""
        <> fake.url
        <> "\",\"callTimeoutMs\":5000}",
      ),
      json_input("{}"),
      "fingerprint",
      "fingerprint",
    )
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(config) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(first) = events_manager.start_with(host, seams)

  // The first background poll is empty. It must not create any model input.
  await(
    fn() { list.length(requests(fake, "events/poll")) >= 2 },
    "the daemon never polled the idle subscription",
    10_000,
  )
  assert event_inputs(db) == []
  let _ =
    ask(
      fake,
      json.object([
        #(
          "emit_event",
          event_json(
            "{\"eventId\":\"first\",\"name\":\"email.received\",\"timestamp\":\"2026-11-25T15:00:00Z\",\"data\":{\"subject\":\"review posted\"}}",
          ),
        ),
      ]),
    )
  make_due(db, subscription.id)
  await(
    fn() { list.length(event_inputs(db)) == 1 },
    "an occurrence did not reach the session inbox",
    10_000,
  )
  let assert Ok([after_first]) =
    events_ledger.list(scope, owner, origin.Configured)
  let assert [#(kind, delivery), ..] = event_inputs(db)
  assert kind == "event"
  assert delivery == "wait"
  assert after_first.cursor != bootstrap.cursor
  end_manager(first.pid)

  // Keep the same store and fake history, then replace only the poll owner.
  let _ =
    ask(
      fake,
      json.object([
        #(
          "emit_event",
          event_json(
            "{\"eventId\":\"second\",\"name\":\"email.received\",\"timestamp\":\"2026-11-25T15:01:00Z\",\"data\":{\"subject\":\"CI finished\"}}",
          ),
        ),
      ]),
    )
  let sent_before = list.length(requests(fake, "events/poll"))
  make_due(db, subscription.id)
  let assert Ok(second) = events_manager.start_with(host, seams)
  await(
    fn() { list.length(event_inputs(db)) == 2 },
    "the replacement manager did not resume delivery",
    10_000,
  )
  let assert Ok(resumed) =
    requests(fake, "events/poll") |> list.drop(sent_before) |> list.first
  assert field(poll_params(resumed), "cursor", decode.optional(decode.string))
    == after_first.cursor
  assert events_ledger.remove(scope, owner, subscription.id) == Ok(True)
  end_manager(second.pid)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

/// Each start of the manager, as a supervisor's restart is, announces the
/// manager it returns, so whoever wakes it holds the one that runs.
pub fn each_events_manager_start_announces_itself_test() -> Nil {
  let #(db, scope) = events_store([])
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let announced = process.new_subject()
  let start = fn() {
    events_manager.start(
      host,
      fn(_, _) { events_manager.Polling },
      no_editor(),
      process.send(announced, _),
    )
  }
  let assert Ok(first) = start()
  assert process.receive(announced, 0) == Ok(first.data)
  end_manager(first.pid)
  let assert Ok(second) = start()
  use <- albedo_protect.finally(after: fn() {
    end_manager(second.pid)
    let _closed = store.close(db)
    Nil
  })
  assert process.receive(announced, 0) == Ok(second.data)
  assert second.data != first.data
}

/// A worker that does not start in time is killed, not left to poll beside
/// the one the next tick starts.
pub fn events_manager_kills_a_worker_that_does_not_start_in_time_test() -> Nil {
  let #(db, scope) = events_store(["owner"])
  let _ = events_subscribe(scope, "owner", "slow")
  set_next_at(db, "owner", 0)
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(events_config_for("http://127.0.0.1:9/mcp")) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  // No worker ever starts.
  let spawned = process.new_subject()
  let spawn = fn(_run: fn() -> Nil) {
    network_context.spawn(fn() {
      process.send(spawned, process.self())
      process.sleep_forever()
    })
  }
  let assert Ok(manager) = events_manager.start_spawning(host, seams, spawn)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
  })
  let assert Ok(first) = process.receive(spawned, 10_000)
  let first_down = process.monitor(first)
  let killed =
    process.new_selector()
    |> process.select_specific_monitor(first_down, fn(_) { True })
    |> process.select_map(spawned, fn(_) { False })
    |> process.selector_receive(20_000)
  assert killed == Ok(True)
}

/// The resource routes answer and remove only the calling session's own
/// subscriptions, and refuse a server that is not configured before storing
/// anything (the test home configures none).
pub fn the_resource_routes_keep_to_the_calling_session_test() -> Nil {
  let #(db, _) = events_store(["route-owner", "route-other"])
  let scope = storage.new(db, "mcp", resources_ledger.tables)
  let assert Ok(_) = resources_ledger.initialise(scope)
  let assert Ok(_) =
    resources_ledger.subscribe(
      scope,
      "route-owner",
      origin.Configured,
      "docs",
      "file:///a",
    )
  let assert Ok(_) =
    resources_ledger.subscribe(
      scope,
      "route-other",
      origin.Configured,
      "docs",
      "file:///b",
    )
  let context = mcp_owner_support.route_context(db, scope, "route-owner")
  let answer = fn(method: String, fields: List(#(String, json.Json))) {
    resources_rpc.handler(origin.Configured, no_editor())(
      context,
      method,
      args(json.object(fields)),
    )
    |> result.map(fn(value) { args(value) })
  }
  let resource = fn(uri: String) {
    [#("server", json.string("docs")), #("uri", json.string(uri))]
  }
  let assert Ok(listed) = answer("mcp_resources.subscriptions", [])
  let assert Ok([held]) = decode.run(listed, decode.list(decode.dynamic))
  assert field(held, "uri", decode.string) == "file:///a"
  assert field(held, "status", decode.string) == "connecting"
  assert field(held, "detail", decode.optional(decode.string)) == None
  // A name no configured server has is not_found, so the binding asks the
  // editor's route next.
  let assert Error(#("not_found", _)) =
    answer("mcp_resources.subscribe", [
      #("server", json.string("unconfigured")),
      #("uri", json.string("file:///c")),
    ])
  let assert Error(_) =
    answer("mcp_resources.subscribe", [#("server", json.string("docs"))])
  let assert Ok(mine) =
    resources_ledger.list(scope, "route-owner", origin.Configured)
  assert list.length(mine) == 1
  // Another session's subscription is not this one's to remove.
  let assert Ok(other) =
    answer("mcp_resources.unsubscribe", resource("file:///b"))
  assert decode.run(other, decode.bool) == Ok(False)
  let assert Ok(own) =
    answer("mcp_resources.unsubscribe", resource("file:///a"))
  assert decode.run(own, decode.bool) == Ok(True)
  assert resources_ledger.list(scope, "route-other", origin.Configured)
    |> result.map(list.length)
    == Ok(1)
  assert store.close(db) == Ok(Nil)
}

/// A 2026-07-28 HTTP server streams only the list changes a client
/// subscribes to, so the channel it declares is unusable, whether the server
/// is configured or an editor's.
pub fn a_modern_http_channel_is_unusable_from_either_source_test() -> Nil {
  let fake = fake(["--modern", "--channel"])
  let #(db, scope) = events_store([session])
  use <- albedo_protect.finally(after: fn() {
    let _closed = store.close(db)
    stop(fake)
  })
  let seams =
    channels_manager.seams(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      fn(_, _) { channels_manager.Listening },
      no_editor(),
    )
  list.each(["http", "editor_http"], fn(kind) {
    let definition =
      json_input("{\"type\":\"" <> kind <> "\",\"url\":\"" <> fake.url <> "\"}")
    let server =
      channels_config.Server("chat", definition, json_input("{}"), "print")
    let assert Error(channels_manager.Unusable(reason)) =
      seams.open(session, server)
    assert string.contains(reason, "no stream for its channel")
  })
}

/// The resource listener names the session to an editor's server, which is
/// that session's alone, as the channel and Events listeners do.
pub fn a_resource_listener_names_the_session_to_an_editors_server_test() -> Nil {
  let fake = resource_fake()
  let #(db, scope) = events_store([session])
  use <- albedo_protect.finally(after: fn() {
    let _closed = store.close(db)
    stop(fake)
  })
  let seams =
    resources_manager.seams(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      fn(_, _) { channels_manager.Listening },
      no_editor(),
    )
  let assert Ok(opened) =
    seams.open(
      origin.EditorServer("docs", session),
      events_config_for(fake.url),
    )
  opened.close()
  let methods = assert_all_posts_name_session(fake, session, "")
  assert list.contains(methods, "server/discover")
}

/// An editor's server whose definition cannot be opened refuses a channel
/// subscription with why, storing nothing, before the settings are asked
/// whether its name may push.
pub fn an_unusable_editor_server_refuses_a_channel_subscription_test() -> Nil {
  let #(db, _) = events_store(["route-owner"])
  let scope = storage.new(db, "mcp", channels_ledger.tables)
  let assert Ok(_) = channels_ledger.initialise(scope)
  use <- albedo_protect.finally(after: fn() { store.close(db) })
  let chat = editor_mcp.McpServer("chat", "/bin/cat", [], [])
  let editor =
    events_config.Editor(
      fn(_) { Some([editor_mcp.Supplied(chat, "chat-endpoint")]) },
      fn(_) { Error("the workspace cannot be read") },
    )
  let context = mcp_owner_support.route_context(db, scope, "route-owner")
  let assert Error(#("mcp", reason)) =
    channels_rpc.handler(origin.Editor, editor)(
      context,
      "editor_mcp_channels.subscribe",
      args(json.object([#("server", json.string("chat"))])),
    )
  assert string.contains(reason, "the workspace cannot be read")
  assert channels_ledger.list(scope, "route-owner", origin.Editor) == Ok([])
}

/// A storage failure while an unsubscribe looks for the subscription is the
/// route's error, never an answer that the session held none.
pub fn an_unsubscribe_that_cannot_read_storage_fails_test() -> Nil {
  let #(db, scope) = events_store(["route-owner"])
  use <- albedo_protect.finally(after: fn() { store.close(db) })
  let assert Ok(Nil) =
    store_fixture.write(db, "DROP TABLE mcp_event_subscriptions", [])
  let context = mcp_owner_support.route_context(db, scope, "route-owner")
  let handler =
    events_rpc.handler(events_rpc.Served(
      inbox.extension_inbox(),
      deliverable(scope),
      origin.Configured,
      no_editor(),
    ))
  let assert Error(#("mcp", _)) =
    handler(
      context,
      "mcp_events.unsubscribe",
      args(json.object([#("id", json.string("some-id"))])),
    )
  Nil
}

/// A value a test changes while the manager's processes read it, held by a
/// process that ends with the test's.
type Cell(value) {
  Cell(subject: Subject(CellMessage(value)))
}

type CellMessage(value) {
  ReadCell(reply: Subject(value))
  SetCell(value: value)
  /// The test that made the cell ended.
  Ended
}

fn cell(value: value) -> Cell(value) {
  let owner = process.self()
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let subject = process.new_subject()
    process.send(ready, subject)
    hold_cell(subject, process.monitor(owner), value)
  })
  let assert Ok(subject) = process.receive(ready, 5000)
  Cell(subject)
}

fn hold_cell(
  subject: Subject(CellMessage(value)),
  owner: process.Monitor,
  value: value,
) -> Nil {
  let message =
    process.new_selector()
    |> process.select(subject)
    |> process.select_specific_monitor(owner, fn(_) { Ended })
    |> process.selector_receive_forever
  case message {
    ReadCell(reply) -> {
      process.send(reply, value)
      hold_cell(subject, owner, value)
    }
    SetCell(value) -> hold_cell(subject, owner, value)
    Ended -> Nil
  }
}

fn read_cell(cell: Cell(value)) -> value {
  process.call(cell.subject, 5000, ReadCell)
}

fn set_cell(cell: Cell(value), value: value) -> Nil {
  process.send(cell.subject, SetCell(value))
}

/// The fake's catalogue: `email.received` offered by push alone, and
/// `digest.ready` by poll alone.
fn push_and_poll_catalogue(fake: Fake) -> Nil {
  let digest =
    "{\"name\":\"digest.ready\",\"description\":\"digest\",\"delivery\":[\"poll\"],\"inputSchema\":{\"type\":\"object\"},\"payloadSchema\":{\"type\":\"object\"}}"
  let assert Ok([email]) =
    decode.run(
      json_input(json.to_string(email_types("[\"push\"]"))),
      decode.list(decode.dynamic),
    )
  let types =
    json.preprocessed_array([
      albedo_model.encode_value(email),
      dynamic_json(digest),
    ])
  let _ = ask(fake, json.object([#("event_types", types)]))
  Nil
}

fn subscribe_to(
  scope: storage.Storage,
  owner: String,
  source: origin.Source,
  name: String,
) -> events_ledger.Subscription {
  let assert Ok(sub) =
    events_ledger.create(
      scope,
      owner,
      source,
      "fake",
      "fingerprint",
      name,
      "{}",
      None,
      events_wire.Batch([], Some("cursor-0"), False, False, 0),
      events_ledger.default_limits(),
    )
  sub
}

fn held_sub(
  scope: storage.Storage,
  owner: String,
  id: String,
) -> events_ledger.Subscription {
  let assert Ok(Some(sub)) = events_ledger.get(scope, owner, id)
  sub
}

/// An open push stream whose server changed under it, with nothing of its
/// own due, closes and pauses its subscription at the worker's next pass,
/// as a due one is.
pub fn a_stream_whose_server_changed_closes_and_pauses_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = events_store(["owner"])
  let pushed = subscribe_to(scope, "owner", origin.Configured, "email.received")
  let polled = subscribe_to(scope, "owner", origin.Configured, "digest.ready")
  set_next_at(db, "owner", 0)
  let config = cell(events_config_for(fake.url))
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(read_cell(config)) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
    stop(fake)
  })
  assert open_streams(fake, 1)
  // The fake records the request before the worker saves its reply. Wait for
  // that write so it cannot overwrite make_due's change to next_at.
  await(
    fn() { held_sub(scope, "owner", polled.id).next_at > 0 },
    "the worker did not settle the first poll",
    10_000,
  )
  assert requests(fake, "events/poll") != []
  set_cell(
    config,
    events_config.Config(
      ..events_config_for(fake.url),
      fingerprint: "another server",
    ),
  )
  // The poll subscription coming due wakes the worker for a pass.
  make_due(db, polled.id)
  await(
    fn() { held_sub(scope, "owner", pushed.id).status == events_ledger.Paused },
    "the stream's subscription was not paused",
    10_000,
  )
  let assert Some(detail) = held_sub(scope, "owner", pushed.id).detail
  assert string.contains(detail, events_ledger.configuration_changed)
  // The fake finds the stream closed when it next writes to it.
  await(
    fn() {
      emit_email(fake, "evt_after")
      ask(fake, json.object([#("closed_streams", json.null())]))
      == dynamic.int(1)
    },
    "the stream to the changed server stayed open",
    10_000,
  )
}

/// An editor that stops supplying the server between two passes leaves its
/// subscription waiting, never failed: a pass reads the server once, so the
/// pass under way polls with the reading it started with.
pub fn an_editor_that_detaches_between_passes_is_a_detach_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  // Each poll asks for the next one at once, so the next pass follows at
  // the manager's next tick.
  let _ = ask(fake, json.object([#("events_next_poll_ms", json.int(0))]))
  let #(db, scope) = events_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let polled = subscribe_to(scope, "owner", origin.Editor, "digest.ready")
  set_next_at(db, "owner", 0)
  // Each read of the server waits for the test's answer.
  let reads = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) {
        let answer = process.new_subject()
        process.send(reads, #(process.self(), answer))
        process.receive_forever(answer)
      },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
    stop(fake)
  })
  let #(_, first) = process.receive_forever(reads)
  process.send(first, Ok(events_config_for(fake.url)))
  // The server is read again only by the next pass, after this one polled.
  let #(worker, second) = process.receive_forever(reads)
  assert list.length(requests(fake, "events/poll")) == 1
  let ended = process.monitor(worker)
  process.send(second, Error(events_config.Detached))
  // The worker ends with that reading. Only a later worker reads again,
  // once this one is gone; this one reads again only if it went on.
  let went_on =
    process.new_selector()
    |> process.select_specific_monitor(ended, fn(_) { False })
    |> process.select_map(reads, fn(read) { read.0 == worker })
    |> process.selector_receive_forever
  assert !went_on
  let waiting = held_sub(scope, "owner", polled.id)
  assert waiting.detail == Some(events_config.detached)
  assert waiting.failures == 0
  assert waiting.status == events_ledger.Active
}

/// A pair whose editor supplies no server of its name is asked each tick
/// whether it does, which reads only the overlay: its server is not read
/// until it is supplied.
pub fn a_detached_pair_reads_only_whether_its_editor_supplies_the_server_test() -> Nil {
  let #(db, scope) = events_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let polled = subscribe_to(scope, "owner", origin.Editor, "digest.ready")
  set_next_at(db, "owner", 0)
  let asked = cell(0)
  let reads = cell(0)
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) {
        set_cell(asked, read_cell(asked) + 1)
        False
      },
      fn(_) {
        set_cell(reads, read_cell(reads) + 1)
        Error(events_config.Detached)
      },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
  })
  await(
    fn() {
      held_sub(scope, "owner", polled.id).detail == Some(events_config.detached)
      && read_cell(asked) >= 3
    },
    "the manager did not keep asking whether the editor supplies the server",
    10_000,
  )
  assert read_cell(reads) == 0
}

/// An editor's subscription that moved here kept the fingerprint the other
/// daemon's key gave its endpoint, which no endpoint here matches. The move
/// leaves it unbound, saying so, and the first time this daemon's editor
/// supplies a server of that name it binds to it and is polled, never paused.
pub fn a_moved_editor_subscription_binds_on_its_first_attach_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = events_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let moved = subscribe_to(scope, "owner", origin.Editor, "digest.ready")
  let configured =
    subscribe_to(scope, "owner", origin.Configured, "digest.ready")
  let assert Ok(_) =
    storage.query(scope, fn(connection) {
      transfer.adapter().activate(
        sdk_transfer.Activation(["owner"], inbox.extension_inbox(), scope),
        connection,
      )
    })
  let unbound = held_sub(scope, "owner", moved.id)
  assert unbound.fingerprint == events_ledger.unbound
  assert unbound.detail == Some(events_ledger.moved)
  // A configured server's subscription keeps its fingerprint.
  assert held_sub(scope, "owner", configured.id).fingerprint == "fingerprint"
  let assert Ok(_) = events_ledger.remove(scope, "owner", configured.id)
  set_next_at(db, "owner", 0)
  let attached = cell(False)
  let asked = cell(0)
  let here =
    events_config.Config(
      ..events_config_for(fake.url),
      fingerprint: "this daemon's key",
    )
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) {
        set_cell(asked, read_cell(asked) + 1)
        read_cell(attached)
      },
      fn(_) {
        case read_cell(attached) {
          True -> Ok(here)
          False -> Error(events_config.Detached)
        }
      },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
    stop(fake)
  })
  // While no editor supplies it, it keeps saying it waits to bind.
  await(
    fn() { read_cell(asked) >= 2 },
    "the manager did not ask whether the editor supplies the server",
    10_000,
  )
  assert held_sub(scope, "owner", moved.id).detail == Some(events_ledger.moved)
  set_cell(attached, True)
  await(
    fn() { requests(fake, "events/poll") != [] },
    "the moved subscription was not polled once its editor attached",
    10_000,
  )
  let bound = held_sub(scope, "owner", moved.id)
  assert bound.fingerprint == "this daemon's key"
  assert bound.status == events_ledger.Active
  assert bound.failures == 0
}

/// What an editor's server was sent never reaches what its subscription
/// stores, which a move exports: a failure that echoes a header value and a
/// URL query value is kept without them.
pub fn a_failure_echoing_what_the_server_was_sent_is_stored_without_it_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = events_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let polled = subscribe_to(scope, "owner", origin.Editor, "digest.ready")
  set_next_at(db, "owner", 0)
  let header = "header-secret-4567"
  let query = "query-secret-1234"
  let _ =
    ask(
      fake,
      json.object([
        #(
          "event_error",
          json.object([
            #("code", json.int(-32_603)),
            #(
              "message",
              json.string("refused " <> header <> " for key=" <> query),
            ),
          ]),
        ),
      ]),
    )
  let config =
    events_config.Config(
      json_input(
        "{\"type\":\"editor_http\",\"url\":\""
        <> fake.url
        <> "?key="
        <> query
        <> "\"}",
      ),
      json_input("{\"headers\":{\"x-api-key\":\"" <> header <> "\"}}"),
      "fingerprint",
      "fingerprint",
    )
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(config) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
    stop(fake)
  })
  await(
    fn() { held_sub(scope, "owner", polled.id).failures > 0 },
    "the refused poll was not recorded",
    10_000,
  )
  assert requests(fake, "events/poll") != []
  let assert Ok([stored]) =
    store_fixture.read(
      db,
      "SELECT coalesce(detail,'')||fingerprint||arguments||coalesce(cursor,'')||coalesce(pending,'') FROM mcp_editor_event_subscriptions WHERE id=?",
      [sqlight.text(polled.id)],
      decode.field(0, decode.string, decode.success),
    )
  assert string.contains(stored, "refused")
  assert !string.contains(stored, header)
  assert !string.contains(stored, query)
  let assert Ok(letters) =
    store_fixture.read(
      db,
      "SELECT body FROM mail WHERE recipient='owner'",
      [],
      decode.field(0, decode.string, decode.success),
    )
  assert !list.any(letters, fn(body) {
    string.contains(body, header) || string.contains(body, query)
  })
}

/// A stream left unread while its filter decides, on a connection whose
/// server definition changed under it (a rotated header, a new URL), closes
/// at the worker's next pass with that connection, though nothing of it is
/// due; a healthy stream beside it closes too and opens again at once.
pub fn a_stream_on_a_replaced_connection_closes_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = events_store(["owner"])
  let pushed = subscribe_to(scope, "owner", origin.Configured, "email.received")
  let assert Ok(_) =
    events_ledger.set_filter(scope, "owner", pushed.id, Some("filter"))
  // Beside it, a healthy stream without a filter.
  let _unfiltered = events_subscribe(scope, "owner", "unfiltered")
  set_next_at(db, "owner", 0)
  // Heartbeats a quarter second apart let the fake find a closed stream
  // without more occurrences, which an unread stream would take until its
  // intake bound breaks it.
  let _ = ask(fake, json.object([#("event_heartbeat_ms", json.int(250))]))
  let config = cell(events_config_for(fake.url))
  let frames = process.new_subject()
  let readers = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) {
        process.send(readers, process.self())
        Ok(read_cell(config))
      },
      fn(_, _) { events_manager.Polling },
      fn(_, name, _) {
        process.send(frames, name)
        Ok(Nil)
      },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
    stop(fake)
  })
  assert open_streams(fake, 2)
  emit_email(fake, "evt_held")
  // The batch waits for the kernel's decision, so the worker reads its
  // subscriptions again each second with nothing due.
  let assert Ok("mcp_event_batch") = process.receive(frames, 10_000)
  let assert Ok(worker) = process.receive(readers, 10_000)
  let clients = list.map(connections_of(worker, manager.pid), process.monitor)
  assert clients != []
  set_cell(
    config,
    events_config.Config(
      ..events_config_for(fake.url),
      connection: "a rotated header",
    ),
  )
  assert streams_closed(fake, 2)
  // The connection closes with its streams, not when the decision commits.
  list.each(clients, fn(client) {
    let assert Ok(Nil) =
      process.new_selector()
      |> process.select_specific_monitor(client, fn(_) { Nil })
      |> process.selector_receive(10_000)
      as "the replaced connection stayed open"
  })
  // The healthy stream opens again over the replacing connection at once;
  // the deciding one waits for its decision.
  assert open_streams(fake, 1)
}

/// A healthy push stream on a connection whose definition changed, as a
/// rotated header value changes it, opens again at once over the connection
/// that replaces it, though its subscription is not due for three
/// heartbeats: an event sent after the old connection closed is delivered.
pub fn a_push_stream_opens_again_at_once_over_a_replaced_connection_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = events_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let _pushed = subscribe_to(scope, "owner", origin.Editor, "email.received")
  set_next_at(db, "owner", 0)
  // Heartbeats ten seconds apart leave the stream's subscription undue for
  // thirty.
  let _ = ask(fake, json.object([#("event_heartbeat_ms", json.int(10_000))]))
  let config = cell(events_config_for(fake.url))
  let readers = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) {
        process.send(readers, process.self())
        Ok(read_cell(config))
      },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
    stop(fake)
  })
  assert open_streams(fake, 1)
  let assert Ok(worker) = process.receive(readers, 10_000)
  let clients = list.map(connections_of(worker, manager.pid), process.monitor)
  assert clients != []
  let before = letters(db, "owner")
  set_cell(
    config,
    events_config.Config(
      ..events_config_for(fake.url),
      connection: "a rotated header",
    ),
  )
  events_manager.editor_changed(manager.data, "owner")
  list.each(clients, fn(client) {
    let assert Ok(Nil) =
      process.new_selector()
      |> process.select_specific_monitor(client, fn(_) { Nil })
      |> process.selector_receive(10_000)
      as "the replaced connection stayed open"
  })
  emit_email(fake, "evt_after_rotation")
  await(
    fn() { letters(db, "owner") > before },
    "the event sent after the rotation was not delivered",
    5000,
  )
}

/// An editor's subscription whose worker ended while the editor did not
/// supply its server starts again as soon as the editor supplies it again,
/// though it is not due: it no longer says it waits, and an event sent then
/// is delivered.
pub fn a_reattached_editor_server_starts_its_subscriptions_again_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = events_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let pushed = subscribe_to(scope, "owner", origin.Editor, "email.received")
  set_next_at(db, "owner", 0)
  let _ = ask(fake, json.object([#("event_heartbeat_ms", json.int(10_000))]))
  let supplied = cell(True)
  let readers = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { read_cell(supplied) },
      fn(_) {
        process.send(readers, process.self())
        case read_cell(supplied) {
          True -> Ok(events_config_for(fake.url))
          False -> Error(events_config.Detached)
        }
      },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
    stop(fake)
  })
  assert open_streams(fake, 1)
  let assert Ok(worker) = process.receive(readers, 10_000)
  let ended = process.monitor(worker)
  set_cell(supplied, False)
  events_manager.editor_changed(manager.data, "owner")
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(ended, fn(_) { Nil })
    |> process.selector_receive(10_000)
    as "the worker went on without its server"
  assert held_sub(scope, "owner", pushed.id).detail
    == Some(events_config.detached)
  let before = letters(db, "owner")
  set_cell(supplied, True)
  events_manager.editor_changed(manager.data, "owner")
  await(
    fn() { held_sub(scope, "owner", pushed.id).detail == None },
    "the subscription still says it waits for the editor",
    5000,
  )
  emit_email(fake, "evt_after_reattach")
  await(
    fn() { letters(db, "owner") > before },
    "the event sent after the reattach was not delivered",
    5000,
  )
}

/// A subscription whose batch waits for its filter's decision, and is due
/// for nothing, pauses at the worker's next pass once its server changed.
pub fn a_deciding_subscription_whose_server_changed_pauses_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = events_store(["owner"])
  let pushed = subscribe_to(scope, "owner", origin.Configured, "email.received")
  let assert Ok(_) =
    events_ledger.set_filter(scope, "owner", pushed.id, Some("filter"))
  set_next_at(db, "owner", 0)
  let _ = ask(fake, json.object([#("event_heartbeat_ms", json.int(250))]))
  let config = cell(events_config_for(fake.url))
  let frames = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(read_cell(config)) },
      fn(_, _) { events_manager.Polling },
      fn(_, name, _) {
        process.send(frames, name)
        Ok(Nil)
      },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
    stop(fake)
  })
  assert open_streams(fake, 1)
  emit_email(fake, "evt_held")
  let assert Ok("mcp_event_batch") = process.receive(frames, 10_000)
  set_cell(config, events_config_for_server(fake.url, "another server"))
  // The pass that pauses it closes its stream after.
  assert streams_closed(fake, 1)
  let paused = held_sub(scope, "owner", pushed.id)
  assert paused.status == events_ledger.Paused
  let assert Some(detail) = paused.detail
  assert string.contains(detail, events_ledger.configuration_changed)
}

/// An editor that replaces a server under the same name wakes the pair's
/// worker at once: the stream to the old server pauses and closes long
/// before anything of it is due.
pub fn a_replaced_editor_server_stops_its_stream_at_once_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = events_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let pushed = subscribe_to(scope, "owner", origin.Editor, "email.received")
  set_next_at(db, "owner", 0)
  // Heartbeats keep the stream's subscription from coming due, and let the
  // fake find the stream closed.
  let _ = ask(fake, json.object([#("event_heartbeat_ms", json.int(250))]))
  let config = cell(events_config_for(fake.url))
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(read_cell(config)) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
    stop(fake)
  })
  assert open_streams(fake, 1)
  set_cell(config, events_config_for_server(fake.url, "another server"))
  events_manager.editor_changed(manager.data, "owner")
  assert streams_closed(fake, 1)
  let paused = held_sub(scope, "owner", pushed.id)
  assert paused.status == events_ledger.Paused
}

/// A subscription that becomes active while its editor supplies no server of
/// its name, as one resumed then, says it waits for the editor at the next
/// tick, though its pair already said so.
pub fn a_subscription_active_again_while_its_editor_is_away_waits_test() -> Nil {
  let #(db, scope) = events_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let waiting = subscribe_to(scope, "owner", origin.Editor, "digest.ready")
  let resumed = subscribe_to(scope, "owner", origin.Editor, "email.received")
  let assert Ok(_) =
    events_ledger.fail(
      scope,
      inbox.extension_inbox(),
      resumed,
      client.Invalid("paused by the test"),
    )
  set_next_at(db, "owner", 0)
  let asked = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) {
        process.send(asked, Nil)
        False
      },
      fn(_) { Error(events_config.Detached) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
  })
  // The first tick marks the pair; the second begins after it did.
  ticks(asked, 2)
  assert held_sub(scope, "owner", waiting.id).detail
    == Some(events_config.detached)
  let assert Ok(_) =
    events_ledger.resume(scope, "owner", resumed.id, "fingerprint")
  assert held_sub(scope, "owner", resumed.id).detail == None
  ticks(asked, 2)
  assert held_sub(scope, "owner", resumed.id).detail
    == Some(events_config.detached)
}

/// Waits for the manager to ask `count` times whether the editor supplies
/// the server, once a tick.
fn ticks(asked: Subject(Nil), count: Int) -> Nil {
  case count {
    0 -> Nil
    _ -> {
      let assert Ok(Nil) = process.receive(asked, 10_000)
        as "the manager stopped asking"
      ticks(asked, count - 1)
    }
  }
}

/// `events_config_for` a server saved as `fingerprint`, behind a connection
/// of its own.
fn events_config_for_server(
  url: String,
  fingerprint: String,
) -> events_config.Config {
  events_config.Config(
    ..events_config_for(url),
    fingerprint: fingerprint,
    connection: fingerprint,
  )
}

/// Whether the fake has seen `count` push streams closed, waiting for them.
fn streams_closed(fake: Fake, count: Int) -> Bool {
  ask(fake, json.object([#("closed_streams", json.int(count))]))
  == dynamic.bool(True)
}

type ProcessItem {
  MonitoredBy
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: ProcessItem) -> #(ProcessItem, List(Pid))

/// The clients of the connections `worker` holds, which monitor it as their
/// owner, leaving out the manager and the test.
fn connections_of(worker: Pid, manager: Pid) -> List(Pid) {
  let #(_, watchers) = process_info(worker, MonitoredBy)
  list.filter(watchers, fn(pid) { pid != manager && pid != process.self() })
}

/// The deliverable check the MCP extension supplies.
fn deliverable(scope: storage.Storage) -> events_ledger.Deliverable {
  fn(connection, session, source) {
    selection.deliverable_in(
      scope,
      connection,
      session,
      origin.extension(source),
    )
  }
}

/// A daemon whose sessions have no editor.
fn no_editor() -> events_config.Editor {
  events_config.Editor(editor_mcp.no_servers(), fn(_) {
    Error("no editor in this test")
  })
}

/// The editor's resource route stores a subscription to a server the
/// session's editor supplies while the session takes only `editor-mcp`, and
/// its updates reach the session; each route answers not_found for a name
/// only the other source has, so the binding asks the other.
pub fn the_editor_route_keeps_subscriptions_to_the_editors_servers_test() -> Nil {
  let #(db, _) = events_store(["route-owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let scope = storage.new(db, "mcp", resources_ledger.tables)
  let assert Ok(_) = resources_ledger.initialise(scope)
  let context = mcp_owner_support.route_context(db, scope, "route-owner")
  let docs = editor_mcp.McpServer("docs", "/bin/cat", [], [])
  let editor =
    events_config.Editor(
      fn(session) {
        case session {
          "route-owner" -> Some([editor_mcp.Supplied(docs, "docs-endpoint")])
          _ -> None
        }
      },
      fn(_) { Ok("/tmp") },
    )
  let call = fn(source, method, server) {
    let fields = [
      #("server", json.string(server)),
      #("uri", json.string("file:///a")),
    ]
    resources_rpc.handler(source, editor)(
      context,
      method,
      args(json.object(fields)),
    )
  }
  let assert Ok(stored) =
    call(origin.Editor, "editor_mcp_resources.subscribe", "docs")
  assert field(args(stored), "origin", decode.string) == "editor"
  let assert Error(#("not_found", _)) =
    call(origin.Configured, "mcp_resources.subscribe", "docs")
  let assert Error(#("not_found", _)) =
    call(origin.Editor, "editor_mcp_resources.subscribe", "other")
  let assert Ok([held]) =
    resources_ledger.list(scope, "route-owner", origin.Editor)
  assert held.server == "docs"
  assert resources_ledger.post(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      origin.EditorServer("docs", "route-owner"),
      "file:///a",
    )
    == Ok(1)
  assert store.close(db) == Ok(Nil)
}

/// A store with one idle session for each owner.
fn events_store(owners: List(String)) -> #(store.Store, storage.Storage) {
  // Batches reach only sessions where `mcp` is enabled.
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp"])
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  list.each(owners, fn(owner) {
    let assert Ok(_) =
      conversation.create(
        db,
        session_info.Info(
          owner,
          "events",
          "/tmp",
          "scripted",
          "m",
          albedo_model.Responses,
          session_info.Idle,
          None,
          None,
          None,
          False,
          None,
          None,
          None,
        ),
      )
  })
  let scope = storage.new(db, "mcp", events_ledger.tables)
  let assert Ok(_) = inbox.extension_inbox().initialise(scope)
  let assert Ok(_) = events_ledger.initialise(scope)
  #(db, scope)
}

/// One subscription to the fake's `email.received`; `who` tells its polls
/// apart in the fake's log.
fn events_subscribe(
  scope: storage.Storage,
  owner: String,
  who: String,
) -> events_ledger.Subscription {
  let assert Ok(subscription) =
    events_ledger.create(
      scope,
      owner,
      origin.Configured,
      "fake",
      "fingerprint",
      "email.received",
      "{\"region\":\"eu\",\"who\":\"" <> who <> "\"}",
      None,
      events_wire.Batch([], Some("cursor-0"), False, False, 1),
      events_ledger.default_limits(),
    )
  subscription
}

fn events_config_for(url: String) -> events_config.Config {
  events_config.Config(
    json_input(
      "{\"type\":\"http\",\"url\":\"" <> url <> "\",\"callTimeoutMs\":5000}",
    ),
    json_input("{}"),
    "fingerprint",
    "fingerprint",
  )
}

/// Makes `owner`'s subscriptions of both sources due at `at`.
fn set_next_at(db: store.Store, owner: String, at: Int) -> Nil {
  list.each(event_tables, fn(table) {
    let assert Ok(_) =
      store_fixture.write(
        db,
        "UPDATE " <> table <> " SET next_at=? WHERE session=?",
        [sqlight.int(at), sqlight.text(owner)],
      )
  })
}

/// The configured servers' Events subscriptions, and editors'.
const event_tables = [
  "mcp_event_subscriptions", "mcp_editor_event_subscriptions",
]

fn received(subject: Subject(String), found: List(String)) -> List(String) {
  case process.receive(subject, 0) {
    Ok(value) -> received(subject, [value, ..found])
    Error(Nil) -> found
  }
}

/// The owner of each poll the fake received, oldest first.
fn poll_owners(fake: Fake) -> List(String) {
  list.map(requests(fake, "events/poll"), fn(entry) {
    poll_params(entry)
    |> field("arguments", decode.dynamic)
    |> field("who", decode.string)
    |> string.slice(0, 2)
  })
}

/// A worker used to wake every second for every pair, due or not, and a
/// closed session kept its worker, its rows and its share of the limits.
pub fn events_manager_ends_a_closed_session_and_leaves_idle_ones_alone_test() -> Nil {
  let #(db, scope) = events_store(["closed", "disabled", "quiet"])
  let _ = events_subscribe(scope, "closed", "closed")
  let disabled = events_subscribe(scope, "disabled", "disabled")
  let _ = events_subscribe(scope, "quiet", "quiet")
  set_next_at(db, "closed", 0)
  set_next_at(db, "disabled", 0)
  set_next_at(db, "quiet", albedo_clock.system_ms() + 600_000)
  let asked = process.new_subject()
  let config_reads = process.new_subject()
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(server) {
        process.send(config_reads, server.server)
        Error(events_config.Unusable("no server in this test"))
      },
      fn(owner, _) {
        process.send(asked, owner)
        case owner {
          "closed" -> events_manager.Ended
          "disabled" -> events_manager.Suspended
          _ -> events_manager.Polling
        }
      },
      fn(_, _, _) { Ok(Nil) },
    )
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  await(
    fn() { events_ledger.list(scope, "closed", origin.Configured) == Ok([]) },
    "a closed session kept its subscriptions",
    5000,
  )
  // nolint: albedo_test_sleep -- Timer window exercising periodic subscription sweep cadence.
  process.sleep(3000)
  let asked = received(asked, [])
  let times = fn(owner) { list.count(asked, fn(name) { name == owner }) }
  // Each is asked by the first sweep; only a due pair is asked again, and a
  // suspended one not again within the minute.
  assert times("quiet") <= 1
  assert times("disabled") <= 2
  assert received(config_reads, []) == []
  assert events_ledger.list(scope, "disabled", origin.Configured)
    == Ok([events_ledger.Subscription(..disabled, next_at: 0)])
  end_manager(manager.pid)
  assert store.close(db) == Ok(Nil)
}

/// A pair held its lease for all of its due subscriptions, so nine pairs on
/// a slow server left the ninth waiting for every poll of the other eight.
pub fn events_manager_shares_leases_between_pairs_poll_by_poll_test() -> Nil {
  let fake =
    events_fake(["--events-page-size", "5", "--events-poll-delay", "0.3"])
  let owners = ["s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9"]
  let #(db, scope) = events_store(owners)
  list.each(owners, fn(owner) {
    list.each(["a", "b", "c"], fn(k) {
      events_subscribe(scope, owner, owner <> k)
    })
    set_next_at(db, owner, 0)
  })
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(events_config_for(fake.url)) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  await(
    fn() { list.length(requests(fake, "events/poll")) >= 27 },
    "the due subscriptions were not all polled",
    20_000,
  )
  // Holding the lease for a whole pair puts the ninth pair's first poll
  // after the other eight pairs' 24.
  let early = poll_owners(fake) |> list.take(18) |> list.unique
  assert list.length(early) == 9
  end_manager(manager.pid)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

/// An editor's server its editor does not supply has no worker: its
/// subscription says why without counting a failure, and once the editor
/// supplies the server again it is polled from its saved cursor.
pub fn an_editor_servers_subscription_waits_for_its_editor_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let #(db, scope) = events_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let assert Ok(_) =
    events_ledger.create(
      scope,
      "owner",
      origin.Editor,
      "fake",
      "fingerprint",
      "email.received",
      "{\"region\":\"eu\",\"who\":\"owner\"}",
      None,
      events_wire.Batch([], Some("cursor-0"), False, False, 1),
      events_ledger.default_limits(),
    )
  set_next_at(db, "owner", 0)
  let supplied = cell(False)
  let asked = cell(0)
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) {
        set_cell(asked, read_cell(asked) + 1)
        read_cell(supplied)
      },
      fn(server) {
        case server, read_cell(supplied) {
          origin.EditorServer("fake", "owner"), True ->
            Ok(events_config_for(fake.url))
          _, _ -> Error(events_config.Detached)
        }
      },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    end_manager(manager.pid)
    let _closed = store.close(db)
    stop(fake)
  })
  let held = fn() {
    let assert Ok([sub]) = events_ledger.list(scope, "owner", origin.Editor)
    sub
  }
  await(
    fn() { held().detail == Some(events_config.detached) },
    "the subscription did not say it waits for its editor",
    5000,
  )
  // Two more ticks ask after it, and neither counts a failure.
  let marked = read_cell(asked)
  await(
    fn() { read_cell(asked) >= marked + 2 },
    "the manager stopped asking whether the editor supplies the server",
    5000,
  )
  let waiting = held()
  assert waiting.failures == 0
  assert waiting.status == events_ledger.Active
  assert requests(fake, "events/poll") == []
  set_cell(supplied, True)
  await(
    fn() { requests(fake, "events/poll") != [] },
    "the subscription was not polled once its editor supplied the server",
    10_000,
  )
  let assert [first, ..] = requests(fake, "events/poll")
  assert field(poll_params(first), "cursor", decode.optional(decode.string))
    == Some("cursor-0")
}

/// A HeaderMismatch refusal was retried with the same stale descriptor until
/// the server happened to announce a list change.
/// A poll refused because the listed event types are out of date lists them
/// again and asks once more: a changed mirrored header (HeaderMismatch), or a
/// type the extension says to rediscover, removed (NotFound) or changed in
/// place (Unsupported).
pub fn a_poll_refused_for_stale_event_types_lists_them_again_and_asks_once_more_test() -> Nil {
  list.each(
    [
      #(-32_020, "Header mismatch: Mcp-Param-Region"),
      #(-32_023, "NotFound"),
      #(-32_026, "Unsupported"),
    ],
    fn(refusal) { relisted_after(refusal.0, refusal.1) },
  )
}

fn relisted_after(code: Int, message: String) -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let #(db, scope) = events_store(["owner"])
  let _ = events_subscribe(scope, "owner", "owner")
  set_next_at(db, "owner", 0)
  let _ =
    ask(
      fake,
      json.object([
        #(
          "event_error",
          json.object([
            #("code", json.int(code)),
            #("message", json.string(message)),
          ]),
        ),
      ]),
    )
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(events_config_for(fake.url)) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  await(
    fn() { list.length(requests(fake, "events/poll")) >= 2 },
    "the refused poll was not asked again",
    10_000,
  )
  assert list.length(requests(fake, "events/list")) == 2
  await(
    fn() {
      case events_ledger.list(scope, "owner", origin.Configured) {
        Ok([sub]) -> sub.next_at > 0
        _ -> False
      }
    },
    "the second poll was not accepted",
    5000,
  )
  let assert Ok([sub]) = events_ledger.list(scope, "owner", origin.Configured)
  assert sub.failures == 0
  assert sub.detail == None
  end_manager(manager.pid)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

fn event_inputs(db: store.Store) -> List(#(String, String)) {
  let decoder = {
    use kind <- decode.field(0, decode.string)
    use delivery <- decode.field(1, decode.string)
    decode.success(#(kind, delivery))
  }
  let assert Ok(rows) =
    store_fixture.read(
      db,
      "SELECT kind,deliver FROM mail WHERE recipient='idle-events-session' ORDER BY position",
      [],
      decoder,
    )
  rows
}

fn make_due(db: store.Store, id: String) -> Nil {
  list.each(event_tables, fn(table) {
    let assert Ok(_) =
      store_fixture.write(
        db,
        "UPDATE " <> table <> " SET next_at=0 WHERE id=?",
        [
          sqlight.text(id),
        ],
      )
  })
}

fn end_manager(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.unlink(pid)
  process.kill(pid)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  Nil
}

fn event_json(text: String) -> json.Json {
  albedo_model.encode_value(json_input(text))
}

/// Events names schemas as JSON Schema, whose boolean forms are valid too.
pub fn boolean_event_schemas_are_preserved_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let _ =
    ask(
      fake,
      json.object([
        #(
          "event_types",
          event_json(
            "[{\"name\":\"accept\",\"delivery\":[\"poll\"],\"inputSchema\":true,\"payloadSchema\":false},{\"name\":\"refuse\",\"delivery\":[\"poll\"],\"inputSchema\":false,\"payloadSchema\":true}]",
          ),
        ),
      ]),
    )
  let opened = open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let accept = event_descriptor(events, "accept")
  let refuse = event_descriptor(events, "refuse")
  assert decode.run(accept.input_schema, decode.bool) == Ok(True)
  assert decode.run(accept.payload_schema, decode.bool) == Ok(False)
  assert decode.run(refuse.input_schema, decode.bool) == Ok(False)
  assert decode.run(refuse.payload_schema, decode.bool) == Ok(True)
  client.close(opened)
  stop(fake)
}

/// A burst must retain one invalidation, and rearming must accept a later one.
/// A ping on the same stream proves the earlier notifications were processed.
pub fn event_list_change_bursts_are_coalesced_until_rearmed_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let opened = open(fake)
  let changed = process.new_subject()
  client.on_events_change(opened, fn() { process.send(changed, Nil) })
  let assert Ok(True) =
    decode.run(ask(fake, json.object([#("streams", json.null())])), decode.bool)
  let notification =
    json.object([
      #("jsonrpc", json.string("2.0")),
      #("method", json.string("notifications/events/list_changed")),
    ])
  let burst = fn(marker: String) {
    let _ = ask(fake, json.object([#("push", notification)]))
    let _ = ask(fake, json.object([#("push", notification)]))
    let _ =
      ask(
        fake,
        json.object([
          #(
            "push",
            json.object([
              #("jsonrpc", json.string("2.0")),
              #("id", json.string(marker)),
              #("method", json.string("ping")),
            ]),
          ),
        ]),
      )
    let answered = ask(fake, json.object([#("answer", json.string(marker))]))
    assert field(answered, "id", decode.string) == marker
    assert process.receive(changed, 0) == Ok(Nil)
    assert process.receive(changed, 0) == Error(Nil)
  }
  burst("events-before-refresh")
  client.on_events_change(opened, fn() { process.send(changed, Nil) })
  burst("events-after-rearm")
  client.close(opened)
  stop(fake)
}

// --- Filter routes and the daemon's frame posting ---------------------------

/// A route's arguments, as the kernel sends them.
fn args(value: json.Json) -> Dynamic {
  json_input(json.to_string(value))
}

/// The frame's nonce, as the kernel reads it.
fn frame_nonce(payload: json.Json) -> String {
  let assert Ok(nonce) =
    decode.run(
      json_input(json.to_string(payload)),
      decode.at(["nonce"], decode.string),
    )
  nonce
}

/// The `mcp_event_batch` payload the kernel would receive for `payload`.
fn frame_events(payload: json.Json) -> List(String) {
  let assert Ok(ids) =
    decode.run(
      json_input(json.to_string(payload)),
      decode.at(["events"], decode.list(decode.at(["eventId"], decode.string))),
    )
  ids
}

/// The filter routes save and clear a source, refuse a decision with nothing
/// held, and report the held batch's state.
pub fn the_filter_routes_carry_a_subscription_through_its_decisions_test() -> Nil {
  let #(db, scope) = events_store(["route-owner"])
  let sub = events_subscribe(scope, "route-owner", "route")
  let context = mcp_owner_support.route_context(db, scope, "route-owner")
  let route =
    events_rpc.handler(events_rpc.Served(
      inbox.extension_inbox(),
      deliverable(scope),
      origin.Configured,
      no_editor(),
    ))
  let answer = fn(method: String, fields: List(#(String, json.Json))) {
    let assert Ok(value) = route(context, method, args(json.object(fields)))
    args(value)
  }
  let decide = fn(nonce: String, keep: List(String)) {
    [
      #("id", json.string(sub.id)),
      #("nonce", json.string(nonce)),
      #("keep", json.array(keep, json.string)),
    ]
  }
  // A decision needs a held batch, so it fails before any poll is filtered.
  assert result.is_error(route(
    context,
    "mcp_events.decide",
    args(json.object(decide("none", []))),
  ))
  let filtered =
    answer("mcp_events.set_filter", [
      #("id", json.string(sub.id)),
      #("source", json.string("def keep(event): return True")),
    ])
  assert field(filtered, "filtered", decode.bool)
  assert field(filtered, "filter", decode.optional(decode.string))
    == Some("def keep(event): return True")
  assert field(filtered, "status", decode.string) == "active"
  let assert Ok(Some(subscription)) =
    events_ledger.get(scope, "route-owner", sub.id)
  let assert Ok(events_ledger.Dispatch(payload)) =
    events_ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      subscription,
      events_wire.Batch(
        [
          events_wire.Occurrence(
            "kept",
            "email.received",
            "2026-11-25T12:00:00Z",
            args(json.object([#("subject", json.string("hi"))])),
          ),
          events_wire.Occurrence(
            "dropped",
            "email.received",
            "2026-11-25T12:01:00Z",
            args(json.object([#("subject", json.string("no"))])),
          ),
        ],
        Some("next"),
        False,
        False,
        10_000,
      ),
    )
  assert frame_events(payload) == ["kept", "dropped"]
  // The nonce of another batch is refused, the held one is kept.
  assert result.is_error(route(
    context,
    "mcp_events.decide",
    args(json.object(decide("another", []))),
  ))
  let decided =
    answer("mcp_events.decide", decide(frame_nonce(payload), ["kept"]))
  assert field(decided, "cursor", decode.optional(decode.string))
    == Some("next")
  let cleared =
    answer("mcp_events.clear_filter", [#("id", json.string(sub.id))])
  assert !field(cleared, "filtered", decode.bool)
  assert is_null(field(cleared, "filter", decode.dynamic))
  // A loss reported after the clear is a late answer: nothing pauses.
  let late =
    answer("mcp_events.filter_lost", [
      #("id", json.string(sub.id)),
      #("reason", json.string("no filter installed in this kernel")),
    ])
  assert field(late, "status", decode.string) == "active"
  // Losing an installed filter pauses the subscription and says why.
  let _ =
    answer("mcp_events.set_filter", [
      #("id", json.string(sub.id)),
      #("source", json.string("def keep(event): return True")),
    ])
  let lost =
    answer("mcp_events.filter_lost", [
      #("id", json.string(sub.id)),
      #("reason", json.string("kernel restarted")),
    ])
  assert field(lost, "status", decode.string) == "paused"
  assert field(lost, "detail", decode.optional(decode.string))
    == Some("event filter lost: kernel restarted")
  assert store.close(db) == Ok(Nil)
}

/// A filtered poll posts its frame instead of a letter, and a session whose
/// kernel cannot be attached has its subscription retried through the ledger's
/// backoff, not paused: the kernel, not the daemon's inability to reach one,
/// decides whether a filter is lost.
pub fn events_manager_posts_a_filtered_batch_and_retries_a_kernelless_one_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let #(db, scope) = events_store(["filtered", "kernelless"])
  let filtered = events_subscribe(scope, "filtered", "filtered")
  let kernelless = events_subscribe(scope, "kernelless", "kernelless")
  list.each([filtered, kernelless], fn(sub) {
    let assert Ok(_) =
      events_ledger.set_filter(scope, sub.session, sub.id, Some("filter"))
    set_next_at(db, sub.session, 0)
  })
  let _ =
    ask(
      fake,
      json.object([
        #(
          "emit_event",
          event_json(
            "{\"eventId\":\"first\",\"name\":\"email.received\",\"timestamp\":\"2026-11-25T15:00:00Z\",\"data\":{\"subject\":\"review posted\"}}",
          ),
        ),
      ]),
    )
  let frames = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(events_config_for(fake.url)) },
      fn(_, _) { events_manager.Polling },
      // The two sessions' workers post in either order, so only the frame
      // the kernel took is collected.
      fn(owner, name, payload) {
        case owner {
          "filtered" -> {
            process.send(frames, #(name, payload))
            Ok(Nil)
          }
          _ -> Error("the session has no kernel")
        }
      },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  let assert Ok(#(name, payload)) = process.receive(frames, 20_000)
  assert name == "mcp_event_batch"
  assert frame_events(payload) == ["first"]
  // The held batch keeps its cursor until the kernel decides.
  let assert Ok([held]) =
    events_ledger.list(scope, "filtered", origin.Configured)
  assert held.cursor == Some("cursor-0")
  assert held.pending == Some(json.to_string(payload))
  await(
    fn() {
      case events_ledger.list(scope, "kernelless", origin.Configured) {
        Ok([sub]) -> sub.failures >= 1
        _ -> False
      }
    },
    "a subscription whose kernel could not be attached was not retried",
    10_000,
  )
  // A kernel that could not be attached is transient: the subscription stays
  // active with a backoff, so the held batch is retried rather than lost.
  let assert Ok([retried]) =
    events_ledger.list(scope, "kernelless", origin.Configured)
  assert retried.status == events_ledger.Active
  assert retried.pending != None
  assert retried.detail
    == Some("the kernel could not take the batch: the session has no kernel")
  assert retried.next_at > albedo_clock.system_ms()
  // Neither subscription is told; the other waits for its decision.
  assert notices(db, "kernelless") == []
  assert notices(db, "filtered") == []
  end_manager(manager.pid)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

/// One session's notice letters: their display line and body.
fn notices(db: store.Store, owner: String) -> List(#(String, String)) {
  let decoder = {
    use display <- decode.field(0, decode.optional(decode.string))
    use body <- decode.field(1, decode.string)
    decode.success(#(option.unwrap(display, ""), body))
  }
  let assert Ok(rows) =
    store_fixture.read(
      db,
      "SELECT display,body FROM mail WHERE recipient=? AND kind='event' ORDER BY position",
      [sqlight.text(owner)],
      decoder,
    )
  rows
}

// Push delivery (ext-events `beta/events/events.mdx` at c77b843, "Push-Based
// Delivery"): one `events/stream` request held per subscription. Defects: a
// stream request without `Mcp-Name`, its mirrored `Mcp-Param-*` header, the
// per-request extension declaration, or the subscription's cursor; a request
// that carries `maxEvents` or times out like an ordinary call; an occurrence
// read before its `active`, with the wrong cursor, or routed to another
// subscription; a refusal that loses the server's code; `terminated`, the
// final result, or a recoverable `error` read as the wrong ending; a closed
// stream left open on the server, or cancelled with a notification HTTP has
// no use for. The manager: a push type polled instead; an occurrence
// delivered twice or not at all across a reconnect; a reconnect that starts
// from null instead of the saved cursor; a silent stream never declared dead;
// a `terminated` Forbidden that does not pause the subscription. Intake: a
// stream that sends faster than it is read, or one message over 256 KiB,
// left open; a stream whose connection died waiting for its heartbeat
// deadline. Withdrawn types: a NotFound or Unsupported end paused instead of
// listed again, a reopen from null instead of the saved cursor, a second
// withdrawal without an occurrence followed round again, a type no longer
// listed not paused; a type without replay reopened from a stale cursor.

/// The fake's catalogue with `email.received` offered by push and poll, its
/// `region` argument mirrored into a header.
fn push_catalogue(fake: Fake) -> Nil {
  catalogue(fake, "[\"push\",\"poll\"]")
}

/// The fake's catalogue with `email.received` offered by the modes in
/// `delivery`, a JSON array.
fn catalogue(fake: Fake, delivery: String) -> Nil {
  let _ = ask(fake, json.object([#("event_types", email_types(delivery))]))
  Nil
}

/// A catalogue of `email.received` alone, offered by the modes in
/// `delivery`, a JSON array.
fn email_types(delivery: String) -> json.Json {
  let descriptor =
    "{\"name\":\"email.received\",\"description\":\"mail\",\"delivery\":"
    <> delivery
    <> ",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"region\":{\"type\":\"string\",\"x-mcp-header\":\"Region\"}}},\"payloadSchema\":{\"type\":\"object\"}}"
  json.array([descriptor], dynamic_json)
}

fn emit_email(fake: Fake, id: String) -> Nil {
  let occurrence =
    "{\"eventId\":\""
    <> id
    <> "\",\"name\":\"email.received\",\"timestamp\":\"2026-11-25T15:00:00Z\",\"data\":{\"subject\":\""
    <> id
    <> "\"}}"
  let _ = ask(fake, json.object([#("emit_event", event_json(occurrence))]))
  Nil
}

fn signal(fake: Fake, signal: json.Json) -> Nil {
  let _ = ask(fake, json.object([#("stream_signal", signal)]))
  Nil
}

fn open_streams(fake: Fake, count: Int) -> Bool {
  decode.run(
    ask(fake, json.object([#("event_streams", json.int(count))])),
    decode.bool,
  )
  == Ok(True)
}

/// The next notice a stream sends, waiting for it.
fn next_notice(stream: events_wire.Stream) -> events_wire.Notice {
  let assert Ok(message) = events_wire.receive(stream, 10_000)
  events_wire.take(stream, message)
}

/// How many messages a stream sends before it ends, read without taking any,
/// and how it ended, if it did.
fn unread(
  stream: events_wire.Stream,
  count: Int,
) -> #(Int, Option(Result(Dynamic, client.Failure))) {
  case events_wire.receive(stream, 10_000) {
    Ok(held_requests.Notified(..)) -> unread(stream, count + 1)
    Ok(held_requests.Ended(end)) -> #(count, Some(end))
    Error(Nil) -> #(count, None)
  }
}

fn closed_streams(fake: Fake, count: Int) -> Bool {
  ask(fake, json.object([#("closed_streams", json.null())]))
  == dynamic.int(count)
}

pub fn a_push_stream_that_outruns_its_reader_is_cancelled_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_catalogue(fake)
  let opened = open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = event_descriptor(events, "email.received")
  let open_one = fn() {
    let assert Ok(#(stream, _)) =
      events_wire.stream(opened, descriptor, json_input("{}"), None, None, 5000)
    stream
  }
  let flood = fn(count, pad) {
    let flood = [#("flood", json.int(count)), #("pad", json.int(pad))]
    signal(fake, json.object(flood))
  }
  let intake = events_wire.stream_intake
  let overrun =
    Error(client.Lost("the MCP server sent faster than its stream was read"))
  // More unread messages than the intake allows: the reader is handed that
  // many, then the end, and the server sees its stream closed.
  let stream = open_one()
  flood(intake.notices + 50, 0)
  assert unread(stream, 0) == #(intake.notices, Some(overrun))
  // The server notices the close when it next writes to the stream.
  await(
    fn() {
      emit_email(fake, "evt_after")
      closed_streams(fake, 1)
    },
    "the stream was left open",
    10_000,
  )
  // More unread bytes: 200 KB messages pass 1 MiB at the sixth.
  let stream = open_one()
  flood(8, 200_000)
  assert unread(stream, 0) == #(5, Some(overrun))
  // A message over 256 KiB breaks the stream before it is decoded.
  let stream = open_one()
  flood(1, 300_000)
  let assert #(0, Some(Error(client.Lost(_)))) = unread(stream, 0)
  client.close(opened)
  stop(fake)
}

pub fn a_push_stream_ends_at_once_when_its_connection_dies_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_catalogue(fake)
  let opened = open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = event_descriptor(events, "email.received")
  let assert Ok(#(stream, _)) =
    events_wire.stream(opened, descriptor, json_input("{}"), None, None, 5000)
  // A stream worker that crashes takes its linked connection with it; the
  // stream ends then, not three 30 s heartbeats later.
  process.kill(client.pid(opened))
  assert events_wire.receive(stream, 1000)
    == Ok(held_requests.Ended(Error(client.Lost("the MCP connection ended"))))
  stop(fake)
}

pub fn a_push_stream_is_confirmed_then_delivers_occurrences_with_their_cursor_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_catalogue(fake)
  let _ = ask(fake, json.object([#("event_heartbeat_ms", json.int(200))]))
  // A client that works for a session names it on the stream request too.
  let assert Ok(opened) =
    client.start_for(
      transport(fake),
      10_000,
      process.self(),
      Some(client.identity("s-1", "my session")),
      [],
    )
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = event_descriptor(events, "email.received")
  assert events_wire.delivery(descriptor) == Ok(events_wire.Push)
  let arguments = json_input("{\"region\":\"eu\"}")
  // The wait for the confirmation bounds only that: the stream it confirms
  // stays open past it.
  let assert Ok(#(stream, confirmed)) =
    events_wire.stream(opened, descriptor, arguments, None, None, 1000)
  // A null cursor starts at the watermark, so the confirmation replays
  // nothing and is due again once the stream would count as dead.
  assert confirmed.events == []
  assert confirmed.cursor == Some("cursor-0")
  assert confirmed.truncated == False
  assert stream.heartbeat_ms == 1000
  assert confirmed.next_poll_ms == 3000
  let assert [post] = requests(fake, "events/stream")
  assert post.method_header == Some("events/stream")
  assert post.name_header == Some("email.received")
  assert post.version == Some(modern)
  assert dict.get(post.params, "mcp-param-region") == Ok("eu")
  let params = poll_params(post)
  assert_session_named(params, "s-1", "my session")
  assert is_null(field(params, "cursor", decode.dynamic))
  assert field(params, "arguments", decode.dynamic) == arguments
  assert decode.run(params, decode.at(["maxEvents"], decode.int))
    |> result.is_error
  let declared =
    field(params, "_meta", decode.dynamic)
    |> field("io.modelcontextprotocol/clientCapabilities", decode.dynamic)
    |> field("extensions", decode.dict(decode.string, decode.dynamic))
  assert dict.keys(declared) == [events_wire.identifier]
  // A quiet stream sends heartbeats at the watermark, then each occurrence
  // with the position after it.
  let assert events_wire.Heartbeat(Some("cursor-0")) = next_notice(stream)
  // nolint: albedo_test_sleep -- Timer window exercising quiet-stream heartbeat cadence before event emission.
  process.sleep(1500)
  emit_email(fake, "evt_1")
  let assert events_wire.Occurred(event, Some("cursor-1")) =
    skip_heartbeats(stream)
  assert event.event_id == "evt_1"
  assert field(event.data, "subject", decode.string) == "evt_1"
  // Closing the response is the cancellation over HTTP: no notification.
  events_wire.close(stream, "unsubscribed")
  await(
    fn() {
      ask(fake, json.object([#("closed_streams", json.null())]))
      == dynamic.int(1)
    },
    "the server never saw the stream close",
    10_000,
  )
  assert requests(fake, "notifications/cancelled") == []
  client.close(opened)
  stop(fake)
}

fn skip_heartbeats(stream: events_wire.Stream) -> events_wire.Notice {
  case next_notice(stream) {
    events_wire.Heartbeat(_) -> skip_heartbeats(stream)
    notice -> notice
  }
}

pub fn a_push_stream_reports_how_the_server_ended_it_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  let opened = open(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  // A type that only polls is refused before anything is sent.
  let polled = event_descriptor(events, "email.received")
  let assert Error(client.Invalid(_)) =
    events_wire.stream(opened, polled, json_input("{}"), None, None, 5000)
  assert requests(fake, "events/stream") == []
  push_catalogue(fake)
  let assert Ok(events) = events_wire.list(opened, 5000)
  let descriptor = event_descriptor(events, "email.received")
  // An invalid subscription is answered at once, with the server's code.
  let unknown = events_wire.Descriptor(..descriptor, name: "gone.away")
  assert events_wire.stream(opened, unknown, json_input("{}"), None, None, 5000)
    == Error(client.Rejected(-32_023, "no such event type"))
  let open_one = fn() {
    let assert Ok(#(stream, _)) =
      events_wire.stream(opened, descriptor, json_input("{}"), None, None, 5000)
    stream
  }
  // A recoverable error keeps the stream; `terminated` ends it with the
  // server's error.
  let stream = open_one()
  let error = "{\"code\":-32603,\"message\":\"UpstreamError\"}"
  signal(
    fake,
    json.object([#("notifications/events/error", dynamic_json(error))]),
  )
  assert next_notice(stream) == events_wire.Alive
  let forbidden = "{\"code\":-32024,\"message\":\"Forbidden\"}"
  signal(
    fake,
    json.object([#("notifications/events/terminated", dynamic_json(forbidden))]),
  )
  assert next_notice(stream)
    == events_wire.Over(Error(client.Rejected(-32_024, "Forbidden")))
  // The final result is a graceful end.
  let stream = open_one()
  signal(fake, json.object([#("result", json.null())]))
  assert next_notice(stream) == events_wire.Over(Ok(Nil))
  // A cursor that fell out of the replay window opens at a fresh one, and
  // the confirmation says history was skipped.
  emit_email(fake, "evt_gone")
  let _ = ask(fake, json.object([#("event_gap", json.bool(True))]))
  let assert Ok(#(_, confirmed)) =
    events_wire.stream(
      opened,
      descriptor,
      json_input("{}"),
      Some("cursor-0"),
      None,
      5000,
    )
  assert confirmed.truncated
  assert confirmed.cursor == Some("cursor-1")
  client.close(opened)
  stop(fake)
}

/// A manager for one push subscription of `owner` on the fake.
fn push_manager(
  fake: Fake,
  db: store.Store,
  scope: storage.Storage,
  owner: String,
  cursor: Option(String),
) -> #(events_ledger.Subscription, process.Pid) {
  filtered_push_manager(fake, db, scope, owner, cursor, None)
}

/// A manager for one push subscription of `owner` on the fake. With
/// `frames`, the subscription has a filter, and each batch its kernel would
/// decide on is sent there.
fn filtered_push_manager(
  fake: Fake,
  db: store.Store,
  scope: storage.Storage,
  owner: String,
  cursor: Option(String),
  frames: Option(Subject(json.Json)),
) -> #(events_ledger.Subscription, process.Pid) {
  let assert Ok(sub) =
    events_ledger.create(
      scope,
      owner,
      origin.Configured,
      "fake",
      "fingerprint",
      "email.received",
      "{\"region\":\"eu\"}",
      None,
      events_wire.Batch([], cursor, False, False, 0),
      events_ledger.default_limits(),
    )
  case frames {
    Some(_) -> {
      let assert Ok(_) =
        events_ledger.set_filter(scope, owner, sub.id, Some("filter"))
      Nil
    }
    None -> Nil
  }
  set_next_at(db, owner, 0)
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(events_config_for(fake.url)) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, payload) {
        case frames {
          Some(frames) -> process.send(frames, payload)
          None -> Nil
        }
        Ok(Nil)
      },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  #(sub, manager.pid)
}

fn stream_cursors(fake: Fake) -> List(Option(String)) {
  list.map(requests(fake, "events/stream"), fn(entry) {
    field(poll_params(entry), "cursor", decode.optional(decode.string))
  })
}

pub fn events_manager_streams_a_push_type_and_reopens_from_the_saved_cursor_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_catalogue(fake)
  let #(db, scope) = events_store(["streamed"])
  let #(sub, manager) =
    push_manager(fake, db, scope, "streamed", Some("cursor-0"))
  await(fn() { open_streams(fake, 1) }, "no stream was opened", 10_000)
  emit_email(fake, "evt_1")
  await(
    fn() { list.length(notices(db, "streamed")) == 1 },
    "a pushed occurrence did not reach the inbox",
    10_000,
  )
  let assert Ok(Some(after)) = events_ledger.get(scope, "streamed", sub.id)
  assert after.cursor == Some("cursor-1")
  assert requests(fake, "events/poll") == []
  // The server ends the stream: it opens again from the saved cursor, and
  // what happened meanwhile arrives once.
  signal(fake, json.object([#("result", json.null())]))
  emit_email(fake, "evt_2")
  await(
    fn() { list.length(notices(db, "streamed")) == 2 },
    "the reopened stream did not deliver what it missed",
    20_000,
  )
  assert stream_cursors(fake) == [Some("cursor-0"), Some("cursor-1")]
  let assert [_, #(_, missed)] = notices(db, "streamed")
  assert string.contains(missed, "evt_2")
  assert !string.contains(missed, "evt_1")
  end_manager(manager)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

/// A batch the ledger did not take closes its stream, which opens again,
/// rather than counting the occurrences as delivered. Here the session
/// stopped taking MCP events after its stream opened, so the ledger skipped
/// the batch of an event type without replay.
pub fn events_manager_a_batch_the_ledger_did_not_take_reopens_its_stream_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_catalogue(fake)
  let _ = ask(fake, json.object([#("event_null_cursor", json.bool(True))]))
  let #(db, scope) = events_store(["revoked"])
  let #(sub, manager) = push_manager(fake, db, scope, "revoked", None)
  // The stream's opening notice is settled once the due time moves out by
  // the stream's quiet time; until then a revoked session would refuse it too.
  await(
    fn() {
      case events_ledger.get(scope, "revoked", sub.id) {
        Ok(Some(row)) -> row.next_at > albedo_clock.system_ms() + 30_000
        _ -> False
      }
    },
    "the opened stream was not settled",
    10_000,
  )
  let assert Ok(_) =
    store.writing(db, fn(connection) {
      let _ = extension_sql.create_session_extensions(db: connection)
      selection_sql.set_extension_enabled(
        db: connection,
        session: "revoked",
        name: "mcp",
        enabled: 0,
      )
    })
  emit_email(fake, "evt_1")
  await(
    fn() { list.length(requests(fake, "events/stream")) >= 2 },
    "a batch the ledger did not take left its stream open",
    10_000,
  )
  assert notices(db, "revoked") == []
  end_manager(manager)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

pub fn events_manager_unknown_stream_notices_refresh_liveness_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_catalogue(fake)
  let _ = ask(fake, json.object([#("event_heartbeat_ms", json.int(1000))]))
  let #(db, scope) = events_store(["alive"])
  let #(_, manager) = push_manager(fake, db, scope, "alive", Some("cursor-0"))
  await(fn() { open_streams(fake, 1) }, "no stream was opened", 10_000)
  let _ = ask(fake, json.object([#("streams_silent", json.bool(True))]))
  // Make the stale due time observable. Only Alive notices can now keep the
  // stream from being closed by the manager's next tick.
  set_next_at(db, "alive", 0)
  let notice = json.object([#("notifications/events/unknown", json.null())])
  signal(fake, notice)
  let deadline = albedo_clock.monotonic_ms() + 1500
  await(
    fn() { albedo_clock.monotonic_ms() >= deadline },
    "first liveness interval",
    2000,
  )
  signal(fake, notice)
  let deadline = albedo_clock.monotonic_ms() + 1500
  await(
    fn() { albedo_clock.monotonic_ms() >= deadline },
    "second liveness interval",
    2000,
  )
  signal(fake, notice)
  let deadline = albedo_clock.monotonic_ms() + 1500
  await(
    fn() { albedo_clock.monotonic_ms() >= deadline },
    "third liveness interval",
    2000,
  )
  assert list.length(requests(fake, "events/stream")) == 1
  end_manager(manager)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

pub fn events_manager_reopens_a_silent_stream_and_pauses_a_terminated_one_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_catalogue(fake)
  // The smallest grant the client waits for: dead after three seconds.
  let _ = ask(fake, json.object([#("event_heartbeat_ms", json.int(1000))]))
  let #(db, scope) = events_store(["silent"])
  let #(sub, manager) =
    push_manager(fake, db, scope, "silent", Some("cursor-0"))
  await(fn() { open_streams(fake, 1) }, "no stream was opened", 10_000)
  let _ = ask(fake, json.object([#("streams_silent", json.bool(True))]))
  await(
    fn() { list.length(requests(fake, "events/stream")) >= 2 },
    "a silent stream was never declared dead",
    20_000,
  )
  let _ = ask(fake, json.object([#("streams_silent", json.bool(False))]))
  await(fn() { open_streams(fake, 1) }, "the stream was not reopened", 10_000)
  let forbidden = "{\"code\":-32024,\"message\":\"Forbidden\"}"
  signal(
    fake,
    json.object([#("notifications/events/terminated", dynamic_json(forbidden))]),
  )
  await(
    fn() {
      case events_ledger.get(scope, "silent", sub.id) {
        Ok(Some(paused)) -> paused.status == events_ledger.Paused
        _ -> False
      }
    },
    "a terminated subscription was not paused",
    10_000,
  )
  let assert Ok(Some(paused)) = events_ledger.get(scope, "silent", sub.id)
  assert paused.detail
    == Some("the MCP server refused the request (-32024): Forbidden")
  end_manager(manager)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

fn terminate(fake: Fake, error: String) -> Nil {
  signal(
    fake,
    json.object([#("notifications/events/terminated", dynamic_json(error))]),
  )
}

fn streams_requested(fake: Fake, count: Int) -> Bool {
  list.length(requests(fake, "events/stream")) == count
}

fn paused(scope: storage.Storage, owner: String, id: String) -> Bool {
  case events_ledger.get(scope, owner, id) {
    Ok(Some(sub)) -> sub.status == events_ledger.Paused
    _ -> False
  }
}

pub fn events_manager_lists_again_when_the_server_withdraws_a_type_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_catalogue(fake)
  let #(db, scope) = events_store(["withdrawn"])
  let #(sub, manager) =
    push_manager(fake, db, scope, "withdrawn", Some("cursor-0"))
  await(fn() { open_streams(fake, 1) }, "no stream was opened", 10_000)
  let listed = list.length(requests(fake, "events/list"))
  // Removed (NotFound) while the type is still listed: the event types are
  // listed again and the stream opens again from the saved cursor, with
  // nothing failed.
  terminate(fake, "{\"code\":-32023,\"message\":\"NotFound\"}")
  await(fn() { streams_requested(fake, 2) }, "it was not opened again", 10_000)
  await(fn() { open_streams(fake, 1) }, "the stream did not open", 10_000)
  assert list.length(requests(fake, "events/list")) > listed
  assert stream_cursors(fake) == [Some("cursor-0"), Some("cursor-0")]
  let assert Ok(Some(after)) = events_ledger.get(scope, "withdrawn", sub.id)
  assert after.status == events_ledger.Active
  assert after.failures == 0
  // After an occurrence, a change in place (Unsupported) is followed too.
  emit_email(fake, "evt_1")
  await(
    fn() { list.length(notices(db, "withdrawn")) == 1 },
    "the reopened stream did not deliver",
    10_000,
  )
  terminate(fake, "{\"code\":-32026,\"message\":\"Unsupported\"}")
  await(fn() { streams_requested(fake, 3) }, "it was not opened again", 10_000)
  await(fn() { open_streams(fake, 1) }, "the stream did not open", 10_000)
  assert list.last(stream_cursors(fake)) == Ok(Some("cursor-1"))
  // A second withdrawal with no occurrence since pauses, saying why.
  terminate(fake, "{\"code\":-32023,\"message\":\"NotFound\"}")
  await(
    fn() { paused(scope, "withdrawn", sub.id) },
    "a repeated withdrawal was followed round",
    10_000,
  )
  let assert Ok(Some(stopped)) = events_ledger.get(scope, "withdrawn", sub.id)
  assert stopped.detail
    == Some(
      "the MCP server refused the request (-32023): the event type was removed or changed in place: NotFound",
    )
  assert streams_requested(fake, 3)
  end_manager(manager)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

pub fn events_manager_pauses_a_stream_whose_type_is_no_longer_listed_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  push_catalogue(fake)
  let #(db, scope) = events_store(["gone"])
  let #(sub, manager) = push_manager(fake, db, scope, "gone", Some("cursor-0"))
  await(fn() { open_streams(fake, 1) }, "no stream was opened", 10_000)
  let _ =
    ask(fake, json.object([#("event_types", json.preprocessed_array([]))]))
  terminate(fake, "{\"code\":-32023,\"message\":\"NotFound\"}")
  await(
    fn() { paused(scope, "gone", sub.id) },
    "a removed type was not paused",
    10_000,
  )
  let assert Ok(Some(stopped)) = events_ledger.get(scope, "gone", sub.id)
  assert stopped.detail
    == Some(
      "the MCP server refused the request (-32023): the event type was removed or changed in place: event type is no longer offered",
    )
  assert streams_requested(fake, 1)
  assert requests(fake, "events/poll") == []
  end_manager(manager)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

pub fn events_manager_reopens_a_type_without_replay_from_null_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  catalogue(fake, "[\"push\"]")
  let _ = ask(fake, json.object([#("event_null_cursor", json.bool(True))]))
  let #(db, scope) = events_store(["replayless"])
  // Saved at a position, then streamed by a server that sends null cursors.
  let #(sub, manager) =
    push_manager(fake, db, scope, "replayless", Some("cursor-0"))
  await(fn() { open_streams(fake, 1) }, "no stream was opened", 10_000)
  emit_email(fake, "evt_1")
  await(
    fn() { list.length(notices(db, "replayless")) == 1 },
    "a pushed occurrence did not reach the inbox",
    10_000,
  )
  let assert Ok(Some(after)) = events_ledger.get(scope, "replayless", sub.id)
  assert after.cursor == None
  // A null cursor is no position: it replaces the saved one, and the stream
  // opens again from null.
  signal(fake, json.object([#("result", json.null())]))
  await(fn() { streams_requested(fake, 2) }, "it was not opened again", 20_000)
  assert stream_cursors(fake) == [Some("cursor-0"), None]
  // What the server sent before it opened again is gone, so the next letter
  // warns of the gap.
  await(fn() { open_streams(fake, 1) }, "the stream did not open", 10_000)
  emit_email(fake, "evt_2")
  await(
    fn() { list.length(notices(db, "replayless")) == 2 },
    "the reopened stream did not deliver",
    10_000,
  )
  let assert [_, #(_, body)] = notices(db, "replayless")
  assert string.contains(body, "occurrences may be missing")
  end_manager(manager)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

/// While a filtered push subscription's batch waits for its kernel's
/// decision, its stream stays open: an occurrence of a type without replay
/// sent meanwhile settles once the decision commits. Defect: the stream
/// closes for the decision and opens again from null, so that occurrence is
/// gone without a word.
pub fn a_filtered_stream_stays_open_while_its_batch_is_decided_test() -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  catalogue(fake, "[\"push\"]")
  let _ = ask(fake, json.object([#("event_null_cursor", json.bool(True))]))
  let #(db, scope) = events_store(["decided"])
  let frames = process.new_subject()
  let #(sub, manager) =
    filtered_push_manager(fake, db, scope, "decided", None, Some(frames))
  await(fn() { open_streams(fake, 1) }, "no stream was opened", 10_000)
  emit_email(fake, "evt_1")
  let assert Ok(first) = process.receive(frames, 10_000)
  assert frame_events(first) == ["evt_1"]
  // Sent while the kernel decides, by a server that cannot replay it.
  emit_email(fake, "evt_2")
  let assert Ok(_) =
    events_ledger.decide(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      "decided",
      sub.id,
      frame_nonce(first),
      ["evt_1"],
    )
  let assert Ok(second) = process.receive(frames, 10_000)
  assert frame_events(second) == ["evt_2"]
  assert streams_requested(fake, 1)
  assert list.length(notices(db, "decided")) == 1
  end_manager(manager)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

/// A request refused because the listed event types are out of date is
/// asked again in the mode the new listing gives: a stream refused when the
/// type now only polls is polled, and a poll refused when it now only pushes
/// opens a stream. Defect: the retry keeps the old mode, which the client
/// refuses itself, so a subscription that could go on is paused.
pub fn a_request_is_asked_again_in_the_mode_listed_again_test() -> Nil {
  list.each(
    [
      #(-32_026, "Unsupported", "[\"push\"]", "[\"poll\"]", "events/poll"),
      #(
        -32_020,
        "Header mismatch: Mcp-Name",
        "[\"push\"]",
        "[\"poll\"]",
        "events/poll",
      ),
      #(-32_026, "Unsupported", "[\"poll\"]", "[\"push\"]", "events/stream"),
    ],
    fn(change) {
      asked_again_after(change.0, change.1, change.2, change.3, change.4)
    },
  )
}

fn asked_again_after(
  code: Int,
  message: String,
  before: String,
  after: String,
  method_name: String,
) -> Nil {
  let fake = events_fake(["--events-page-size", "5"])
  catalogue(fake, before)
  let _ =
    ask(
      fake,
      json.object([
        #(
          "event_error",
          json.object([
            #("code", json.int(code)),
            #("message", json.string(message)),
          ]),
        ),
        #("event_types_after", email_types(after)),
      ]),
    )
  let #(db, scope) = events_store(["switched"])
  let #(sub, manager) =
    push_manager(fake, db, scope, "switched", Some("cursor-0"))
  await(
    fn() {
      case events_ledger.get(scope, "switched", sub.id) {
        Ok(Some(row)) -> row.next_at > 0
        _ -> False
      }
    },
    "the refused request was not settled",
    10_000,
  )
  let assert Ok(Some(settled)) = events_ledger.get(scope, "switched", sub.id)
  assert settled.status == events_ledger.Active
  assert settled.failures == 0
  assert list.length(requests(fake, "events/list")) == 2
  assert list.length(requests(fake, method_name)) == 1
  end_manager(manager)
  assert store.close(db) == Ok(Nil)
  stop(fake)
}

/// A held request answered 404 for its session ends the connection, as any
/// other request's does, so its owner opens a new one instead of reusing a
/// session the server forgot.
pub fn a_held_request_told_its_session_is_gone_ends_the_connection_test() -> Nil {
  let fake = fake([])
  let opened = open(fake)
  let down = process.monitor(client.pid(opened))
  // The fake forgets the session at the next tools/call.
  let _ = ask(fake, json.object([#("expire", json.null())]))
  let heard = process.new_subject()
  let params =
    json.object([
      #("name", json.string("echo")),
      #("arguments", json.object([#("message", json.string("held"))])),
    ])
    |> json.to_string
  let assert Ok(_) =
    client.hold(
      opened,
      "tools/call",
      params,
      [],
      [],
      events_wire.stream_intake,
      process.send(heard, _),
    )
  assert process.receive(heard, 10_000)
    == Ok(
      held_requests.Ended(
        Error(client.Lost("the MCP server ended the session")),
      ),
    )
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(down, fn(_) { Nil })
    |> process.selector_receive(10_000)
  stop(fake)
}

// ---------------------------------------------------------------------------
// Progress (2026-07-28 basic/patterns/progress and basic/patterns/cancellation
// "Timeouts"; 2025-11-25 basic/utilities/progress), on a session server and a
// stateless one.
//
// Defects these catch: a call asking for progress without a
// `_meta.progressToken`, or with one that is not its own; progress that does
// not restart the call's idle wait or reach its reporter; a repeated value,
// progress for a token no request sent, or progress heard on another call's
// stream or the server's own, keeping a call alive; a call that keeps
// reporting held past its ceiling, or not cancelled when it ends.

/// Each era's fake flags, and whether it is a 2026-07-28 server.
const progress_eras = [#([], False), #(["--modern"], True)]

/// Calls echo with `message`, asking for progress, with an `idle` timeout and
/// a `ceiling`: what the fake echoed, the progress the client reported (oldest
/// first), and how long the call took in milliseconds.
fn call_with_progress(
  opened: client.Client,
  message: String,
  idle: Int,
  ceiling: Int,
) -> #(Result(Dynamic, client.Failure), List(progress.Progress), Int) {
  let params =
    json.object([
      #("name", json.string("echo")),
      #("arguments", json.object([#("message", json.string(message))])),
    ])
    |> json.to_string
  let reports = process.new_subject()
  let started = albedo_clock.monotonic_ms()
  let outcome =
    client.request_with_progress(
      opened,
      "tools/call",
      params,
      [#("Mcp-Param-Message", message)],
      idle,
      client_progress.Reporting(ceiling:, key: message, report: process.send(
        reports,
        _,
      )),
    )
  let took = albedo_clock.monotonic_ms() - started
  #(result.map(outcome, echoed_by), drain(reports, []), took)
}

fn drain(reports: Subject(a), held: List(a)) -> List(a) {
  case process.receive(reports, 0) {
    Ok(report) -> drain(reports, [report, ..held])
    Error(Nil) -> list.reverse(held)
  }
}

/// The id the fake's one `tools/call` request carried.
fn call_id(fake: Fake) -> Int {
  let assert [call] = requests(fake, "tools/call")
  let assert Some(message) = call.message
  field(message, "id", decode.int)
}

/// Whether the client cancelled the call with `id` as its era asks: a
/// 2026-07-28 server has the call's stream closed, and a session server is
/// sent `notifications/cancelled` naming it.
fn cancelled_call(fake: Fake, id: Int, modern: Bool) -> Bool {
  case modern {
    True ->
      list.any(seen(fake), fn(entry) {
        entry.verb == "CLOSED"
        && option.map(entry.message, field(_, "id", decode.int)) == Some(id)
      })
    False ->
      list.any(requests(fake, "notifications/cancelled"), fn(entry) {
        option.map(entry.message, field(
          _,
          "params",
          decode.at(["requestId"], decode.int),
        ))
        == Some(id)
      })
  }
}

pub fn progress_keeps_a_call_alive_past_its_idle_wait_test() -> Nil {
  use #(flags, _) <- list.each(progress_eras)
  let fake = fake(flags)
  let opened = open(fake)
  let #(outcome, reported, _) =
    call_with_progress(opened, "progress", 1000, 30_000)
  let assert Ok(echoed) = outcome
  assert field(echoed, "echoed", decode.string) == "progress"
  // The steps reach the caller at most once a report gap (the stdio burst
  // test times it), each newer than the last.
  let steps = list.map(reported, fn(update) { update.progress })
  assert steps != []
  assert list.window_by_2(steps) |> list.all(fn(pair) { pair.0 <. pair.1 })
  assert list.all(steps, fn(step) { step >=. 1.0 && step <=. 10.0 })
  assert list.all(reported, fn(update) { update.total == Some(10.0) })
  let assert [first, ..] = reported
  assert first.message == Some("step 1 of 10")
  let assert [call] = requests(fake, "tools/call")
  let assert Some(message) = call.message
  let meta = field(message, "params", decode.at(["_meta"], decode.dynamic))
  assert field(meta, "progressToken", decode.int) == call_id(fake)
  client.close(opened)
  stop(fake)
}

pub fn progress_that_does_not_advance_lets_a_call_time_out_test() -> Nil {
  use #(flags, modern) <- list.each(progress_eras)
  let fake = fake(flags)
  let opened = open(fake)
  let #(outcome, reported, took) =
    call_with_progress(opened, "stalled", 1000, 30_000)
  assert outcome == Error(client.Timeout)
  // The first repeat of the call's own token counts once, and the token no
  // request sent never does.
  assert list.map(reported, fn(update) { update.progress }) == [1.0]
  assert took < 5000
  let id = call_id(fake)
  await(
    fn() { cancelled_call(fake, id, modern) },
    "the stalled call was not cancelled",
    10_000,
  )
  client.close(opened)
  stop(fake)
}

pub fn progress_heard_on_another_stream_does_not_keep_a_call_alive_test() -> Nil {
  use #(flags, _) <- list.each(progress_eras)
  let fake = fake(flags)
  let opened = open(fake)
  let _ = watched(opened)
  let assert Ok(True) =
    decode.run(ask(fake, json.object([#("streams", json.null())])), decode.bool)
  let caller = process.new_subject()
  process.spawn(fn() {
    process.send(caller, call_with_progress(opened, "silent", 1500, 30_000))
  })
  await(
    fn() { requests(fake, "tools/call") != [] },
    "the silent call was not sent",
    10_000,
  )
  // Another call reports the silent one's progress for four seconds, on its
  // own stream and on the server's.
  let misdirected = "for:" <> int.to_string(call_id(fake))
  let assert Ok(_) =
    call_echo(
      opened,
      misdirected,
      [#("Mcp-Param-Message", misdirected)],
      10_000,
    )
  let assert Ok(#(outcome, reported, took)) = process.receive(caller, 10_000)
  assert outcome == Error(client.Timeout)
  assert reported == []
  assert took < 3000
  client.close(opened)
  stop(fake)
}

pub fn progress_does_not_hold_a_call_past_its_ceiling_test() -> Nil {
  use #(flags, modern) <- list.each(progress_eras)
  let fake = fake(flags)
  let opened = open(fake)
  let #(outcome, reported, took) =
    call_with_progress(opened, "endless", 1000, 3000)
  assert outcome == Error(client.Timeout)
  assert took >= 3000
  assert took < 8000
  assert list.length(reported) >= 2
  let id = call_id(fake)
  await(
    fn() { cancelled_call(fake, id, modern) },
    "the endless call was not cancelled",
    10_000,
  )
  client.close(opened)
  stop(fake)
}

pub fn a_call_cancelled_by_its_key_is_cancelled_on_the_server_test() -> Nil {
  use #(flags, modern) <- list.each(progress_eras)
  let fake = fake(flags)
  let opened = open(fake)
  let caller = process.new_subject()
  // An idle wait longer than the test, so only the cancel can end the call;
  // progress_keeps_a_call_alive_past_its_idle_wait_test covers keeping it alive.
  process.spawn(fn() {
    process.send(caller, call_with_progress(opened, "endless", 20_000, 30_000))
  })
  await(
    fn() { requests(fake, "tools/call") != [] },
    "the endless call was not sent",
    10_000,
  )
  client.cancel_call(opened, "someone else's call")
  client.cancel_call(opened, "endless")
  let assert Ok(#(outcome, _, took)) = process.receive(caller, 10_000)
  assert outcome == Error(client.Lost("the call was cancelled"))
  assert took < 10_000
  let id = call_id(fake)
  await(
    fn() { cancelled_call(fake, id, modern) },
    "the cancelled call was not cancelled on the server",
    10_000,
  )
  client.close(opened)
  stop(fake)
}

/// How many letters `owner` has, events or otherwise.
fn letters(db: store.Store, owner: String) -> Int {
  let assert Ok([count]) =
    store_fixture.read(
      db,
      "SELECT count(*) FROM mail WHERE recipient=?",
      [sqlight.text(owner)],
      decode.field(0, decode.int, decode.success),
    )
  count
}
