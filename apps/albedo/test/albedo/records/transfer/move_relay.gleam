//// A source's relay to an in-process target: each call goes to the target's
//// own transfer routes (`http_transfers`), as the ssh relay forwards it to
//// the daemon there, and is logged. A test decides what befalls each call:
//// answered, lost before the target sees it, or answered there and lost on
//// the way back.

import albedo/http/transfer/http_transfers
import albedo/records/transfer/relays
import albedo/records/transfer/transfer_pair.{type Daemon}
import albedo/records/transfer/transfers
import albedo/session/registry/child_models
import albedo_process/atomic
import albedo_sdk/http_api as sdk_http_api
import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleam/uri

/// One call the source made: its method and path, without the query.
pub type Call {
  Call(method: String, path: String)
}

/// What befalls call number n (from 0).
pub type Fate {
  Answered
  /// The connection drops before the target sees the call.
  LostBefore
  /// The target answers and the connection drops before the source hears.
  LostAfter
  /// The target answers this instead, without seeing the call.
  Instead(#(Int, BitArray))
  /// The call reaches the target with its body changed by this.
  Altered(fn(BitArray) -> BitArray)
  /// The source daemon stops before the target sees the call.
  StopsBefore
  /// The source daemon stops once the target answered.
  StopsAfter
}

/// The target `daemon` as a move reaches it: every session fits on its own
/// profile unless `fits` says otherwise, and its intake listens at
/// `http://target:9`.
pub fn target(
  daemon: Daemon,
  fits: fn(List(#(String, String, String))) -> List(child_models.Fit),
) -> http_transfers.Target {
  http_transfers.Target(
    host: daemon.host,
    home: daemon.home,
    fits:,
    intake: fn() { Some(intake) },
    adopt: fn(_) { Nil },
  )
}

pub const intake = "http://target:9"

/// Every session runs there on the profile it names.
pub fn fitting(
  wants: List(#(String, String, String)),
) -> List(child_models.Fit) {
  list.map(wants, fn(want) {
    child_models.Fit(want.0, want.1, want.2, True, True, [])
  })
}

/// A connector reaching `target`, logging each call to `log` and deciding
/// each by `fate`, numbered across every connection it makes.
pub fn connector(
  target: http_transfers.Target,
  log: Subject(Call),
  fate: fn(Int, Call) -> Fate,
) -> relays.Connector {
  let counter = atomic.new(1)
  fn(_ssh_target, _host, _ssh_ms, _relay_ms, _waiting) {
    Ok(
      relays.Relay(
        home: target.home,
        send: fn(method, path, _content_type, body, _timeout) {
          let n = atomic.get(counter, 1)
          atomic.add(counter, 1, 1)
          let call =
            Call(
              method,
              string.split(path, "?") |> list.first |> result.unwrap(path),
            )
          process.send(log, call)
          case fate(n, call) {
            Answered -> Ok(serve(target, method, path, body))
            LostBefore -> Error(relays.Transport("the connection dropped"))
            LostAfter -> {
              let _answered = serve(target, method, path, body)
              Error(relays.Transport("the connection dropped"))
            }
            Instead(answer) -> Ok(answer)
            Altered(change) -> Ok(serve(target, method, path, change(body)))
            StopsBefore -> stop()
            StopsAfter -> {
              let _answered = serve(target, method, path, body)
              stop()
            }
          }
        },
        close: fn() { Nil },
      ),
    )
  }
}

/// Ends the calling process as a stopped daemon ends its driver, without
/// the crash report an error would log.
fn stop() -> a {
  process.kill(process.self())
  panic as "a killed process runs no further"
}

/// Every call logged so far, oldest first.
pub fn calls(log: Subject(Call)) -> List(Call) {
  drain(log, [])
}

fn drain(log: Subject(Call), found: List(Call)) -> List(Call) {
  case process.receive(log, 0) {
    Ok(call) -> drain(log, [call, ..found])
    Error(Nil) -> list.reverse(found)
  }
}

/// The answer the target's route gives, as its HTTP adapter sends it.
pub fn serve(
  target: http_transfers.Target,
  method: String,
  path: String,
  body: BitArray,
) -> #(Int, BitArray) {
  let #(route, query) = case string.split_once(path, "?") {
    Ok(#(route, query)) -> #(route, uri.parse_query(query) |> result.unwrap([]))
    Error(Nil) -> #(path, [])
  }
  let text = bit_array.to_string(body) |> result.unwrap("")
  let answer = case method, string.split(route, "/") {
    "POST", ["", "transfers", "check"] ->
      http_transfers.check_shape(target, text)
    "PUT", ["", "transfers", id, "import"] ->
      http_transfers.stage_import(
        target,
        id,
        list.key_find(query, "workspace") |> result.unwrap(""),
        text,
      )
    "GET", ["", "transfers", id, "import"] ->
      http_transfers.import_status(target, id)
    "PUT", ["", "transfers", id, "import", "segments", index] ->
      http_transfers.receive_chunk(
        target,
        id,
        int.parse(index) |> result.unwrap(-1),
        list.key_find(query, "offset")
          |> result.try(int.parse)
          |> result.unwrap(0),
        body,
      )
    "POST", ["", "transfers", id, "import", "activate"] -> {
      // The route refuses a field it does not know before it decodes.
      let assert Ok(fields) =
        json.parse(text, decode.dict(decode.string, decode.dynamic))
      assert list.all(dict.keys(fields), fn(field) {
        list.contains(http_transfers.activation_fields, field)
      })
      case json.parse(text, transfers.activate_request_decoder()) {
        Ok(request) -> http_transfers.activate_import(target, id, request)
        Error(_) -> Error(sdk_http_api.invalid("the body does not parse"))
      }
    }
    _, _ -> Error(sdk_http_api.Failure(404, "not_found", "no such route"))
  }
  case answer {
    Ok(#(code, body)) -> #(code, encode(body))
    Error(failure) -> #(failure.status, encode(http_transfers.problem(failure)))
  }
}

fn encode(body: json.Json) -> BitArray {
  bit_array.from_string(json.to_string(body))
}
