//// A loopback HTTP/1.1 server for the client tests, plain or TLS, which
//// answers in one of several scripted ways and reports each request body
//// and how each connection ended to the process that started it.

import albedo_http
import albedo_http/loopback
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleam/string_tree

/// The longest wait for an event a test expects.
const event_ms = 10_000

pub type Mode {
  /// Accepts only on command, so `unopened` checks the backlog after open
  /// returns rather than racing an acceptor.
  HeaderProbe
  CloseDelimited
  /// Sends a whole close-delimited body, then closes.
  CloseEnds
  ChunkedTrickle
  ContentLength
  KeepAlive
  /// Closes the first connection when its second request arrives, then
  /// serves the next connection as `KeepAlive`.
  DropSecond
  /// Waits for the test to release each response's chunked terminator.
  HoldEnd
  SilentHead
  SilentBody
  CloseAfterHeaders
}

pub opaque type Fixture {
  Fixture(
    server: Pid,
    url: String,
    roots: List(Dynamic),
    reports: Reports,
    commands: Subject(Command),
  )
}

type Command {
  Unopened(reply: Subject(Bool))
  Headers(reply: Subject(String))
}

type SslSocket

/// A listening or connected socket, plain or TLS.
type Connection {
  Tcp(loopback.Socket)
  Tls(SslSocket)
}

type Reports {
  Reports(
    bodies: Subject(BitArray),
    endings: Subject(Result(Nil, Dynamic)),
    paused: Subject(Subject(Nil)),
  )
}

/// A plain server on an ephemeral loopback port.
pub fn start(mode: Mode) -> Fixture {
  let assert Ok(listener) =
    loopback.listen(0, [
      loopback.Binary,
      loopback.Active(False),
      loopback.Reuseaddr(True),
      loopback.Packet(loopback.Raw),
    ])
  let port = loopback.port(listener)
  let fixture = launch(Tcp(listener), mode, [])
  case mode {
    HeaderProbe -> {
      let assert Ok(Nil) =
        loopback.controlling_process(listener, fixture.server)
      Nil
    }
    _ -> Nil
  }
  Fixture(
    ..fixture,
    url: "http://127.0.0.1:" <> int.to_string(port) <> "/v1/chat?fixture=yes",
  )
}

