//// The HTTP side of a streamable HTTP MCP connection, run in worker
//// processes the client spawns: one POST and its JSON or SSE response, and
//// the long-lived stream a server sends its own messages on. Under a
//// 2025-11-25 session an SSE stream that breaks before its response resumes
//// with a GET carrying `Last-Event-ID` (2025-11-25 basic/transports,
//// "Resumability and Redelivery"); 2026-07-28 removed resumption, so there a
//// broken stream loses its request.

import albedo_clock
import albedo_ext_mcp/protocol/jsonrpc.{type Incoming}
import albedo_http
import albedo_sdk/network_context
import albedo_sse as sse
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree.{type BytesTree}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

/// The most one message may take: a JSON body or an SSE event.
pub const max_message_bytes = 16_777_216

/// Resumptions in a row that may bring no new event before a stream is
/// given up.
const max_resumes = 5

/// The wait before resuming when the server set no `retry`, and the most a
/// `retry` may ask for.
const resume_ms = 250

const max_retry_ms = 30_000

/// How long the long-lived stream waits for its response headers.
const listen_open_ms = 10_000

/// Where a worker hands what it read: the messages of one JSON body or SSE
/// event with that frame's size in bytes, and a session id the server
/// assigned.
pub type Sink {
  Sink(received: fn(List(Incoming), Int) -> Nil, session: fn(String) -> Nil)
}

pub type Outcome {
  /// The POST's exchange ended normally: its request's response was passed
  /// on, or the server took a notification.
  Finished
  /// The server answered with this non-2xx status. A JSON-RPC error in its
  /// body was passed on first.
  Refused(status: Int)
  /// The server no longer knows the session (404 to a request carrying it).
  SessionGone
  /// The server wants authorization: a 401, or a 403 whose
  /// `WWW-Authenticate` says `insufficient_scope`, with that header's value.
  Challenged(status: Int, challenge: String)
  TimedOut
  /// The exchange broke before its answer: the connection failed or closed.
  Failed(reason: String)
  /// The server answered with bytes that are not an MCP response.
  Unreadable(reason: String)
}

/// The stream a server sends its own messages on.
pub type Listen {
  /// The 2025-11-25 GET stream, resumed after `last_event` unless it is "".
  Get(last_event: String)
  /// The 2026-07-28 `subscriptions/listen` request `id`, POSTed as `frame`.
  Subscribe(frame: StringTree, id: Int)
}

pub type StreamEnd {
  /// The server offers no such stream (405, or another refusal).
  Unsupported
  StreamSessionGone
  /// The server requested authorization before opening the stream.
  StreamChallenged(status: Int, challenge: String)
  /// The stream closed or broke; it resumes after `last_event`, waiting at
  /// least `retry` ms. `heard` is whether any event arrived.
  Dropped(last_event: String, retry: Option(Int), heard: Bool)
  /// The server ended the subscription with its response.
  Closed
}

/// How far an SSE stream got.
type Progress {
  Progress(last_event: String, retry: Option(Int), events: Int)
}

type Read {
  /// The awaited response arrived, or a body without one ended.
  Answered
  /// The SSE stream ended or broke before the response.
  Ended(Progress)
  Stopped(Outcome)
}

