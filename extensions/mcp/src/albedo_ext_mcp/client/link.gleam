//// The transport one MCP connection runs over: a stdio server's port or a unix
//// socket, both a single channel of newline-delimited frames, or a streamable
//// HTTP endpoint, where each message and each stream has a worker of its own.
//// `albedo_ext_mcp/client` owns the connection: it opens the link from its own
//// process, which then owns the channel, and keeps track of the workers.

import albedo_ext_mcp/client/client_protocol.{type Channel, type Era, Legacy} as protocol
import albedo_ext_mcp/protocol/http
import albedo_http/buffered
import albedo_ports
import albedo_ports/subprocess
import albedo_ports/unix_socket
import albedo_sdk/mcp_check.{type Kind}
import albedo_sdk/network_context
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Pid, type Selector}
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string_tree.{type StringTree}

/// How long closing an HTTP session waits for its DELETE.
const delete_ms = 1500

/// An HTTP endpoint's sign-in, as `protocol.authorized` takes it: the bearer
/// token for a request, and the record of a challenge it could not get past.
pub type SignIn =
  #(
    fn(Option(String)) -> Result(Option(String), String),
    fn(Int, String) -> String,
  )

pub opaque type Link {
  Pipe(port: Port)
  Wire(socket: unix_socket.Socket)
  Web(
    url: String,
    headers: List(#(String, String)),
    sign_in: Option(SignIn),
    session: Option(String),
  )
}

/// Runs a stdio server and opens its port, or says why it did not start.
pub fn program(
  executable: String,
  arguments: List(String),
  environment: subprocess.PortEnvironment,
) -> Result(Link, #(String, Kind)) {
  protocol.open_port(executable, arguments, environment)
  |> result.map(Pipe)
  |> result.map_error(fn(reason) { #(reason, mcp_check.Unstartable) })
}

/// Connects to the server at the unix socket `path` within `timeout` ms.
pub fn socket(path: String, timeout: Int) -> Result(Link, #(String, Kind)) {
  case unix_socket.connect(path, protocol.line_bytes, timeout) {
    Ok(socket) -> Ok(Wire(socket))
    Error(unix_socket.TimedOut) ->
      Error(#(
        "the MCP server did not accept the connection in time",
        mcp_check.TimedOut,
      ))
    Error(unix_socket.Failed(reason)) -> Error(#(reason, mcp_check.Unreachable))
  }
}

/// An HTTP endpoint, not contacted until the first message goes out.
pub fn endpoint(
  url: String,
  headers: List(#(String, String)),
  sign_in: Option(SignIn),
) -> Link {
  Web(url, headers, sign_in, None)
}

/// Whether the server is reached over HTTP, where every message is answered
/// and a stream can be closed on its own.
pub fn over_http(link: Link) -> Bool {
  case link {
    Web(..) -> True
    Pipe(_) | Wire(_) -> False
  }
}

/// `link` with the session `id` an HTTP server assigned on every later
/// request. A byte channel has no sessions.
pub fn in_session(link: Link, id: String) -> Link {
  case link {
    Web(..) -> Web(..link, session: Some(id))
    Pipe(_) | Wire(_) -> link
  }
}

/// `selector` hearing what a byte channel reports next. HTTP workers report
/// through their own callbacks instead. A port's process hears every other
/// message as `protocol.Other`.
pub fn select(
  selector: Selector(message),
  link: Link,
  heard: fn(Channel) -> message,
) -> Selector(message) {
  case link {
    Pipe(port) ->
      selector
      |> albedo_ports.select(port, fn(event) { heard(protocol.classify(event)) })
      |> process.select_other(fn(_) { heard(protocol.Other) })
    Wire(socket) -> {
      // One line a pass: the rest waits in the socket until the loop is back.
      unix_socket.ready(socket)
      unix_socket.select(selector, socket, fn(event) {
        heard(protocol.classify_socket(event))
      })
    }
    Web(..) -> selector
  }
}

/// Sends one frame. Over HTTP a worker, returned, posts it; `id` is the
/// request it carries, whose response the worker waits for up to `timeout`
/// ms. The worker hands `posted` how the POST ended, or why it was refused
/// for want of a sign-in. Error when a byte channel's peer stopped reading.
pub fn send(
  link: Link,
  era: Option(Era),
  id: Option(Int),
  frame: StringTree,
  headers: List(#(String, String)),
  timeout: Int,
  sink: http.Sink,
  posted: fn(Result(http.Outcome, String)) -> Nil,
) -> Result(Option(Pid), String) {
  case link {
    Pipe(port) ->
      albedo_ports.send(port, protocol.frame_line(frame))
      |> result.replace(None)
    Wire(socket) ->
      unix_socket.send(socket, protocol.frame_line(frame))
      |> result.replace(None)
    Web(url, base, sign_in, session) -> {
      let headers = protocol.post_headers(base, session, era, headers)
      let resumable = case era {
        Some(Legacy(_)) -> True
        _ -> False
      }
      let in_session = session != None
      let worker =
        network_context.spawn(fn() {
          protocol.authorized(sign_in, headers, fn(headers) {
            http.post(
              url,
              headers,
              frame,
              id,
              in_session,
              resumable,
              timeout,
              sink,
            )
          })
          |> posted
        })
      Ok(Some(worker))
    }
  }
}

/// Over HTTP, starts a worker that holds the stream `how` opens, reading
/// messages of at most `limit` bytes. It hands `ended` how the stream ended,
/// or why it was refused for want of a sign-in. A byte channel has no streams
/// of its own.
pub fn listen(
  link: Link,
  era: Option(Era),
  how: http.Listen,
  headers: List(#(String, String)),
  limit: Int,
  sink: http.Sink,
  ended: fn(Result(http.StreamEnd, String)) -> Nil,
) -> Option(Pid) {
  case link {
    Pipe(_) | Wire(_) -> None
    Web(url, base, sign_in, session) -> {
      let headers = protocol.post_headers(base, session, era, headers)
      let in_session = session != None
      let worker =
        network_context.spawn(fn() {
          protocol.authorized_stream(sign_in, headers, fn(headers) {
            http.listen(url, headers, how, in_session, sink, limit)
          })
          |> ended
        })
      Some(worker)
    }
  }
}

/// Closes a byte channel, which for a stdio server closes its stdin and so
/// ends it, or deletes an HTTP session. The workers are the client's to stop.
pub fn close(link: Link, era: Option(Era)) -> Nil {
  case link {
    Pipe(port) -> albedo_ports.close(port)
    Wire(socket) -> unix_socket.close(socket)
    Web(url, headers, sign_in, Some(session)) -> {
      let _deleted =
        buffered.send(
          network_context.connection_options(),
          "DELETE",
          url,
          protocol.post_headers(headers, Some(session), era, [])
            |> protocol.bearer(current_token(sign_in)),
          None,
          buffered.Timeouts(delete_ms, delete_ms),
          follow_redirects: False,
        )
      Nil
    }
    Web(session: None, ..) -> Nil
  }
}

/// The bearer token a request without a refusal to answer may carry.
fn current_token(sign_in: Option(SignIn)) -> Option(String) {
  option.then(sign_in, fn(sign_in) {
    sign_in.0(None) |> option.from_result |> option.flatten
  })
}
