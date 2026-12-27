//// stream_http's own budgets and refusals over a real socket. A first-event
//// deadline under keepalive comments, and a refusal before connecting, need
//// a server whose timing the fake E2E provider does not control.

import albedo/support/tcp
import albedo_ext_mcp/protocol/http as mcp_http
import albedo_http
import albedo_model as types
import albedo_model/refusal
import albedo_model_stream/http
import albedo_openai
import albedo_openai/stream as reducer
import albedo_protect
import gleam/bit_array
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/string_tree
import gleeunit/should

/// A loopback server for stream_http's own budgets. It answers one request
/// with an event stream that sends only SSE comments, every 50 ms, until the
/// client hangs up. A `Silent` one reads the request and never answers.
type Fixture {
  Fixture(peer: process.Pid, url: String)
}

type Mode {
  Pings
  Silent
  /// A whole Responses stream in one write: three text deltas, then done.
  Burst
}

fn start() -> Fixture {
  start_silent(Pings)
}

fn start_silent(mode: Mode) -> Fixture {
  let assert Ok(listener) =
    tcp.listen(0, [tcp.Binary, tcp.Active(False), tcp.Reuseaddr(True)])
  let port = tcp.port(listener)
  let peer = process.spawn_unlinked(fn() { serve(mode, listener) })
  let assert Ok(Nil) = tcp.controlling_process(listener, peer)
  Fixture(peer, "http://127.0.0.1:" <> int.to_string(port) <> "/v1/responses")
}

fn url(fixture: Fixture) -> String {
  fixture.url
}

fn stop(fixture: Fixture) -> Nil {
  process.send_abnormal_exit(fixture.peer, atom.create("shutdown"))
}

fn serve(mode: Mode, listener: tcp.Socket) -> Nil {
  let assert Ok(socket) = tcp.accept_within(listener, 10_000)
  tcp.close(listener)
  read_head(socket, <<>>)
  case mode {
    // The socket closes when `stop` ends this process.
    Silent -> process.sleep_forever()
    Pings -> {
      let assert Ok(Nil) =
        tcp.send(socket, <<
          "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n",
          "transfer-encoding: chunked\r\n\r\n",
        >>)
      ping(socket)
    }
    Burst -> {
      let events =
        string.concat([
          delta("hello"),
          delta(" there"),
          delta(", you"),
          "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"hello there, you\"}]}]}}\n\n",
        ])
      let assert Ok(Nil) =
        tcp.send(socket, <<
          "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n",
          "content-length: ",
          int.to_string(string.code_unit_size(events)):utf8,
          "\r\n\r\n",
          events:utf8,
        >>)
      process.sleep_forever()
    }
  }
}

fn delta(text: String) -> String {
  "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"content_index\":0,\"delta\":\""
  <> text
  <> "\"}\n\n"
}

/// The request's head; the requests sent here have empty bodies.
fn read_head(socket: tcp.Socket, read: BitArray) -> Nil {
  case string.contains(bit_array_text(read), "\r\n\r\n") {
    True -> Nil
    False -> {
      let assert Ok(bytes) = tcp.recv(socket, 0, 10_000)
      read_head(socket, bit_array.append(read, bytes))
    }
  }
}

