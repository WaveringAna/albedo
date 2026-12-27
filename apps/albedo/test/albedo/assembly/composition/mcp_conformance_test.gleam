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
//// extensions/mcp/e2e/mcp_oauth_test.py. The Events extension and the
//// subscription managers and routes have suites of their own under `mcp/`.

import albedo/assembly/composition/mcp/fake_server.{type Fake, type Seen}
import albedo/assembly/composition/mcp/payload
import albedo/support/tcp
import albedo_clock
import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/catalog/dispatch
import albedo_ext_mcp/client
import albedo_ext_mcp/client/client_progress
import albedo_ext_mcp/client/client_subscriptions
import albedo_ext_mcp/client/held_requests
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/protocol/progress
import albedo_ext_mcp/resources/resources_listing
import albedo_ext_mcp/servers/endpoint
import albedo_property/poll
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri

const session = "fake-session-1"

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

pub fn a_session_server_is_opened_paged_and_closed_with_its_headers_test() -> Nil {
  let fake = fake_server.start([])
  let opened = fake_server.open(fake)
  assert tool_names(opened) == ["echo", "shout"]
  // The server asks for roots during the call; the client has none to give.
  let assert Ok(echoed) = call_echo(opened, "hi", [], 5000)
  assert payload.field(echoed, "echoed", decode.string) == "hi"
  assert payload.field(echoed, "roots", decode.int) == -32_601
  let sent = fake_server.posts(fake)
  // The discovery probe is refused as session servers refuse a request
  // before initialize, so the client falls back to the handshake.
  let assert [discover, initialize, initialized, ..rest] = sent
  assert list.map([discover, initialize, initialized], fake_server.method)
    == ["server/discover", "initialize", "notifications/initialized"]
  assert discover.version == Some(fake_server.modern)
  assert initialize.session == None
  list.each(sent, fn(entry) {
    assert entry.token == Some("stored-token")
    assert entry.literal == Some("configured")
  })
  list.each([initialized, ..rest], fn(entry) {
    assert entry.session == Some(session)
    assert entry.version == Some("2025-06-18")
  })
  fake_server.await(
    fn() { list.any(fake_server.seen(fake), fn(entry) { entry.verb == "GET" }) },
    "the GET stream never opened",
    10_000,
  )
  let assert Ok(get) =
    list.find(fake_server.seen(fake), fn(entry) { entry.verb == "GET" })
  assert get.session == Some(session)
  client.close(opened)
  fake_server.await(
    fn() {
      list.any(fake_server.seen(fake), fn(entry) { entry.verb == "DELETE" })
    },
    "closing never ended the session",
    10_000,
  )
  let assert Ok(delete) =
    list.find(fake_server.seen(fake), fn(entry) { entry.verb == "DELETE" })
  assert delete.session == Some(session)
  fake_server.stop(fake)
}

