//// Requests a client holds open, as `events/stream` is (2026-07-28
//// basic/patterns/subscriptions): who hears each one's tagged notifications,
//// how far behind that listener may fall, and how each one ends.
//// `albedo_ext_mcp/client` owns the transport and calls these with what
//// arrived; `failure` is its failure type.

import albedo_ext_mcp/protocol/http
import albedo_ext_mcp/protocol/jsonrpc.{type Incoming}
import albedo_process
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result

/// The `_meta` key a subscription stream's notifications carry its request's
/// id under.
const subscription_id = "io.modelcontextprotocol/subscriptionId"

/// What a held request reports to its listener: each notification the server
/// tags with the request's id in `_meta["io.modelcontextprotocol/subscriptionId"]`,
/// then how it ended.
pub type Streamed(failure) {
  /// One tagged notification and the size in bytes of the frame it came in.
  /// Its params are untrusted.
  Notified(method: String, params: Dynamic, size: Int)
  /// The request's result, or why the stream ended without one. Nothing
  /// follows it.
  Ended(Result(Dynamic, failure))
}

/// How far a held request's listener may fall behind: the notifications it
/// was handed and has not `taken`, their total size, and the size of any one,
/// in bytes of the frames they came in. Over HTTP the last is checked before
/// a frame is decoded. A notification past these cancels the request, which
/// ends as lost.
pub type Intake {
  Intake(notices: Int, bytes: Int, notice_bytes: Int)
}

/// A request held open until its result or a cancel. Over HTTP `worker`
/// holds its stream, and ending the worker aborts the request. `unread` and
/// `unread_bytes` count what the listener was handed and has not taken.
type Held(failure) {
  Held(
    notify: fn(Streamed(failure)) -> Nil,
    worker: Option(Pid),
    intake: Intake,
    unread: Int,
    unread_bytes: Int,
  )
}

/// A client's held requests, by id.
pub opaque type Holds(failure) {
  Holds(Dict(Int, Held(failure)))
}

/// What a cancelled request held: an HTTP worker to end, or a request a
/// channel carried, which the server is told about.
pub type Released {
  Streaming(worker: Pid)
  Channelled
  Unheld
}

/// No held requests.
pub fn new() -> Holds(failure) {
  Holds(dict.new())
}

/// `holds` with request `id` held for `notify`, its stream read by `worker`
/// over HTTP.
pub fn add(
  holds: Holds(failure),
  id: Int,
  notify: fn(Streamed(failure)) -> Nil,
  worker: Option(Pid),
  intake: Intake,
) -> Holds(failure) {
  let Holds(held) = holds
  Holds(dict.insert(held, id, Held(notify, worker, intake, 0, 0)))
}

/// Forgets request `id` without telling its listener, and says what it held.
pub fn release(holds: Holds(failure), id: Int) -> #(Holds(failure), Released) {
  let Holds(held) = holds
  let released = case dict.get(held, id) {
    Ok(Held(worker: Some(worker), ..)) -> Streaming(worker)
    Ok(Held(worker: None, ..)) -> Channelled
    Error(Nil) -> Unheld
  }
  #(Holds(dict.delete(held, id)), released)
}

/// Ends request `id` with `outcome`, which its listener hears last.
pub fn finish(
  holds: Holds(failure),
  id: Int,
  outcome: Result(Dynamic, failure),
) -> Holds(failure) {
  let Holds(held) = holds
  case dict.get(held, id) {
    Error(Nil) -> holds
    Ok(request) -> {
      request.notify(Ended(outcome))
      Holds(dict.delete(held, id))
    }
  }
}

/// Why a held request's HTTP stream ended without its result.
pub fn ended_reason(end: http.StreamEnd) -> String {
  case end {
    http.Unsupported | http.StreamChallenged(_, _) ->
      "the MCP server refused the stream"
    _ -> "the MCP stream ended without a result"
  }
}

/// Whether `message` is a notification tagged with a held request's id.
pub fn tagged(holds: Holds(failure), message: Incoming) -> Bool {
  let Holds(held) = holds
  case message {
    jsonrpc.Notification(_, params) ->
      decode.run(params, decode.at(["_meta", subscription_id], decode.int))
      |> result.map(dict.has_key(held, _))
      |> result.unwrap(False)
    _ -> False
  }
}

/// Hands a notification tagged with a held request's id to its listener; any
/// other is dropped. One that would leave the listener further behind than
/// its intake allows ends the request instead: its listener hears
/// `lost(reason)`, and the error names the request for the client to cancel.
pub fn deliver(
  holds: Holds(failure),
  method: String,
  params: Dynamic,
  size: Int,
  lost: fn(String) -> failure,
) -> Result(Holds(failure), #(Int, String)) {
  let Holds(held) = holds
  let found =
    decode.run(params, decode.at(["_meta", subscription_id], decode.int))
    |> result.replace_error(Nil)
    |> result.try(fn(id) {
      dict.get(held, id) |> result.map(fn(request) { #(id, request) })
    })
  case found {
    Error(Nil) -> Ok(holds)
    Ok(#(id, request)) ->
      case overrun(request, size) {
        Ok(Nil) -> {
          request.notify(Notified(method, params, size))
          let request =
            Held(
              ..request,
              unread: request.unread + 1,
              unread_bytes: request.unread_bytes + size,
            )
          Ok(Holds(dict.insert(held, id, request)))
        }
        Error(reason) -> {
          request.notify(Ended(Error(lost(reason))))
          Error(#(id, reason))
        }
      }
  }
}

/// Why one more notification of `size` bytes would overrun `request`'s
/// listener, if it would.
fn overrun(request: Held(failure), size: Int) -> Result(Nil, String) {
  let Intake(notices:, bytes:, notice_bytes:) = request.intake
  use <- bool.guard(
    when: size > notice_bytes,
    return: Error(
      "the MCP server sent a stream message over "
      <> int.to_string(notice_bytes)
      <> " bytes",
    ),
  )
  use <- bool.guard(
    when: request.unread >= notices || request.unread_bytes + size > bytes,
    return: Error("the MCP server sent faster than its stream was read"),
  )
  Ok(Nil)
}

/// The listener of request `id` took a notification of `size` bytes.
pub fn took(holds: Holds(failure), id: Int, size: Int) -> Holds(failure) {
  let Holds(held) = holds
  case dict.get(held, id) {
    Error(Nil) -> holds
    Ok(request) -> {
      let request =
        Held(
          ..request,
          unread: int.max(request.unread - 1, 0),
          unread_bytes: int.max(request.unread_bytes - size, 0),
        )
      Holds(dict.insert(held, id, request))
    }
  }
}

/// Ends every held request with `outcome` and every worker reading one.
pub fn shut(holds: Holds(failure), outcome: Result(Dynamic, failure)) -> Nil {
  let Holds(held) = holds
  dict.each(held, fn(_, request) {
    request.notify(Ended(outcome))
    case request.worker {
      Some(worker) -> end_worker(worker)
      None -> Nil
    }
  })
}

/// Ends a worker reading a held request's stream.
pub fn end_worker(worker: Pid) -> Nil {
  albedo_process.unlink_and_kill(worker)
}