type Exchange {
  Exchange(
    url: String,
    headers: List(#(String, String)),
    in_session: Bool,
    /// Absolute monotonic ms, or None for a stream that may stay quiet.
    deadline: Option(Int),
    sink: Sink,
    /// The most one JSON body or SSE event may take, checked before it is
    /// decoded.
    max_bytes: Int,
  )
}

/// POSTs `frame` and reads its response within `timeout` ms. `id` is the
/// request it carries, whose response ends the read. With `resumable`, an
/// SSE stream that breaks first is resumed by GET with `Last-Event-ID`.
pub fn post(
  url: String,
  headers: List(#(String, String)),
  frame: StringTree,
  id: Option(Int),
  in_session: Bool,
  resumable: Bool,
  timeout: Int,
  sink: Sink,
) -> Outcome {
  let deadline = albedo_clock.monotonic_ms() + albedo_clock.delay_ms(timeout)
  let exchange =
    Exchange(url, headers, in_session, Some(deadline), sink, max_message_bytes)
  case
    albedo_http.open(
      network_context.connection_options(),
      url,
      headers,
      frame,
      timeout,
    )
  {
    Error(albedo_http.TimedOut) -> TimedOut
    Error(error) -> Failed(describe(error))
    Ok(connection) -> {
      let read = respond(exchange, connection, id)
      albedo_http.close(connection)
      case read {
        Answered -> Finished
        Stopped(outcome) -> outcome
        Ended(progress) if resumable ->
          resume(exchange, deadline, id, progress, 0)
        Ended(_) -> Unreadable(ended_early)
      }
    }
  }
}

const ended_early = "the MCP event stream ended before its response"

fn resume(
  exchange: Exchange,
  deadline: Int,
  id: Option(Int),
  progress: Progress,
  misses: Int,
) -> Outcome {
  let wait = option.unwrap(progress.retry, resume_ms) |> int.min(max_retry_ms)
  let scaled_wait = albedo_clock.delay_ms(wait)
  let remaining = deadline - albedo_clock.monotonic_ms() - scaled_wait
  use <- bool.guard(
    when: progress.last_event == "" || misses >= max_resumes,
    return: Unreadable(ended_early),
  )
  use <- bool.guard(when: remaining <= 0, return: TimedOut)
  albedo_clock.sleep(wait)
  let left = deadline - albedo_clock.monotonic_ms()
  use <- bool.guard(when: left <= 0, return: TimedOut)
  let headers = stream_headers(exchange.headers, progress.last_event)
  case
    albedo_http.open_method(
      network_context.connection_options(),
      "GET",
      exchange.url,
      headers,
      string_tree.new(),
      left,
    )
  {
    Error(albedo_http.TimedOut) -> TimedOut
    Error(error) -> Failed(describe(error))
    Ok(connection) -> {
      let read = resumed(exchange, connection, id, progress)
      albedo_http.close(connection)
      case read {
        Answered -> Finished
        Stopped(outcome) -> outcome
        Ended(next) if next.events > 0 -> resume(exchange, deadline, id, next, 0)
        Ended(next) -> resume(exchange, deadline, id, next, misses + 1)
      }
    }
  }
}

fn resumed(
  exchange: Exchange,
  connection: albedo_http.Connection,
  id: Option(Int),
  progress: Progress,
) -> Read {
  use status, _, final, challenge <- headers(exchange, connection)
  case status, final {
    404, _ if exchange.in_session -> Stopped(SessionGone)
    _, _ if status < 200 || status >= 300 ->
      challenged(exchange, connection, status, final, challenge)
      |> option.lazy_unwrap(fn() {
        Stopped(Failed(
          "the MCP server would not resume the stream (HTTP "
          <> int.to_string(status)
          <> ")",
        ))
      })
    // The server took the resumption but sent nothing: try again.
    _, True -> Ended(Progress(..progress, events: 0))
    _, False ->
      case events(exchange, connection, id, sse.new(exchange.max_bytes), 0) {
        Ended(next) if next.last_event == "" ->
          Ended(Progress(..next, last_event: progress.last_event))
        read -> read
      }
  }
}

/// Opens the stream a server sends its own messages on and reads it until
/// it ends. It may stay quiet for as long as the connection lives. A message
/// over `max_bytes` breaks the stream before it is decoded.
pub fn listen(
  url: String,
  headers: List(#(String, String)),
  how: Listen,
  in_session: Bool,
  sink: Sink,
  max_bytes: Int,
) -> StreamEnd {
  let exchange = Exchange(url, headers, in_session, None, sink, max_bytes)
  let #(opened, id, last_event) = case how {
    Get(last_event) -> #(
      albedo_http.open_method(
        network_context.connection_options(),
        "GET",
        url,
        stream_headers(headers, last_event),
        string_tree.new(),
        listen_open_ms,
      ),
      None,
      last_event,
    )
    Subscribe(frame, id) -> #(
      albedo_http.open(
        network_context.connection_options(),
        url,
        headers,
        frame,
        listen_open_ms,
      ),
      Some(id),
      "",
    )
  }
  case opened {
    Error(_) -> Dropped(last_event, None, False)
    Ok(connection) -> {
      let end = listened(exchange, connection, id, last_event)
      albedo_http.close(connection)
      end
    }
  }
}