pub fn a_timed_out_call_is_cancelled_and_the_next_one_works_test() -> Nil {
  let fake = fake_server.start([])
  let opened = fake_server.open(fake)
  assert call_echo(opened, "hang", [], 1000) == Error(client.Timeout)
  let calls =
    fake_server.posts(fake)
    |> list.filter(fn(entry) { fake_server.method(entry) == "tools/call" })
    |> list.filter_map(fn(entry) {
      option.to_result(entry.message, Nil)
      |> result.try(fn(message) {
        decode.run(message, decode.at(["id"], decode.dynamic))
        |> result.replace_error(Nil)
      })
    })
  let cancelled = fn() {
    fake_server.posts(fake)
    |> list.filter(fn(entry) {
      fake_server.method(entry) == "notifications/cancelled"
    })
    |> list.filter_map(fn(entry) {
      option.to_result(entry.message, Nil)
      |> result.try(fn(message) {
        decode.run(message, decode.at(["params", "requestId"], decode.dynamic))
        |> result.replace_error(Nil)
      })
    })
  }
  // The cancellation is sent as the call gives up; it may land just after.
  fake_server.await(
    fn() { cancelled() != [] },
    "the timed-out call was not cancelled",
    5000,
  )
  assert cancelled() == calls
  let assert Ok(echoed) = call_echo(opened, "again", [], 5000)
  assert payload.field(echoed, "echoed", decode.string) == "again"
  client.close(opened)
  fake_server.stop(fake)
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
  let fake = fake_server.start([])
  let opened = fake_server.open(fake)
  let changed = watched(opened)
  let assert Ok(True) =
    decode.run(
      fake_server.ask(fake, json.object([#("streams", json.null())])),
      decode.bool,
    )
  let _ =
    fake_server.ask(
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
  let answer =
    fake_server.ask(fake, json.object([#("answer", json.string("ping-1"))]))
  assert decode.run(
      answer,
      decode.at(["result"], decode.dict(decode.string, decode.dynamic)),
    )
    |> result.replace_error(Nil)
    |> result.map(dict_size)
    == Ok(0)
  let _ = fake_server.ask(fake, json.object([#("push", list_changed())]))
  let assert Ok(Nil) = process.receive(changed, 10_000)
  client.close(opened)
  fake_server.stop(fake)
}

@external(erlang, "maps", "size")
fn dict_size(value: a) -> Int

pub fn a_dropped_call_stream_resumes_from_its_last_event_test() -> Nil {
  let fake = fake_server.start([])
  let opened = fake_server.open(fake)
  let assert Ok(echoed) = call_echo(opened, "drop", [], 10_000)
  assert payload.field(echoed, "echoed", decode.string) == "drop"
  let assert [call] =
    fake_server.posts(fake)
    |> list.filter(fn(entry) { fake_server.method(entry) == "tools/call" })
  let assert Some(message) = call.message
  let id = payload.field(message, "id", decode.dynamic)
  let resumed =
    fake_server.seen(fake)
    |> list.filter(fn(entry) { entry.verb == "GET" && entry.last_event != None })
  let assert [resume] = resumed
  assert resume.last_event == Some("call-" <> json_id(id) <> "-2")
  assert resume.session == Some(session)
  client.close(opened)
  fake_server.stop(fake)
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

/// Returns once a client whose stream broke has asked for it twice more, each
/// time after its own reconnect wait. Another client whose stream ended before
/// the call has by then had longer than the first of those waits, so one that
/// was going to open its stream again has done so.
fn outlast_a_reconnect(flags: List(String)) -> Nil {
  let fake = fake_server.start(flags)
  let opened = fake_server.open(fake)
  let assert Ok(True) =
    decode.run(
      fake_server.ask(fake, json.object([#("streams", json.null())])),
      decode.bool,
    )
  let assert Ok(uri.Uri(port: Some(port), ..)) = uri.parse(fake.url)
  // The server goes away under the open stream, and a listener takes its port
  // to hear the client come back.
  fake_server.stop(fake)
  let assert Ok(listener) =
    poll.until(10_000, 20, fn() {
      tcp.listen(port, [
        tcp.Binary,
        tcp.Active(False),
        tcp.Reuseaddr(True),
        tcp.Ip(tcp.loopback),
      ])
      |> result.replace_error(Nil)
    })
    as "the stopped server kept its port"
  drop_connection(listener)
  drop_connection(listener)
  let _ = tcp.close(listener)
  client.close(opened)
}

/// Closes the next connection to `listener` unanswered.
fn drop_connection(listener: tcp.Socket) -> Nil {
  let assert Ok(connection) = tcp.accept_within(listener, 10_000)
    as "the client whose stream broke did not come back"
  let _ = tcp.close(connection)
  Nil
}

pub fn a_server_that_refuses_get_is_not_asked_again_test() -> Nil {
  let fake = fake_server.start(["--no-get"])
  let opened = fake_server.open(fake)
  let assert Ok(_) = call_echo(opened, "hi", [], 5000)
  fake_server.await(
    fn() { list.any(fake_server.seen(fake), fn(entry) { entry.verb == "GET" }) },
    "the GET stream was never tried",
    10_000,
  )
  // A refused stream is given up for good, not retried on a timer.
  outlast_a_reconnect([])
  let assert Ok(_) = call_echo(opened, "again", [], 5000)
  assert list.count(fake_server.seen(fake), fn(entry) { entry.verb == "GET" })
    == 1
  client.close(opened)
  fake_server.stop(fake)
}

/// Every request and subscription on a modern server names the session in `_meta`.
pub fn a_modern_server_is_told_the_session_test() -> Nil {
  let fake = fake_server.start(["--modern"])
  let assert Ok(opened) =
    client.start_for(
      fake_server.transport(fake),
      10_000,
      process.self(),
      Some(client.identity("s-1", "my session")),
      [],
    )
  assert tool_names(opened) == ["echo", "shout"]
  let assert Ok(_) =
    call_echo(opened, "hi", [#("Mcp-Param-Message", "hi")], 5000)
  fake_server.await(
    fn() {
      list.any(fake_server.posts(fake), fn(entry) {
        fake_server.method(entry) == "subscriptions/listen"
      })
    },
    "the subscription never opened",
    10_000,
  )
  client.close(opened)
  let methods =
    fake_server.assert_all_posts_name_session(fake, "s-1", "my session")
  assert list.contains(methods, "server/discover")
  assert list.contains(methods, "tools/list")
  assert list.contains(methods, "tools/call")
  assert list.contains(methods, "subscriptions/listen")
  fake_server.stop(fake)
}

/// Every request, notification, and ping result on a legacy server names the session.
pub fn a_legacy_server_is_told_the_session_test() -> Nil {
  let fake = fake_server.start([])
  let assert Ok(opened) =
    client.start_for(
      fake_server.transport(fake),
      10_000,
      process.self(),
      Some(client.identity("s-1", "my session")),
      [],
    )
  assert tool_names(opened) == ["echo", "shout"]
  let assert Ok(_) = call_echo(opened, "hi", [], 5000)
  let assert Ok(True) =
    decode.run(
      fake_server.ask(fake, json.object([#("streams", json.null())])),
      decode.bool,
    )
  let _ =
    fake_server.ask(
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
  let answer =
    fake_server.ask(fake, json.object([#("answer", json.string("ping-meta"))]))
  fake_server.assert_session_named(
    payload.field(answer, "result", decode.dynamic),
    "s-1",
    "my session",
  )
  client.close(opened)
  let methods =
    fake_server.assert_all_posts_name_session(fake, "s-1", "my session")
  assert list.contains(methods, "server/discover")
  assert list.contains(methods, "initialize")
  assert list.contains(methods, "notifications/initialized")
  assert list.contains(methods, "tools/list")
  assert list.contains(methods, "tools/call")
  fake_server.stop(fake)
}

pub fn a_stateless_server_is_spoken_to_without_a_handshake_test() -> Nil {
  let fake = fake_server.start(["--modern"])
  let opened = fake_server.open(fake)
  let changed = watched(opened)
  assert tool_names(opened) == ["echo", "shout"]
  // A 2026-07-28 server checks the mirrored argument header on every call.
  let assert Ok(echoed) =
    call_echo(opened, "hi", [#("Mcp-Param-Message", "hi")], 5000)
  assert payload.field(echoed, "echoed", decode.string) == "hi"
  let sent = fake_server.posts(fake)
  let methods = list.map(sent, fake_server.method)
  let assert ["server/discover", ..] = methods
  assert !list.contains(methods, "initialize")
  list.each(sent, fn(entry) {
    assert entry.session == None
    assert entry.version == Some(fake_server.modern)
    assert entry.method_header == Some(fake_server.method(entry))
    let assert Some(message) = entry.message
    let meta =
      payload.field(message, "params", decode.at(["_meta"], decode.dynamic))
    assert payload.field(
        meta,
        "io.modelcontextprotocol/protocolVersion",
        decode.string,
      )
      == fake_server.modern
    assert payload.field(
        meta,
        "io.modelcontextprotocol/clientCapabilities",
        decode.dict(decode.string, decode.dynamic),
      )
      |> dict_size
      == 0
  })
  let assert Ok(call) =
    list.find(sent, fn(entry) { fake_server.method(entry) == "tools/call" })
  assert #(call.name_header, call.param_header) == #(Some("echo"), Some("hi"))
  fake_server.await(
    fn() {
      list.any(fake_server.posts(fake), fn(entry) {
        fake_server.method(entry) == "subscriptions/listen"
      })
    },
    "the subscription never opened",
    10_000,
  )
  assert !list.any(fake_server.seen(fake), fn(entry) { entry.verb == "GET" })
  let assert Ok(True) =
    decode.run(
      fake_server.ask(fake, json.object([#("streams", json.null())])),
      decode.bool,
    )
  let _ = fake_server.ask(fake, json.object([#("push", list_changed())]))
  let assert Ok(Nil) = process.receive(changed, 10_000)
  client.close(opened)
  fake_server.stop(fake)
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
  fake_server.await(
    fn() { fake_server.requests(fake, "subscriptions/listen") != [] },
    "the subscription never opened",
    10_000,
  )
  let assert [listen] = fake_server.requests(fake, "subscriptions/listen")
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
  let fake = fake_server.start(["--modern"])
  let opened = fake_server.open(fake)
  let changed = watched(opened)
  let listen = the_listen(fake)
  // The fake declares only `tools.listChanged`.
  assert payload.field(
      listen,
      "params",
      decode.at(["notifications"], decode.dict(decode.string, decode.bool)),
    )
    == dict.from_list([#("toolsListChanged", True)])
  let assert Ok(True) =
    decode.run(
      fake_server.ask(fake, json.object([#("streams", json.null())])),
      decode.bool,
    )
  let _ =
    fake_server.ask(
      fake,
      json.object([#("push", list_changed_on(json.int(424_242)))]),
    )
  // Stamped with the stream's own subscription id, so the client takes it,
  // after the one before it.
  let _ = fake_server.ask(fake, json.object([#("push", list_changed())]))
  let assert Ok(Nil) = process.receive(changed, 10_000)
  assert process.receive(changed, 500) == Error(Nil)
  client.close(opened)
  fake_server.stop(fake)
}

pub fn a_listen_the_server_closed_is_not_opened_again_test() -> Nil {
  let fake = fake_server.start(["--modern"])
  let opened = fake_server.open(fake)
  let id = payload.field(the_listen(fake), "id", decode.int)
  let assert Ok(True) =
    decode.run(
      fake_server.ask(fake, json.object([#("streams", json.null())])),
      decode.bool,
    )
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
  let _ = fake_server.ask(fake, json.object([#("push", closing)]))
  // A stream that dropped is opened again after a wait; a closed one is not.
  outlast_a_reconnect(["--modern"])
  assert list.length(fake_server.requests(fake, "subscriptions/listen")) == 1
  client.close(opened)
  fake_server.stop(fake)
}

pub fn a_listen_never_acknowledged_is_opened_again_test() -> Nil {
  let fake = fake_server.start(["--modern", "--unacknowledged"])
  let assert Ok(opened) =
    client.start(fake_server.transport(fake), 10_000, process.self())
  // Real time: the clock scale is the VM's and would speed up every test
  // module running beside this one. Cancelled at the 10 s acknowledgement
  // deadline, asked for again after a 1 s backoff.
  fake_server.await(
    fn() {
      list.length(fake_server.requests(fake, "subscriptions/listen")) >= 2
    },
    "the unacknowledged listen was never asked for again",
    30_000,
  )
  // Closing its stream was the cancellation: nothing else is sent for it.
  assert fake_server.requests(fake, "notifications/cancelled") == []
  client.close(opened)
  fake_server.stop(fake)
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

fn resource_listens(fake: Fake) -> List(Seen) {
  fake_server.requests(fake, "subscriptions/listen")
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
  let fake = fake_server.start_with_resources()
  let opened = fake_server.open(fake)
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
  assert listen.version == Some(fake_server.modern)
  assert listen.method_header == Some("subscriptions/listen")
  let assert Some(message) = listen.message
  let params = payload.field(message, "params", decode.dynamic)
  assert payload.field(
      params,
      "notifications",
      decode.at(["resourceSubscriptions"], decode.list(decode.string)),
    )
    == ["file:///a", "file:///unwatched"]
  assert payload.field(
      params,
      "_meta",
      decode.at(["io.modelcontextprotocol/protocolVersion"], decode.string),
    )
    == fake_server.modern
  // Every notification on a 2026-07-28 stream names its subscription: one
  // that names none is dropped. The fake's stream stamps the rest.
  let untagged =
    json.object([
      #("jsonrpc", json.string("2.0")),
      #("method", json.string("notifications/resources/updated")),
      #("params", json.object([#("uri", json.string("file:///a"))])),
      #("untagged", json.bool(True)),
    ])
  let _ = fake_server.ask(fake, json.object([#("push", untagged)]))
  let _ =
    fake_server.ask(
      fake,
      json.object([#("push", resource_updated("file:///a"))]),
    )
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
  let id = payload.field(wider, "id", decode.int)
  let _ =
    fake_server.ask(
      fake,
      json.object([#("push", resource_updated("file:///b"))]),
    )
  let assert Ok(client_subscriptions.Updated("file:///b")) =
    process.receive(notices, 10_000)
  // Closing its stream cancelled the one replaced; over HTTP nothing else
  // is sent for it.
  assert fake_server.requests(fake, "notifications/cancelled") == []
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
  let _ = fake_server.ask(fake, json.object([#("push", closing)]))
  let assert Ok(client_subscriptions.Unwatched(_, False)) =
    process.receive(notices, 10_000)
  client.close(opened)
  fake_server.stop(fake)
}

pub fn a_server_s_resources_are_listed_with_its_own_cursor_test() -> Nil {
  let fake = fake_server.start_with_resources()
  let opened = fake_server.open(fake)
  let server = endpoint.Endpoint("fake", opened, 5000, dynamic.nil())
  let assert Ok(first) =
    resources_listing.request(server, resources_listing.Resources, None)
  let first = json_value(first)
  assert payload.field(first, "resources", decode.list(decode.dynamic))
    |> list.map(payload.field(_, "uri", decode.string))
    == ["file:///a"]
  let cursor = payload.field(first, "next_cursor", decode.string)
  let assert Ok(second) =
    resources_listing.request(server, resources_listing.Resources, Some(cursor))
  let second = json_value(second)
  let assert [item] =
    payload.field(second, "resources", decode.list(decode.dynamic))
  assert payload.field(item, "uri", decode.string) == "file:///b"
  assert payload.field(item, "mimeType", decode.string) == "text/plain"
  assert payload.field(second, "next_cursor", decode.optional(decode.string))
    == None
  // The cursor went back exactly as the server gave it.
  let assert [_, again] = fake_server.requests(fake, "resources/list")
  let assert Some(again) = again.message
  assert payload.field(again, "params", decode.at(["cursor"], decode.string))
    == cursor
  client.close(opened)
  fake_server.stop(fake)
}

pub fn a_server_without_resources_has_none_to_list_test() -> Nil {
  let fake = fake_server.start(["--modern"])
  let opened = fake_server.open(fake)
  let server = endpoint.Endpoint("fake", opened, 5000, dynamic.nil())
  let assert Error(_) =
    resources_listing.request(server, resources_listing.Templates, None)
  assert fake_server.requests(fake, "resources/templates/list") == []
  client.close(opened)
  fake_server.stop(fake)
}

fn json_value(value: json.Json) -> Dynamic {
  let assert Ok(parsed) = json.parse(json.to_string(value), decode.dynamic)
  parsed
}

pub fn a_known_resource_is_read_from_a_stateless_server_test() -> Nil {
  let fake =
    fake_server.start([
      "--modern",
      "--tools",
      "[]",
      "--resources",
      "{\"docs://private/page\": \"unlisted HTTP resource\"}",
    ])
  let opened = fake_server.open(fake)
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
    fake_server.posts(fake)
    |> list.filter(fn(entry) { fake_server.method(entry) == "resources/read" })
  assert read_post.name_header == Some("docs://private/page")
  client.close(opened)
  fake_server.stop(fake)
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
      let fake =
        fake_server.start(list.append(flags, ["--tools", metadata_tool]))
      let opened = fake_server.open(fake)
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
      assert payload.field(definition, "title", decode.string) == "Echo it"
      assert payload.field(
          definition,
          "annotations",
          decode.dict(decode.string, decode.dynamic),
        )
        |> dict_size
        == 3
      assert payload.field(definition, "outputSchema", decode.dynamic)
        == payload.parsed(
          "{\"type\":\"array\",\"items\":{\"type\":\"string\"}}",
        )
      let arguments = payload.parsed("{\"structured\":" <> structured <> "}")
      let reporting =
        client_progress.Reporting(ceiling: 0, key: "", report: fn(_) { Nil })
      let assert Ok(result) =
        dispatch.dispatch(tool, opened, arguments, reporting)
      let assert Ok(encoded) = dispatch.encode_result(result)
      let assert Ok(returned) = json.parse(encoded, decode.dynamic)
      assert payload.field(returned, "structuredContent", decode.dynamic)
        == payload.parsed(structured)
      client.close(opened)
      fake_server.stop(fake)
    },
  )
}

/// A held request answered 404 for its session ends the connection, as any
/// other request's does, so its owner opens a new one instead of reusing a
/// session the server forgot.
pub fn a_held_request_told_its_session_is_gone_ends_the_connection_test() -> Nil {
  let fake = fake_server.start([])
  let opened = fake_server.open(fake)
  let down = process.monitor(client.pid(opened))
  // The fake forgets the session at the next tools/call.
  let _ = fake_server.ask(fake, json.object([#("expire", json.null())]))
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
  fake_server.stop(fake)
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
  let assert [call] = fake_server.requests(fake, "tools/call")
  let assert Some(message) = call.message
  payload.field(message, "id", decode.int)
}

/// Whether the client cancelled the call with `id` as its era asks: a
/// 2026-07-28 server has the call's stream closed, and a session server is
/// sent `notifications/cancelled` naming it.
fn cancelled_call(fake: Fake, id: Int, modern: Bool) -> Bool {
  case modern {
    True ->
      list.any(fake_server.seen(fake), fn(entry) {
        entry.verb == "CLOSED"
        && option.map(entry.message, payload.field(_, "id", decode.int))
        == Some(id)
      })
    False ->
      list.any(fake_server.requests(fake, "notifications/cancelled"), fn(entry) {
        option.map(entry.message, payload.field(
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
  let fake = fake_server.start(flags)
  let opened = fake_server.open(fake)
  let #(outcome, reported, _) =
    call_with_progress(opened, "progress", 1000, 30_000)
  let assert Ok(echoed) = outcome
  assert payload.field(echoed, "echoed", decode.string) == "progress"
  // The steps reach the caller at most once a report gap (the stdio burst
  // test times it), each newer than the last.
  let steps = list.map(reported, fn(update) { update.progress })
  assert steps != []
  assert list.window_by_2(steps) |> list.all(fn(pair) { pair.0 <. pair.1 })
  assert list.all(steps, fn(step) { step >=. 1.0 && step <=. 10.0 })
  assert list.all(reported, fn(update) { update.total == Some(10.0) })
  let assert [first, ..] = reported
  assert first.message == Some("step 1 of 10")
  let assert [call] = fake_server.requests(fake, "tools/call")
  let assert Some(message) = call.message
  let meta =
    payload.field(message, "params", decode.at(["_meta"], decode.dynamic))
  assert payload.field(meta, "progressToken", decode.int) == call_id(fake)
  client.close(opened)
  fake_server.stop(fake)
}

pub fn progress_that_does_not_advance_lets_a_call_time_out_test() -> Nil {
  use #(flags, modern) <- list.each(progress_eras)
  let fake = fake_server.start(flags)
  let opened = fake_server.open(fake)
  let #(outcome, reported, took) =
    call_with_progress(opened, "stalled", 1000, 30_000)
  assert outcome == Error(client.Timeout)
  // The first repeat of the call's own token counts once, and the token no
  // request sent never does.
  assert list.map(reported, fn(update) { update.progress }) == [1.0]
  assert took < 5000
  let id = call_id(fake)
  fake_server.await(
    fn() { cancelled_call(fake, id, modern) },
    "the stalled call was not cancelled",
    10_000,
  )
  client.close(opened)
  fake_server.stop(fake)
}

pub fn progress_heard_on_another_stream_does_not_keep_a_call_alive_test() -> Nil {
  use #(flags, _) <- list.each(progress_eras)
  let fake = fake_server.start(flags)
  let opened = fake_server.open(fake)
  let _ = watched(opened)
  let assert Ok(True) =
    decode.run(
      fake_server.ask(fake, json.object([#("streams", json.null())])),
      decode.bool,
    )
  let caller = process.new_subject()
  process.spawn(fn() {
    process.send(caller, call_with_progress(opened, "silent", 1500, 30_000))
  })
  fake_server.await(
    fn() { fake_server.requests(fake, "tools/call") != [] },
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
  fake_server.stop(fake)
}

pub fn progress_does_not_hold_a_call_past_its_ceiling_test() -> Nil {
  use #(flags, modern) <- list.each(progress_eras)
  let fake = fake_server.start(flags)
  let opened = fake_server.open(fake)
  let #(outcome, reported, took) =
    call_with_progress(opened, "endless", 1000, 3000)
  assert outcome == Error(client.Timeout)
  assert took >= 3000
  assert took < 8000
  assert list.length(reported) >= 2
  let id = call_id(fake)
  fake_server.await(
    fn() { cancelled_call(fake, id, modern) },
    "the endless call was not cancelled",
    10_000,
  )
  client.close(opened)
  fake_server.stop(fake)
}

pub fn a_call_cancelled_by_its_key_is_cancelled_on_the_server_test() -> Nil {
  use #(flags, modern) <- list.each(progress_eras)
  let fake = fake_server.start(flags)
  let opened = fake_server.open(fake)
  let caller = process.new_subject()
  // An idle wait longer than the test, so only the cancel can end the call;
  // progress_keeps_a_call_alive_past_its_idle_wait_test covers keeping it alive.
  process.spawn(fn() {
    process.send(caller, call_with_progress(opened, "endless", 20_000, 30_000))
  })
  fake_server.await(
    fn() { fake_server.requests(fake, "tools/call") != [] },
    "the endless call was not sent",
    10_000,
  )
  client.cancel_call(opened, "someone else's call")
  client.cancel_call(opened, "endless")
  let assert Ok(#(outcome, _, took)) = process.receive(caller, 10_000)
  assert outcome == Error(client.Lost("the call was cancelled"))
  assert took < 10_000
  let id = call_id(fake)
  fake_server.await(
    fn() { cancelled_call(fake, id, modern) },
    "the cancelled call was not cancelled on the server",
    10_000,
  )
  client.close(opened)
  fake_server.stop(fake)
}
