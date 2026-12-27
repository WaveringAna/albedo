//// A held `events/stream` over stdio, where every subscription shares one
//// channel (`events_server.py`): each stream hears only the notifications
//// tagged with its own request id, and closing one sends
//// `notifications/cancelled` for that id alone while the other keeps hearing
//// its own.
////
//// Defects: a notification routed to another stream or to none; one tagged
//// with an id no stream holds delivered anyway; a cancel that names another
//// request, carries no reason, or ends the other stream; a second cancel for
//// a stream already cancelled or ended by its result; a result that arrives
//// after the cancel delivered or taken as a broken connection.

import albedo_ext_mcp/client
import albedo_ext_mcp/events/events_wire
import albedo_file
import albedo_ports
import albedo_ports/subprocess
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result

const wait_ms = 20_000

pub fn streams_on_one_channel_hear_only_their_own_notifications_test() -> Nil {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let environment = subprocess.exact_environment([], ["PATH"])
  let assert Ok(connection) =
    client.start(
      client.Stdio(python, [script()], environment),
      wait_ms,
      process.self(),
    )
  let assert Ok([tick]) = events_wire.list(connection, wait_ms)
  let open = fn() {
    let assert Ok(#(stream, confirmed)) =
      events_wire.stream(
        connection,
        tick,
        dynamic.properties([]),
        None,
        None,
        wait_ms,
      )
    assert confirmed.cursor == Some("0")
    assert confirmed.events == []
    stream
  }
  let first = open()
  let second = open()
  assert first.id != second.id
  emit(connection)
  assert heard(first) == [event_id(first, 1)]
  assert heard(second) == [event_id(second, 1)]

  // Only the first close cancels. The server answers the cancelled request
  // anyway, which stdio allows: the late result reaches nobody.
  events_wire.close(first, "unsubscribed")
  events_wire.close(first, "again")
  assert cancellations(connection) == [#(first.id, "unsubscribed")]
  emit(connection)
  assert heard(second) == [event_id(second, 2)]
  assert events_wire.receive(first, 0) == Error(Nil)

  // A stream the server ended with its result is not cancelled.
  let finish = "{\"stream\":" <> int.to_string(second.id) <> "}"
  let assert Ok(_) = client.request(connection, "test/finish", finish, wait_ms)
  let assert Ok(ended) = events_wire.receive(second, wait_ms)
  assert events_wire.take(second, ended) == events_wire.Over(Ok(Nil))
  events_wire.close(second, "after its end")
  assert cancellations(connection) == [#(first.id, "unsubscribed")]
  client.close(connection)
}

/// The refusal a server ends a stream with reaches its reader as the
/// client tells any failure: one line without what the server was sent.
pub fn a_terminated_stream_is_told_without_what_the_server_was_sent_test() -> Nil {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let environment = subprocess.exact_environment([], ["PATH"])
  let assert Ok(connection) =
    client.start_for(
      client.Stdio(python, [script()], environment),
      wait_ms,
      process.self(),
      None,
      ["sent-secret-value"],
    )
  let assert Ok([tick]) = events_wire.list(connection, wait_ms)
  let assert Ok(#(stream, _)) =
    events_wire.stream(
      connection,
      tick,
      dynamic.properties([]),
      None,
      None,
      wait_ms,
    )
  let terminate =
    json.object([
      #("stream", json.int(stream.id)),
      #("message", json.string("bad key sent-secret-value\u{1B}[31m, gone")),
    ])
    |> json.to_string
  let assert Ok(_) =
    client.request(connection, "test/terminate", terminate, wait_ms)
  let assert Ok(ended) = events_wire.receive(stream, wait_ms)
  assert events_wire.take(stream, ended)
    == events_wire.Over(
      Error(client.Rejected(-32_603, "bad key [redacted], gone")),
    )
  client.close(connection)
}

/// Every `notifications/cancelled` the server received: request id and
/// reason, oldest first.
fn cancellations(connection: client.Client) -> List(#(Int, String)) {
  let assert Ok(answer) =
    client.request(connection, "test/cancelled", "{}", wait_ms)
  let cancelled = {
    use id <- decode.field("requestId", decode.int)
    use reason <- decode.field("reason", decode.string)
    decode.success(#(id, reason))
  }
  let assert Ok(found) =
    decode.run(answer, decode.at(["cancelled"], decode.list(cancelled)))
  found
}

fn emit(connection: client.Client) -> Nil {
  let assert Ok(_) = client.request(connection, "test/emit", "{}", wait_ms)
  Nil
}

/// The event ids a stream heard: everything queued once its next message
/// has arrived, so a stray one sent alongside it is caught too.
fn heard(stream: events_wire.Stream) -> List(String) {
  let assert Ok(first) = events_wire.receive(stream, wait_ms)
  let rest = queued(stream, [])
  list.filter_map([first, ..rest], fn(message) {
    case events_wire.take(stream, message) {
      events_wire.Occurred(event, _) -> Ok(event.event_id)
      _ -> Error(Nil)
    }
  })
}

fn queued(
  stream: events_wire.Stream,
  found: List(client.Streamed),
) -> List(client.Streamed) {
  case events_wire.receive(stream, 200) {
    Ok(message) -> queued(stream, [message, ..found])
    Error(Nil) -> list.reverse(found)
  }
}

fn event_id(stream: events_wire.Stream, tick: Int) -> String {
  "tick-" <> int.to_string(stream.id) <> "-" <> int.to_string(tick)
}

/// The script, from the package root `gleam test` runs in, else from the
/// repository root.
fn script() -> String {
  let candidates = [
    "test/albedo_ext_mcp/events_server.py",
    "../../extensions/mcp/test/albedo_ext_mcp/events_server.py",
  ]
  list.find(candidates, albedo_file.is_regular)
  |> result.unwrap("test/albedo_ext_mcp/events_server.py")
}