fn listened(
  exchange: Exchange,
  connection: albedo_http.Connection,
  id: Option(Int),
  last_event: String,
) -> StreamEnd {
  read_listen(exchange, connection, id, last_event)
  |> stream_end(last_event)
}

fn read_listen(
  exchange: Exchange,
  connection: albedo_http.Connection,
  id: Option(Int),
  last_event: String,
) -> Read {
  use status, content, final, challenge <- headers(exchange, connection)
  case status, final, is_stream(content) {
    404, _, _ if exchange.in_session -> Stopped(SessionGone)
    _, _, _ if status < 200 || status >= 300 ->
      refused(exchange, connection, status, final, challenge)
    _, True, _ -> Ended(Progress(last_event, None, 0))
    _, False, True ->
      events(exchange, connection, id, sse.new(exchange.max_bytes), 0)
    // A JSON body answers the subscription at once; GET must stream.
    _, False, False -> read_listen_body(exchange, connection, id, status)
  }
}

fn read_listen_body(
  exchange: Exchange,
  connection: albedo_http.Connection,
  id: Option(Int),
  status: Int,
) -> Read {
  case id {
    Some(_) -> {
      use _ <- result_read(body(bounded(exchange), connection))
      Answered
    }
    None -> Stopped(Refused(status))
  }
}

fn stream_end(read: Read, last_event: String) -> StreamEnd {
  case read {
    Answered -> Closed
    Stopped(SessionGone) -> StreamSessionGone
    Stopped(Refused(_)) -> Unsupported
    Stopped(Challenged(status, challenge)) ->
      StreamChallenged(status, challenge)
    // Tried again later, with whatever token the connection has by then.
    Stopped(_) -> Dropped(last_event, None, False)
    Ended(progress) ->
      Dropped(
        fallback_last_event(progress.last_event, last_event),
        progress.retry,
        progress.events > 0,
      )
  }
}

fn fallback_last_event(received: String, previous: String) -> String {
  case received {
    "" -> previous
    last -> last
  }
}

fn respond(
  exchange: Exchange,
  connection: albedo_http.Connection,
  id: Option(Int),
) -> Read {
  use status, content, final, challenge <- headers(exchange, connection)
  case status {
    404 if exchange.in_session -> Stopped(SessionGone)
    _ if status < 200 || status >= 300 ->
      refused(exchange, connection, status, final, challenge)
    _ if final -> Answered
    _ ->
      case is_stream(content) {
        True -> events(exchange, connection, id, sse.new(exchange.max_bytes), 0)
        False -> {
          use _ <- result_read(body(exchange, connection))
          Answered
        }
      }
  }
}

/// Reads the response head, reporting a session id it carries, and hands
/// the status, content type, whether a body follows, and the
/// `WWW-Authenticate` value ("" when none) to `next`.
fn headers(
  exchange: Exchange,
  connection: albedo_http.Connection,
  next: fn(Int, String, Bool, String) -> Read,
) -> Read {
  case receive(exchange, connection) {
    Error(albedo_http.TimedOut) -> Stopped(TimedOut)
    Error(error) -> Stopped(Failed(describe(error)))
    Ok(albedo_http.Data(..)) ->
      Stopped(Unreadable("the MCP server sent data before headers"))
    Ok(albedo_http.Headers(status, headers, final)) -> {
      case list.key_find(headers, "mcp-session-id") {
        Ok(session) -> exchange.sink.session(session)
        Error(Nil) -> Nil
      }
      let content = list.key_find(headers, "content-type") |> result.unwrap("")
      let challenge =
        list.key_find(headers, "www-authenticate") |> result.unwrap("")
      next(status, string.lowercase(content), final, challenge)
    }
  }
}

