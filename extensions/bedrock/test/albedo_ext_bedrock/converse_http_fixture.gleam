//// A random-port, loopback-only disposable HTTP peer for the ConverseStream
//// pump. It accepts one connection, reads one request, then plays a script
//// of `Action`s and tells its owner when the connection has closed. No
//// credential, endpoint, or live state is involved.
////
//// It also builds AWS event-stream frames, records callback events in the
//// calling process, and raises and catches the one exception a callback
//// test throws.

import albedo_protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// One step of the peer's response.
pub type Action {
  /// The status line and headers of a chunked response.
  Headers
  /// One HTTP chunk holding these bytes.
  Send(BitArray)
  /// These bytes, unframed.
  Raw(BitArray)
  /// Stops the script if the client closes before the next fragment is due.
  WatchForClose(Int)
  /// The chunk that ends the body.
  Finish
  /// Reads one more request on the same connection.
  ReceiveRequest
  /// Closes the connection at once.
  Disconnect
}

pub opaque type Fixture {
  Fixture(peer: Pid, listener: Socket, url: String, closed: Subject(Nil))
}

/// Starts a peer that answers with `status` and `content_type` by playing
/// `actions`. With no `Disconnect`, it waits for the client to close.
pub fn start(
  status: Int,
  content_type: String,
  actions: List(Action),
) -> Fixture {
  let assert Ok(listener) =
    tcp_listen(0, [
      Binary,
      Ip(#(127, 0, 0, 1)),
      Active(False),
      Reuseaddr(True),
    ])
  let assert Ok(#(_, port)) = sockname(listener)
  let closed = process.new_subject()
  let peer =
    process.spawn_unlinked(fn() {
      case tcp_accept(listener, 10_000) {
        Ok(socket) -> {
          tcp_close(listener)
          assert inet_setopts(socket, [Nodelay(True)]) == ok()
          case request(socket, <<>>) {
            Ok(Nil) -> play(socket, status, content_type, actions, closed)
            Error(_) -> tcp_close(socket)
          }
        }
        Error(_) -> tcp_close(listener)
      }
    })
  let url = "http://127.0.0.1:" <> int.to_string(port) <> "/converse-stream"
  Fixture(peer, listener, url, closed)
}

pub fn url(fixture: Fixture) -> String {
  fixture.url
}

/// Stops the peer and its listener, whatever state they are in.
pub fn stop(fixture: Fixture) -> Nil {
  process.send_abnormal_exit(fixture.peer, atom.create("shutdown"))
  tcp_close(fixture.listener)
}

/// Whether the peer saw its connection close within five seconds.
pub fn await_closed(fixture: Fixture) -> Bool {
  process.receive(fixture.closed, 5000) == Ok(Nil)
}

/// Reads one request's head and its `content-length` body. A head without
/// exactly one `content-length` crashes the peer, closing the connection.
fn request(socket: Socket, buffer: BitArray) -> Result(Nil, Dynamic) {
  case head_end(buffer, 0) {
    Ok(end) -> {
      let assert Ok(head) = bit_array.slice(buffer, 0, end)
      let start = end + 4
      let assert Ok(body) =
        bit_array.slice(buffer, start, bit_array.byte_size(buffer) - start)
      let assert Ok(head) = bit_array.to_string(head)
      let assert [length] =
        string.split(head, "\r\n")
        |> list.filter_map(fn(line) {
          case string.split_once(line, ":") {
            Ok(#(name, value)) ->
              case string.lowercase(name) == "content-length" {
                True -> int.parse(string.trim(value))
                False -> Error(Nil)
              }
            Error(_) -> Error(Nil)
          }
        })
      request_body(socket, bit_array.byte_size(body), length)
    }
    Error(_) -> {
      use bytes <- result.try(tcp_recv(socket, 0, 10_000))
      request(socket, bit_array.append(buffer, bytes))
    }
  }
}

fn request_body(
  socket: Socket,
  read: Int,
  length: Int,
) -> Result(Nil, Dynamic) {
  case read >= length {
    True -> Ok(Nil)
    False -> {
      use bytes <- result.try(tcp_recv(socket, length - read, 10_000))
      request_body(socket, read + bit_array.byte_size(bytes), length)
    }
  }
}

/// Where the blank line that ends an HTTP head starts.
fn head_end(buffer: BitArray, at: Int) -> Result(Int, Nil) {
  case bit_array.slice(buffer, at, 4) {
    Ok(<<"\r\n\r\n">>) -> Ok(at)
    Ok(_) -> head_end(buffer, at + 1)
    Error(_) -> Error(Nil)
  }
}

fn play(
  socket: Socket,
  status: Int,
  content_type: String,
  actions: List(Action),
  closed: Subject(Nil),
) -> Nil {
  let next = fn(sent: Result(Nil, Dynamic), rest: List(Action)) {
    case sent {
      Ok(Nil) -> play(socket, status, content_type, rest, closed)
      Error(_) -> {
        tcp_close(socket)
        process.send(closed, Nil)
      }
    }
  }
  case actions {
    [Headers, ..rest] ->
      next(
        send(
          socket,
          bit_array.from_string(
            "HTTP/1.1 "
            <> int.to_string(status)
            <> " fixture\r\ncontent-type: "
            <> content_type
            <> "\r\ntransfer-encoding: chunked\r\n\r\n",
          ),
        ),
        rest,
      )
    [Send(bytes), ..rest] ->
      next(
        send(
          socket,
          bit_array.concat([
            bit_array.from_string(
              int.to_base16(bit_array.byte_size(bytes)) <> "\r\n",
            ),
            bytes,
            <<"\r\n">>,
          ]),
        ),
        rest,
      )
    [Raw(bytes), ..rest] -> next(send(socket, bytes), rest)
    [WatchForClose(ms), ..rest] -> next(watch_for_close(socket, ms), rest)
    [Finish, ..rest] -> next(send(socket, <<"0\r\n\r\n">>), rest)
    [ReceiveRequest, ..rest] -> next(request(socket, <<>>), rest)
    [Disconnect, ..] -> {
      tcp_close(socket)
      process.send(closed, Nil)
    }
    [] -> await_client_close(socket, closed)
  }
}

fn watch_for_close(socket: Socket, ms: Int) -> Result(Nil, Dynamic) {
  let assert Error(reason) = tcp_recv(socket, 0, ms)
    as "the client sent another request before the response ended"
  case reason == atom.to_dynamic(atom.create("timeout")) {
    True -> Ok(Nil)
    False -> Error(reason)
  }
}

/// Reads and drops whatever the client sends until it closes.
fn await_client_close(socket: Socket, closed: Subject(Nil)) -> Nil {
  case tcp_recv(socket, 0, 5000) {
    Ok(_) -> await_client_close(socket, closed)
    Error(reason) ->
      case reason == atom.to_dynamic(atom.create("timeout")) {
        True -> await_client_close(socket, closed)
        False -> {
          process.send(closed, Nil)
          tcp_close(socket)
        }
      }
  }
}

fn send(socket: Socket, bytes: BitArray) -> Result(Nil, Dynamic) {
  let sent = tcp_send(socket, bytes)
  case sent == ok() {
    True -> Ok(Nil)
    False -> {
      let #(_, reason): #(Dynamic, Dynamic) = coerce(sent)
      Error(reason)
    }
  }
}

// ---- event-stream frames ---------------------------------------------------

/// An AWS event-stream message with string headers and both checksums.
pub fn frame(headers: List(#(String, String)), payload: BitArray) -> BitArray {
  let headers =
    list.map(headers, fn(header) {
      let #(name, value) = header
      <<
        string.code_unit_size(name):size(8),
        name:utf8,
        7:size(8),
        string.code_unit_size(value):size(16),
        value:utf8,
      >>
    })
    |> bit_array.concat
  let headers_size = bit_array.byte_size(headers)
  let prelude = <<
    { 16 + headers_size + bit_array.byte_size(payload) }:size(32),
    headers_size:size(32),
  >>
  let message = <<
    prelude:bits,
    crc32(prelude):size(32),
    headers:bits,
    payload:bits,
  >>
  <<message:bits, crc32(message):size(32)>>
}

// ---- recorded callbacks ----------------------------------------------------

type EventsKey {
  ConverseHttpTestEvents
}

/// Records `event` in the calling process, after those already recorded.
pub fn record(event: event) -> Nil {
  let _ = put(ConverseHttpTestEvents, [event, ..recorded_newest_first()])
  Nil
}

/// The events recorded in the calling process, oldest first, which are then
/// forgotten.
pub fn events() -> List(event) {
  let events = recorded_newest_first()
  clear_events()
  list.reverse(events)
}

pub fn clear_events() -> Nil {
  let _ = erase(ConverseHttpTestEvents)
  Nil
}

fn recorded_newest_first() -> List(event) {
  let stored = get(ConverseHttpTestEvents)
  case stored == atom.to_dynamic(atom.create("undefined")) {
    True -> []
    False -> coerce(stored)
  }
}

// ---- a raising callback ----------------------------------------------------

fn callback_error() -> atom.Atom {
  atom.create("converse_fixture_callback")
}

/// Raises the exception `caught_callback` looks for.
pub fn raise_callback() -> a {
  erlang_error(callback_error())
}

/// Whether `run` raised `raise_callback`'s exception. Any other exception
/// passes through unchanged.
pub fn caught_callback(run: fn() -> a) -> Bool {
  case albedo_protect.rescue(run) {
    Ok(_) -> False
    Error(crash) ->
      case
        crash.class == atom.create("error")
        && crash.reason == atom.to_dynamic(callback_error())
      {
        True -> True
        False -> albedo_protect.raise(crash)
      }
  }
}

// ---- OTP calls -------------------------------------------------------------

/// The `gen_tcp` and `inet` options the peer uses, as OTP spells them. The
/// packet mode is left at its default, `raw`.
type SocketOption {
  Binary
  Ip(#(Int, Int, Int, Int))
  Active(Bool)
  Reuseaddr(Bool)
  Nodelay(Bool)
}

type Socket

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "gen_tcp", "listen")
fn tcp_listen(port: Int, options: List(SocketOption)) -> Result(Socket, Dynamic)

@external(erlang, "inet", "sockname")
fn sockname(socket: Socket) -> Result(#(Dynamic, Int), Dynamic)

@external(erlang, "gen_tcp", "accept")
fn tcp_accept(socket: Socket, timeout: Int) -> Result(Socket, Dynamic)

@external(erlang, "inet", "setopts")
fn inet_setopts(socket: Socket, options: List(SocketOption)) -> Dynamic

@external(erlang, "gen_tcp", "recv")
fn tcp_recv(
  socket: Socket,
  length: Int,
  timeout: Int,
) -> Result(BitArray, Dynamic)

// `ok` or `{error, Reason}`.
@external(erlang, "gen_tcp", "send")
fn tcp_send(socket: Socket, data: BitArray) -> Dynamic

@external(erlang, "gen_tcp", "close")
fn gen_tcp_close(socket: Socket) -> Dynamic

fn tcp_close(socket: Socket) -> Nil {
  let _ = gen_tcp_close(socket)
  Nil
}

@external(erlang, "erlang", "crc32")
fn crc32(bytes: BitArray) -> Int

@external(erlang, "erlang", "put")
fn put(key: EventsKey, value: List(event)) -> Dynamic

@external(erlang, "erlang", "get")
fn get(key: EventsKey) -> Dynamic

@external(erlang, "erlang", "erase")
fn erase(key: EventsKey) -> Dynamic

@external(erlang, "erlang", "error")
fn erlang_error(reason: atom.Atom) -> a

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