/// A TLS server for localhost under a fresh test CA, which no system
/// trusts; `roots` returns it for a client to trust.
pub fn start_tls(mode: Mode) -> Fixture {
  let a = atom.create
  let assert Ok(_) = ensure_all_started(a("ssl"))
  let key = [
    as_dynamic(#(a("key"), #(a("namedCurve"), #(1, 2, 840, 10_045, 3, 1, 7)))),
    as_dynamic(#(a("digest"), a("sha256"))),
  ]
  // A subjectAltName extension for localhost, as public_key's 'Extension'
  // record.
  let name =
    as_dynamic(
      #(a("Extension"), #(2, 5, 29, 17), False, [
        #(a("dNSName"), charlist.from_string("localhost")),
      ]),
    )
  let chain = fn(peer) {
    maps_from_list([
      #(a("root"), as_dynamic(key)),
      #(a("intermediates"), as_dynamic([])),
      #(a("peer"), as_dynamic(peer)),
    ])
  }
  let data =
    pkix_test_data(
      maps_from_list([
        #(
          a("server_chain"),
          chain([as_dynamic(#(a("extensions"), [name])), ..key]),
        ),
        #(a("client_chain"), chain(key)),
      ]),
    )
  let assert Ok(#(server, client)) =
    decode.run(data, {
      use server <- decode.field(
        a("server_config"),
        decode.list(decode.dynamic),
      )
      use client <- decode.field(a("client_config"), decode.dynamic)
      decode.success(#(server, client))
    })
  let assert Ok(roots) =
    decode.run(
      proplists_get_value(a("cacerts"), client),
      decode.list(decode.dynamic),
    )
  let assert Ok(listener) =
    ssl_listen(0, [
      as_dynamic(a("binary")),
      as_dynamic(#(a("active"), False)),
      as_dynamic(#(a("reuseaddr"), True)),
      ..server
    ])
  let assert Ok(#(_, port)) = ssl_sockname(listener)
  let fixture = launch(Tls(listener), mode, roots)
  Fixture(
    ..fixture,
    url: "https://localhost:" <> int.to_string(port) <> "/v1/chat",
  )
}

fn launch(listener: Connection, mode: Mode, roots: List(Dynamic)) -> Fixture {
  let reports =
    Reports(process.new_subject(), process.new_subject(), process.new_subject())
  let ready = process.new_subject()
  let server =
    process.spawn_unlinked(fn() {
      let commands = process.new_subject()
      process.send(ready, commands)
      serve(listener, reports, commands, mode)
    })
  let assert Ok(commands) = process.receive(ready, event_ms)
  Fixture(server, "", roots, reports, commands)
}

pub fn url(fixture: Fixture) -> String {
  fixture.url
}

/// The DER roots a TLS fixture's certificate chains to.
pub fn roots(fixture: Fixture) -> List(Dynamic) {
  fixture.roots
}

/// The next request body the server read, or `<<>>` after 10 seconds.
pub fn await_body(fixture: Fixture) -> BitArray {
  process.receive(fixture.reports.bodies, event_ms) |> result.unwrap(<<>>)
}

/// Whether the next connection the server served was closed by the
/// client, rather than failing, within 10 seconds.
pub fn await_closed(fixture: Fixture) -> Bool {
  process.receive(fixture.reports.endings, event_ms) == Ok(Ok(Nil))
}

/// The server cannot send the next fragment until the client releases it.
pub fn paused(fixture: Fixture) -> Subject(Nil) {
  let assert Ok(resume) = process.receive(fixture.reports.paused, event_ms)
  resume
}

fn pause(reports: Reports) -> Nil {
  let resume = process.new_subject()
  process.send(reports.paused, resume)
  let assert Ok(Nil) = process.receive(resume, event_ms)
  Nil
}

pub fn stop(fixture: Fixture) -> Nil {
  process.kill(fixture.server)
}

/// Whether a header-probe server's backlog holds no connection.
pub fn unopened(fixture: Fixture) -> Bool {
  let reply = process.new_subject()
  process.send(fixture.commands, Unopened(reply))
  process.receive(reply, event_ms) |> result.unwrap(False)
}

/// Accepts the waiting connection of a header-probe server and answers its
/// request head.
pub fn await_headers(fixture: Fixture) -> String {
  let reply = process.new_subject()
  process.send(fixture.commands, Headers(reply))
  let assert Ok(headers) = process.receive(reply, event_ms)
    as "the header probe timed out"
  headers
}

/// A process that holds a connection to `fixture` after reading its
/// response's headers, until it is killed.
pub fn owner_after_headers(fixture: Fixture) -> Pid {
  let ready = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      let assert Ok(connection) =
        albedo_http.open(
          albedo_http.options(),
          fixture.url,
          [],
          string_tree.new(),
          event_ms,
        )
      let assert Ok(albedo_http.Headers(200, _, False)) =
        albedo_http.receive(connection)
      process.send(ready, Nil)
      process.sleep_forever()
    })
  let monitor = process.monitor(owner)
  let started =
    process.new_selector()
    |> process.select_map(ready, fn(_) { Ok(Nil) })
    |> process.select_specific_monitor(monitor, fn(down) { Error(down.reason) })
    |> process.selector_receive(event_ms)
  process.demonitor_process(monitor)
  case started {
    Ok(Ok(Nil)) -> owner
    Ok(Error(reason)) ->
      panic as { "the transport owner failed: " <> string.inspect(reason) }
    Error(Nil) -> {
      process.kill(owner)
      panic as "the transport owner was not ready"
    }
  }
}

/// Kills `owner`; whether it died of the kill within 10 seconds.
pub fn kill_owner(owner: Pid) -> Bool {
  let monitor = process.monitor(owner)
  process.kill(owner)
  let reason =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down.reason })
    |> process.selector_receive(event_ms)
  reason == Ok(process.Killed)
}

@external(erlang, "zstd", "decompress")
fn zstd_decompress(bytes: BitArray) -> Dynamic

pub fn unzstd(bytes: BitArray) -> BitArray {
  iolist_to_binary(zstd_decompress(bytes))
}

@external(erlang, "zlib", "gunzip")
pub fn gunzip(bytes: BitArray) -> BitArray

// Every mode but DropSecond takes one connection and closes the listener,
// so a second request can only arrive on a kept-alive connection.
fn serve(
  listener: Connection,
  reports: Reports,
  commands: Subject(Command),
  mode: Mode,
) -> Nil {
  case mode, listener {
    HeaderProbe, Tcp(socket) -> header_probe(socket, reports, commands)
    CloseAfterHeaders, _ -> {
      let assert Ok(socket) = accept(listener)
      close(listener)
      let _ = read_headers(socket, <<>>)
      // Unread body bytes make the close reset the connection.
      close(socket)
    }
    DropSecond, _ ->
      case accept(listener) {
        Ok(first) -> {
          let assert Ok(body) = read_request(first, <<>>)
          process.send(reports.bodies, body)
          let assert Ok(Nil) = send(first, length_response)
          let assert Ok(_) = read_request(first, <<>>)
          close(first)
          serve(listener, reports, commands, KeepAlive)
        }
        Error(_) -> close(listener)
      }
    _, _ ->
      case accept(listener) {
        Ok(socket) -> {
          close(listener)
          case read_request(socket, <<>>) {
            Ok(body) -> {
              process.send(reports.bodies, body)
              respond(socket, mode, reports)
            }
            Error(reason) -> process.send(reports.endings, Error(reason))
          }
        }
        Error(_) -> close(listener)
      }
  }
}

fn header_probe(
  listener: loopback.Socket,
  reports: Reports,
  commands: Subject(Command),
) -> Nil {
  case process.receive_forever(commands) {
    Unopened(reply) -> {
      process.send(reply, case loopback.accept_within(listener, 0) {
        Error(reason) -> reason == loopback.timeout()
        Ok(socket) -> {
          let _ = loopback.close(socket)
          False
        }
      })
      header_probe(listener, reports, commands)
    }
    Headers(reply) -> {
      let assert Ok(socket) = loopback.accept_within(listener, event_ms)
      let assert Ok(head) = bit_array.to_string(read_headers(Tcp(socket), <<>>))
      process.send(reply, head)
      respond(Tcp(socket), ContentLength, reports)
      let _ = loopback.close(listener)
      Nil
    }
  }
}

fn read_headers(socket: Connection, read: BitArray) -> BitArray {
  case head_end(read, 0) {
    Ok(end) -> {
      let assert Ok(head) = bit_array.slice(read, 0, end + 4)
      head
    }
    Error(Nil) -> {
      let assert Ok(bytes) = recv(socket, 0)
      read_headers(socket, <<read:bits, bytes:bits>>)
    }
  }
}

fn accept(listener: Connection) -> Result(Connection, Dynamic) {
  case listener {
    Tcp(socket) -> loopback.accept_within(socket, event_ms) |> result.map(Tcp)
    Tls(socket) -> {
      use accepted <- result.try(ssl_transport_accept(socket, event_ms))
      ssl_handshake(accepted, event_ms) |> result.map(Tls)
    }
  }
}

fn send(socket: Connection, bytes: BitArray) -> Result(Nil, Dynamic) {
  case socket {
    Tcp(socket) -> loopback.send(socket, bytes)
    Tls(socket) -> loopback.ok_or_error(ssl_send(socket, bytes))
  }
}

fn recv(socket: Connection, length: Int) -> Result(BitArray, Dynamic) {
  case socket {
    Tcp(socket) -> loopback.recv(socket, length, event_ms)
    Tls(socket) -> ssl_recv(socket, length, event_ms)
  }
}

fn close(socket: Connection) -> Nil {
  let _ = case socket {
    Tcp(socket) -> loopback.close(socket)
    Tls(socket) -> ssl_close(socket)
  }
  Nil
}

fn read_request(
  socket: Connection,
  read: BitArray,
) -> Result(BitArray, Dynamic) {
  case head_end(read, 0) {
    Ok(end) -> {
      let assert Ok(head) = bit_array.slice(read, 0, end)
      let assert Ok(head) = bit_array.to_string(head)
      let size = bit_array.byte_size(read) - end - 4
      let assert Ok(rest) = bit_array.slice(read, end + 4, size)
      read_body(socket, rest, content_length(head))
    }
    Error(Nil) -> {
      use bytes <- result.try(recv(socket, 0))
      read_request(socket, <<read:bits, bytes:bits>>)
    }
  }
}

fn head_end(bytes: BitArray, from: Int) -> Result(Int, Nil) {
  case bit_array.slice(bytes, from, 4) {
    Ok(<<"\r\n\r\n">>) -> Ok(from)
    Ok(_) -> head_end(bytes, from + 1)
    Error(Nil) -> Error(Nil)
  }
}

fn content_length(head: String) -> Int {
  string.split(head, "\r\n")
  |> list.find_map(fn(line) {
    case string.split_once(line, ":") {
      Ok(#(name, value)) ->
        case string.lowercase(string.trim(name)) {
          "content-length" -> int.parse(string.trim(value))
          _ -> Error(Nil)
        }
      Error(Nil) -> Error(Nil)
    }
  })
  |> result.unwrap(0)
}

fn read_body(
  socket: Connection,
  body: BitArray,
  length: Int,
) -> Result(BitArray, Dynamic) {
  let size = bit_array.byte_size(body)
  case size >= length {
    True -> {
      let assert Ok(body) = bit_array.slice(body, 0, length)
      Ok(body)
    }
    False -> {
      use bytes <- result.try(recv(socket, length - size))
      read_body(socket, <<body:bits, bytes:bits>>, length)
    }
  }
}

const length_response = <<
  "HTTP/1.1 200 OK\r\ncontent-length: 16\r\n\r\nhello world, all",
>>

fn respond(socket: Connection, mode: Mode, reports: Reports) -> Nil {
  case mode, socket {
    ChunkedTrickle, Tcp(port) -> {
      let _ = loopback.setopts(port, [loopback.Nodelay(True)])
      let response = <<
        "HTTP/1.1 100 Continue\r\n\r\n",
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n",
        "Transfer-Encoding: chunked\r\n\r\n",
        "5;name=value\r\nhello\r\n1\r\n \r\nA\r\nworld, all\r\n",
        "0\r\nx-trailer: yes\r\n\r\n",
      >>
      list.each(bytes(response), fn(byte) {
        // Neither a new request nor a close may interrupt the trickle.
        assert loopback.recv(port, 0, 1) == Error(loopback.timeout())
        let assert Ok(Nil) = send(socket, <<byte>>)
        Nil
      })
      wait_for_close(socket, reports)
    }
    KeepAlive, _ -> {
      let assert Ok(Nil) = send(socket, length_response)
      next_request(socket, KeepAlive, reports)
    }
    HoldEnd, _ -> respond_until_released(socket, reports)
    SilentHead, _ -> wait_for_close(socket, reports)
    SilentBody, _ -> {
      let assert Ok(Nil) =
        send(socket, <<"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n">>)
      pause(reports)
      let assert Ok(Nil) =
        send(socket, <<"10\r\nhello world, all\r\n0\r\n\r\n">>)
      wait_for_close(socket, reports)
    }
    CloseDelimited, _ -> {
      let assert Ok(Nil) =
        send(socket, <<
          "HTTP/1.0 200 OK\r\ncontent-type: application/octet-stream\r\n\r\n",
        >>)
      wait_for_close(socket, reports)
    }
    CloseEnds, _ -> {
      let assert Ok(Nil) = send(socket, <<"HTTP/1.0 200 OK\r\n\r\n">>)
      pause(reports)
      let assert Ok(Nil) = send(socket, <<"hello world, all">>)
      close(socket)
    }
    _, _ -> {
      let assert Ok(Nil) = send(socket, length_response)
      wait_for_close(socket, reports)
    }
  }
}

fn bytes(data: BitArray) -> List(Int) {
  case data {
    <<byte, rest:bytes>> -> [byte, ..bytes(rest)]
    _ -> []
  }
}

fn respond_until_released(socket: Connection, reports: Reports) -> Nil {
  let assert Ok(Nil) =
    send(socket, <<
      "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n10\r\nhello world, all\r\n",
    >>)
  pause(reports)
  case send(socket, <<"0\r\n\r\n">>) {
    Ok(Nil) -> next_request(socket, HoldEnd, reports)
    Error(reason) -> {
      assert reason == loopback.closed()
      process.send(reports.endings, Ok(Nil))
    }
  }
}

fn next_request(socket: Connection, mode: Mode, reports: Reports) -> Nil {
  case read_request(socket, <<>>) {
    Ok(body) -> {
      process.send(reports.bodies, body)
      respond(socket, mode, reports)
    }
    Error(reason) ->
      process.send(reports.endings, case reason == loopback.closed() {
        True -> Ok(Nil)
        False -> Error(reason)
      })
  }
}

fn wait_for_close(socket: Connection, reports: Reports) -> Nil {
  case recv(socket, 0) {
    Ok(_) -> wait_for_close(socket, reports)
    Error(reason) ->
      case reason == loopback.closed(), reason == loopback.timeout() {
        True, _ -> {
          process.send(reports.endings, Ok(Nil))
          close(socket)
        }
        _, True -> wait_for_close(socket, reports)
        False, False -> {
          process.send(reports.endings, Error(reason))
          close(socket)
        }
      }
  }
}

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(data: Dynamic) -> BitArray

@external(erlang, "maps", "from_list")
fn maps_from_list(pairs: List(#(atom.Atom, a))) -> Dynamic

@external(erlang, "public_key", "pkix_test_data")
fn pkix_test_data(chains: Dynamic) -> Dynamic

@external(erlang, "proplists", "get_value")
fn proplists_get_value(key: atom.Atom, list: Dynamic) -> Dynamic

@external(erlang, "application", "ensure_all_started")
fn ensure_all_started(application: atom.Atom) -> Result(Dynamic, Dynamic)

@external(erlang, "ssl", "listen")
fn ssl_listen(port: Int, options: List(Dynamic)) -> Result(SslSocket, Dynamic)

@external(erlang, "ssl", "sockname")
fn ssl_sockname(socket: SslSocket) -> Result(#(Dynamic, Int), Dynamic)

@external(erlang, "ssl", "transport_accept")
fn ssl_transport_accept(
  socket: SslSocket,
  timeout_ms: Int,
) -> Result(SslSocket, Dynamic)

@external(erlang, "ssl", "handshake")
fn ssl_handshake(
  socket: SslSocket,
  timeout_ms: Int,
) -> Result(SslSocket, Dynamic)

@external(erlang, "ssl", "send")
fn ssl_send(socket: SslSocket, bytes: BitArray) -> Dynamic

@external(erlang, "ssl", "recv")
fn ssl_recv(
  socket: SslSocket,
  length: Int,
  timeout_ms: Int,
) -> Result(BitArray, Dynamic)

@external(erlang, "ssl", "close")
fn ssl_close(socket: SslSocket) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn as_dynamic(value: a) -> Dynamic