fn is_stream(content: String) -> Bool {
  string.contains(content, "text/event-stream")
}

fn bounded(exchange: Exchange) -> Exchange {
  Exchange(
    ..exchange,
    deadline: Some(
      albedo_clock.monotonic_ms() + albedo_clock.delay_ms(listen_open_ms),
    ),
  )
}

/// Passes on a JSON-RPC error in a refusal's body, so a 2026-07-28 server's
/// error reaches its request; any other body is dropped. An authorization
/// challenge is not an answer, so its body is drained unread.
fn refused(
  exchange: Exchange,
  connection: albedo_http.Connection,
  status: Int,
  final: Bool,
  challenge: String,
) -> Read {
  use <- option.lazy_unwrap(challenged(
    exchange,
    connection,
    status,
    final,
    challenge,
  ))
  case final {
    True -> Nil
    False -> {
      let _drained = body(bounded(exchange), connection)
      Nil
    }
  }
  Stopped(Refused(status))
}

/// A 401, or a 403 for `insufficient_scope` (RFC 6750 section 3.1), as the
/// challenge it carries; None for any other refusal.
fn challenged(
  exchange: Exchange,
  connection: albedo_http.Connection,
  status: Int,
  final: Bool,
  challenge: String,
) -> Option(Read) {
  let scope = string.contains(string.lowercase(challenge), "insufficient_scope")
  case status == 401 || { status == 403 && scope } {
    False -> None
    True -> {
      case final {
        True -> Nil
        False -> drain(bounded(exchange), connection)
      }
      Some(Stopped(Challenged(status, challenge)))
    }
  }
}

fn drain(exchange: Exchange, connection: albedo_http.Connection) -> Nil {
  case receive(exchange, connection) {
    Ok(albedo_http.Data(_, False)) -> drain(exchange, connection)
    _ -> Nil
  }
}

fn result_read(outcome: Result(Nil, Outcome), next: fn(Nil) -> Read) -> Read {
  case outcome {
    Ok(Nil) -> next(Nil)
    Error(failure) -> Stopped(failure)
  }
}

/// Reads a whole JSON body and passes on its messages.
fn body(
  exchange: Exchange,
  connection: albedo_http.Connection,
) -> Result(Nil, Outcome) {
  collect(exchange, connection, bytes_tree.new(), 0)
}

fn collect(
  exchange: Exchange,
  connection: albedo_http.Connection,
  collected: BytesTree,
  size: Int,
) -> Result(Nil, Outcome) {
  use message <- result.try(case receive(exchange, connection) {
    Ok(message) -> Ok(message)
    Error(albedo_http.TimedOut) -> Error(TimedOut)
    Error(error) -> Error(Failed(describe(error)))
  })
  case message {
    albedo_http.Headers(..) ->
      Error(Unreadable("the MCP server sent headers twice"))
    albedo_http.Data(bytes, final) -> {
      let size = size + bit_array.byte_size(bytes)
      let collected = bytes_tree.append(collected, bytes)
      use <- bool.guard(
        when: size > exchange.max_bytes,
        return: Error(Unreadable("the MCP response is too large")),
      )
      case final {
        False -> collect(exchange, connection, collected, size)
        True -> finish_body(exchange.sink, collected)
      }
    }
  }
}

fn finish_body(sink: Sink, collected: BytesTree) -> Result(Nil, Outcome) {
  case bit_array.to_string(bytes_tree.to_bit_array(collected)) {
    Ok("") -> Ok(Nil)
    Ok(text) -> {
      let _answered = deliver(sink, text, None)
      Ok(Nil)
    }
    Error(Nil) -> Error(Unreadable("the MCP response is not UTF-8"))
  }
}