fn bit_array_text(bytes: BitArray) -> String {
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

fn ping(socket: tcp.Socket) -> Nil {
  case tcp.send(socket, <<"8\r\n: ping\n\n\r\n">>) {
    Ok(Nil) -> {
      case tcp.recv(socket, 0, 50) {
        Error(reason) ->
          case reason == atom.to_dynamic(atom.create("timeout")) {
            True -> ping(socket)
            False -> {
              tcp.close(socket)
              Nil
            }
          }
        Ok(_) -> panic as "unexpected second request on the event stream"
      }
    }
    Error(_) -> {
      tcp.close(socket)
      Nil
    }
  }
}

/// A direct route that trusts OTP's store, with no budget cap.
fn direct() -> http.Transport {
  http.Transport(albedo_http.options(), None)
}

/// Nothing listens on port 1, so reaching it would fail as a connection
/// error rather than the refusal of the headers.
const closed = "http://127.0.0.1:1/v1/responses"

pub fn invalid_headers_are_nonretryable_for_streams_and_bodies_test() -> Nil {
  let headers = [#("Authorization", "fixture-secret\r\nx-injected: yes")]
  let expected = Error(types.InvalidRequest("invalid HTTP headers"))
  albedo_openai.exchange(
    albedo_openai.Exchange(
      closed,
      headers,
      string_tree.new(),
      timeout_ms: 1000,
      first_event_timeout_ms: None,
      max_event_bytes: 65_536,
      require_event_stream: True,
      refusal: refusal.openai,
    ),
    direct(),
    reducer.reducer(types.Responses),
    fn(_) { types.Continue },
  )
  |> should.equal(expected)
  http.with_body(
    http.Exchange(
      closed,
      headers,
      string_tree.new(),
      1000,
      None,
      65_536,
      refusal: refusal.openai,
    ),
    direct(),
    65_536,
    True,
    fn(_) { types.Continue },
    fn(_) { Ok(Nil) },
  )
  |> should.equal(Error(types.InvalidRequest("invalid HTTP headers")))
  mcp_http.describe(albedo_http.InvalidHeaders)
  |> should.equal("the MCP request headers are invalid")
}

/// Keepalive comments carry no event, so they hold off the idle budget but
/// not the first-event deadline. The provider sent its headers, so the
/// timeout counts as accepted: the retry ladder sends it once more at most.
pub fn the_first_event_deadline_outlasts_keepalives_test() -> Nil {
  // Cold transport loading can consume the entire first-event budget under
  // CPU contention. Read real headers before measuring keepalive handling.
  prepare_transport()
  let fixture = start()
  use <- albedo_protect.finally(after: fn() { stop(fixture) })
  albedo_openai.exchange(
    albedo_openai.Exchange(
      url(fixture),
      [],
      string_tree.new(),
      timeout_ms: 2000,
      first_event_timeout_ms: Some(300),
      max_event_bytes: 65_536,
      require_event_stream: True,
      refusal: refusal.openai,
    ),
    direct(),
    reducer.reducer(types.Responses),
    fn(_) { types.Continue },
  )
  |> should.equal(Error(types.Timeout(types.AwaitingFirstEvent, 300)))
  types.accepted(types.AwaitingFirstEvent) |> should.be_true
}

/// A provider that accepts the connection and never sends its headers
/// times out awaiting headers: the request was never accepted, so the retry
/// ladder may send it again in full (the keepalive test above keeps the case
/// of silence after the headers).
pub fn silence_before_the_headers_times_out_awaiting_headers_test() -> Nil {
  prepare_transport()
  let fixture = start_silent(Silent)
  use <- albedo_protect.finally(after: fn() { stop(fixture) })
  let outcome =
    albedo_openai.exchange(
      albedo_openai.Exchange(
        url(fixture),
        [],
        string_tree.new(),
        timeout_ms: 300,
        first_event_timeout_ms: None,
        max_event_bytes: 65_536,
        require_event_stream: True,
        refusal: refusal.openai,
      ),
      direct(),
      reducer.reducer(types.Responses),
      fn(_) { types.Continue },
    )
  outcome |> should.equal(Error(types.Timeout(types.AwaitingHeaders, 300)))
  let assert Error(types.Timeout(phase, _)) = outcome
  types.accepted(phase) |> should.be_false
}

/// The deltas one read carries reach the callback one by one, as sent: a
/// gathered read changes how often the socket is read, not the events.
pub fn the_deltas_of_one_read_arrive_as_sent_test() -> Nil {
  let fixture = start_silent(Burst)
  use <- albedo_protect.finally(after: fn() { stop(fixture) })
  let seen = process.new_subject()
  let assert Ok(_) =
    albedo_openai.exchange(
      albedo_openai.Exchange(
        url(fixture),
        [],
        string_tree.new(),
        timeout_ms: 2000,
        first_event_timeout_ms: None,
        max_event_bytes: 65_536,
        require_event_stream: True,
        refusal: refusal.openai,
      ),
      direct(),
      reducer.reducer(types.Responses),
      fn(event) {
        case event {
          types.TextDelta(..) -> process.send(seen, event)
          _ -> Nil
        }
        types.Continue
      },
    )
  list.map(["hello", " there", ", you"], fn(text) {
    process.receive(seen, 0) |> should.equal(Ok(types.TextDelta(0, 0, text)))
  })
  process.receive(seen, 0) |> should.equal(Error(Nil))
}

fn prepare_transport() -> Nil {
  let fixture = start()
  use <- albedo_protect.finally(after: fn() { stop(fixture) })
  let assert Ok(connection) =
    albedo_http.open(
      albedo_http.options(),
      url(fixture),
      [],
      string_tree.new(),
      2000,
    )
  use <- albedo_http.with_connection(connection)
  let assert Ok(albedo_http.Headers(200, _, False)) =
    albedo_http.receive(connection)
  Nil
}