/// Reads SSE events, passing each message on, until one answers `id`.
fn events(
  exchange: Exchange,
  connection: albedo_http.Connection,
  id: Option(Int),
  parser: sse.Parser,
  count: Int,
) -> Read {
  case receive(exchange, connection) {
    Error(albedo_http.TimedOut) -> Stopped(TimedOut)
    Error(error) -> {
      let now = albedo_clock.monotonic_ms()
      case exchange.deadline {
        Some(deadline) if deadline <= now -> Stopped(Failed(describe(error)))
        _ -> Ended(progress(parser, count))
      }
    }
    Ok(albedo_http.Headers(..)) ->
      Stopped(Unreadable("the MCP server sent headers twice"))
    Ok(albedo_http.Data(bytes, final)) ->
      feed_events(exchange, connection, id, parser, count, bytes, final)
  }
}

fn feed_events(
  exchange: Exchange,
  connection: albedo_http.Connection,
  id: Option(Int),
  parser: sse.Parser,
  count: Int,
  bytes: BitArray,
  final: Bool,
) -> Read {
  let fed = case sse.feed(parser, bytes) {
    Error(_) -> Error(Nil)
    Ok(#(parser, frames)) if final ->
      sse.finish(parser)
      |> result.map(fn(more) { #(parser, list.append(frames, more)) })
      |> result.replace_error(Nil)
    Ok(fed) -> Ok(fed)
  }
  case fed {
    Error(Nil) -> Stopped(Unreadable("the MCP event stream is malformed"))
    Ok(#(parser, frames)) -> {
      let count = count + list.length(frames)
      let answered =
        list.any(frames, fn(frame) {
          case frame.name, frame.data {
            "", "" | "message", "" -> False
            "", data | "message", data -> deliver(exchange.sink, data, id)
            _, _ -> False
          }
        })
      case answered, final {
        True, _ -> Answered
        False, True -> Ended(progress(parser, count))
        False, False -> events(exchange, connection, id, parser, count)
      }
    }
  }
}

fn progress(parser: sse.Parser, count: Int) -> Progress {
  Progress(sse.last_event_id(parser), sse.retry(parser), count)
}

/// Passes on the messages in `text`; True when one answers `id`.
fn deliver(sink: Sink, text: String, id: Option(Int)) -> Bool {
  case jsonrpc.decode(text) {
    Error(Nil) -> False
    Ok(messages) -> {
      sink.received(messages, string.code_unit_size(text))
      list.any(messages, fn(message) {
        case message, id {
          jsonrpc.Response(answered, _), Some(id) -> answered == id
          _, _ -> False
        }
      })
    }
  }
}

fn receive(
  exchange: Exchange,
  connection: albedo_http.Connection,
) -> Result(albedo_http.Message, albedo_http.Error) {
  case exchange.deadline {
    Some(deadline) -> albedo_http.receive_until(connection, deadline)
    None -> albedo_http.receive(connection)
  }
}

/// The headers a GET for a stream carries: those of the connection's POSTs
/// without a body's, and the event to resume after.
fn stream_headers(
  headers: List(#(String, String)),
  last_event: String,
) -> List(#(String, String)) {
  let headers =
    list.filter(headers, fn(header) {
      header.0 != "content-type" && header.0 != "accept"
    })
  let headers = [#("accept", "text/event-stream"), ..headers]
  case last_event {
    "" -> headers
    last_event -> [#("last-event-id", last_event), ..headers]
  }
}

pub fn describe(error: albedo_http.Error) -> String {
  case error {
    albedo_http.InvalidUrl -> "the MCP server URL is invalid"
    albedo_http.InvalidHeaders -> "the MCP request headers are invalid"
    albedo_http.TransportError(reason) -> reason
    albedo_http.RequestRefused(reason) -> reason
    albedo_http.TimedOut -> "the MCP server timed out"
  }
}
