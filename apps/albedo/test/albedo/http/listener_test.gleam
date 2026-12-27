/// A slow first start and a bounded restart are timing races E2E cannot
/// set up on demand.
import albedo/http/http_api
import albedo/http/transport/listener
import albedo/lifecycle/server
import albedo_clock
import albedo_property
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/result
import gleam/string
import gleeunit/should
import mist

pub fn a_start_that_outlives_its_wait_never_comes_up_test() -> Nil {
  // The start never finishes, so the wait cannot lose a race with it on a
  // starved scheduler. Once the wait gives up, the keeper running the start
  // is gone, and a tree it would have started cannot come up later.
  let keepers = process.new_subject()
  listener.keep(
    0,
    fn() {
      process.send(keepers, process.self())
      process.sleep_forever()
      static_supervisor.new(static_supervisor.OneForOne)
      |> static_supervisor.start
    },
    50,
    listener.Always,
  )
  |> should.equal(Error(listener.TimedOut))
  case process.receive(keepers, 0) {
    Ok(keeper) -> process.is_alive(keeper) |> should.be_false
    // Killed before it ran the start at all.
    Error(Nil) -> Nil
  }
}

pub fn a_bounded_listener_stops_after_its_failed_restarts_test() -> Nil {
  let calls = process.new_subject()
  let stopped = process.new_subject()
  // What the first call runs is started and loaded here, before the keeper's
  // wait begins: under CI load, loading the tree's code inside that call
  // outlasted the wait on its own.
  let assert Ok(tree) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.start
  process.unlink(tree.pid)
  let _ = count("listener_test_calls")
  let _ = albedo_clock.monotonic_ms()
  let start = fn() {
    // The start runs in the keeper, so its process dictionary counts calls.
    let call = count("listener_test_calls")
    process.send(calls, #(call, albedo_clock.monotonic_ms()))
    case call {
      1 -> {
        process.link(tree.pid)
        Ok(tree)
      }
      _ -> Error(actor.InitFailed("port taken"))
    }
  }
  listener.keep(
    0,
    start,
    1000,
    listener.Bounded(2, fn() { process.send(stopped, Nil) }),
  )
  |> should.equal(Ok(Nil))
  let killed = albedo_clock.monotonic_ms()
  // The keeper prints each restart and the give-up to stderr, the three
  // `listener ...` lines every gate log shows; "port taken" is this start's.
  process.kill(tree.pid)
  // The keeper pauses 750 ms in all; the wait leaves a loaded host room, and
  // a miss says when each start ran.
  let gave_up = process.receive(stopped, 20_000)
  let starts = drain(calls, [])
  case gave_up {
    Ok(Nil) -> Nil
    Error(Nil) ->
      panic as {
        "no give-up 20 s after the kill; starts at ms after it: "
        <> string.inspect(list.map(starts, fn(start) { start.1 - killed }))
      }
  }
  list.map(starts, fn(start) { start.0 }) |> should.equal([1, 2, 3])
}

fn drain(
  calls: process.Subject(#(Int, Int)),
  seen: List(#(Int, Int)),
) -> List(#(Int, Int)) {
  case process.receive(calls, 0) {
    Ok(call) -> drain(calls, [call, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

fn count(key: String) -> Int {
  let call = case decode.run(get(key), decode.int) {
    Ok(previous) -> previous + 1
    Error(_) -> 1
  }
  put(key, call)
  call
}

@external(erlang, "erlang", "get")
fn get(key: String) -> Dynamic

@external(erlang, "erlang", "put")
fn put(key: String, value: Int) -> Dynamic

// ---- a real mist listener ----------------------------------------------------

type Socket

@external(erlang, "gen_tcp", "listen")
fn tcp_listen(port: Int, options: List(Dynamic)) -> Result(Socket, Dynamic)

@external(erlang, "inet", "port")
fn socket_port(socket: Socket) -> Result(Int, Dynamic)

@external(erlang, "gen_tcp", "close")
fn tcp_close(socket: Socket) -> Dynamic

@external(erlang, "gen_tcp", "connect")
fn tcp_connect(
  address: #(Int, Int, Int, Int),
  port: Int,
  options: List(Dynamic),
  timeout: Int,
) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "send")
fn tcp_send(socket: Socket, data: BitArray) -> Dynamic

@external(erlang, "gen_tcp", "recv")
fn tcp_recv(
  socket: Socket,
  length: Int,
  timeout: Int,
) -> Result(BitArray, Dynamic)

fn options() -> List(Dynamic) {
  [
    atom.to_dynamic(atom.create("binary")),
    to_dynamic(#(atom.create("active"), False)),
  ]
}

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

/// A port nothing listens on now.
fn free_port() -> Int {
  let assert Ok(socket) = tcp_listen(0, options())
  let assert Ok(port) = socket_port(socket)
  let _ = tcp_close(socket)
  port
}

fn hello(
  _: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  response.new(200)
  |> response.set_body(mist.Bytes(bytes_tree.from_string("hello")))
}

fn connect(port: Int) -> Result(Socket, Dynamic) {
  tcp_connect(#(127, 0, 0, 1), port, options(), 1000)
}

/// A whole response to one request on a fresh connection.
fn request_once(port: Int) -> Result(BitArray, Dynamic) {
  use socket <- result.try(connect(port))
  let _ = tcp_send(socket, <<"GET / HTTP/1.1\r\nhost: x\r\n\r\n":utf8>>)
  let answer = tcp_recv(socket, 0, 5000)
  let _ = tcp_close(socket)
  answer
}

/// A connection that sends nothing, or nothing more after a response, is
/// closed once mist's idle time passes, so idle clients cannot pin file
/// descriptors (vendor/mist/ALBEDO.md). The daemon keeps mist's 10 s; this
/// listener closes after 200 ms.
pub fn an_idle_connection_is_closed_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let port = free_port()
  let assert Ok(started) =
    mist.new(hello)
    |> mist.bind("127.0.0.1")
    |> mist.port(port)
    |> mist.idle_timeout(200)
    |> mist.after_start(fn(_, _, _) { Nil })
    |> mist.start
  process.unlink(started.pid)
  // Never a request.
  let assert Ok(silent) = connect(port)
  let began = albedo_clock.monotonic_ms()
  assert tcp_recv(silent, 0, 10_000)
    == Error(atom.to_dynamic(atom.create("closed")))
  let waited = albedo_clock.monotonic_ms() - began
  assert waited >= 150 && waited < 5000
  // A kept-alive connection after its response.
  let assert Ok(kept) = connect(port)
  let _ = tcp_send(kept, <<"GET / HTTP/1.1\r\nhost: x\r\n\r\n":utf8>>)
  let assert Ok(answer) = tcp_recv(kept, 0, 5000)
  assert string.starts_with(bit_string(answer), "HTTP/1.1 200")
  assert tcp_recv(kept, 0, 10_000)
    == Error(atom.to_dynamic(atom.create("closed")))
  process.kill(started.pid)
}

/// A listener tree that gives up must come back on the port it had: a port
/// the OS picked at each start would leave daemon.json naming one no client
/// can reach. The keeper restarts a real mist tree killed under it.
pub fn a_killed_listener_comes_back_on_its_port_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let port = free_port()
  let trees = process.new_subject()
  let assert Ok(Nil) =
    listener.keep(
      port,
      fn() {
        let started =
          mist.new(hello)
          |> mist.bind("127.0.0.1")
          |> mist.port(port)
          |> mist.after_start(fn(_, _, _) { Nil })
          |> mist.start
        case started {
          Ok(tree) -> process.send(trees, tree.pid)
          Error(_) -> Nil
        }
        started
      },
      10_000,
      listener.Always,
    )
  let assert Ok(first) = process.receive(trees, 1000)
  let assert Ok(_) = request_once(port)
  process.kill(first)
  let assert Ok(second) = process.receive(trees, 10_000)
    as "the keeper never restarted the listener"
  assert second != first
  let assert Ok(answer) = request_once(port)
  assert string.starts_with(bit_string(answer), "HTTP/1.1 200")
}

/// Upgrades an opening handshake at any path but /origin, which answers
/// with the Origin it read.
fn upgrade_or_origin(
  req: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  case request.path_segments(req) {
    ["origin"] ->
      response.new(200)
      |> response.set_body(
        mist.Bytes(bytes_tree.from_string(
          request.get_header(req, "origin") |> result.unwrap(""),
        )),
      )
    _ ->
      mist.websocket(
        req,
        fn(state, _, _) { mist.continue(state) },
        fn(_) { #(Nil, None) },
        fn(_) { Nil },
      )
  }
}

/// One request's response head and body on a fresh connection.
fn exchange(port: Int, request: String) -> String {
  let assert Ok(socket) = connect(port)
  let _ = tcp_send(socket, bit_array.from_string(request))
  let answer = tcp_recv(socket, 0, 5000) |> result.map(bit_string)
  let _ = tcp_close(socket)
  result.unwrap(answer, "")
}

fn handshake(version: String) -> String {
  "GET / HTTP/1.1\r\nhost: x\r\nupgrade: websocket\r\nconnection: Upgrade\r\n"
  <> "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
  <> "sec-websocket-version: "
  <> version
  <> "\r\n\r\n"
}

/// Shrunk by e2e/scenarios/clients/events_test.py's handshake property: stock mist upgraded
/// any request naming the Upgrade, key and version headers, whatever they
/// held, so version 8 got a 101 (vendor/mist/ALBEDO.md).
pub fn a_websocket_handshake_with_another_version_is_refused_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let port = free_port()
  let assert Ok(started) =
    mist.new(upgrade_or_origin)
    |> mist.bind("127.0.0.1")
    |> mist.port(port)
    |> mist.after_start(fn(_, _, _) { Nil })
    |> mist.start
  process.unlink(started.pid)
  let upgraded = exchange(port, handshake("13"))
  assert string.starts_with(upgraded, "HTTP/1.1 101")
  // RFC 6455 section 1.3's worked example.
  assert string.contains(
    string.lowercase(upgraded),
    "sec-websocket-accept: s3pplmbitxaq9kygzzhzrbk+xoo=",
  )
  assert string.starts_with(exchange(port, handshake("8")), "HTTP/1.1 400")
  process.kill(started.pid)
}

/// Shrunk by e2e/scenarios/clients/events_test.py's handshake property: stock mist kept only
/// the last line of a repeated field, so a request with a foreign and an
/// allowed Origin reached the daemon as the allowed one.
pub fn repeated_field_lines_reach_the_handler_combined_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let port = free_port()
  let assert Ok(started) =
    mist.new(upgrade_or_origin)
    |> mist.bind("127.0.0.1")
    |> mist.port(port)
    |> mist.after_start(fn(_, _, _) { Nil })
    |> mist.start
  process.unlink(started.pid)
  let answer =
    exchange(
      port,
      "GET /origin HTTP/1.1\r\nhost: x\r\norigin: https://evil.example\r\norigin: https://app.example\r\n\r\n",
    )
  assert string.ends_with(
    answer,
    "\r\n\r\nhttps://evil.example, https://app.example",
  )
  process.kill(started.pid)
}

/// Answers 200, or the refusal `server.body_length` gives the request's
/// framing.
fn framing(
  req: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let status = case
    server.body_length(req.headers, 1000, fn(status, _, _) { status })
  {
    Ok(_) -> 200
    Error(status) -> status
  }
  response.new(status)
  |> response.set_body(mist.Bytes(bytes_tree.from_string("")))
}

/// Shrunk by e2e/scenarios/clients/daemon_test.py's framing property: stock mist kept only the
/// last of two Content-Length lines, so the daemon read a body of either
/// length instead of refusing ambiguous framing, and kept the last of two
/// Host lines, which RFC 9112 section 3.2 refuses (vendor/mist/ALBEDO.md).
pub fn repeated_length_and_host_lines_are_refused_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let port = free_port()
  let assert Ok(started) =
    mist.new(framing)
    |> mist.bind("127.0.0.1")
    |> mist.port(port)
    |> mist.after_start(fn(_, _, _) { Nil })
    |> mist.start
  process.unlink(started.pid)
  let lengths =
    "GET / HTTP/1.1\r\nhost: x\r\ncontent-length: 0\r\ncontent-length: 0\r\n\r\n"
  assert string.starts_with(exchange(port, lengths), "HTTP/1.1 400")
  let hosts = "GET / HTTP/1.1\r\nhost: x\r\nhost: x\r\n\r\n"
  assert string.starts_with(exchange(port, hosts), "HTTP/1.1 400")
  assert string.starts_with(
    exchange(port, "GET / HTTP/1.1\r\nhost: x\r\ncontent-length: 0\r\n\r\n"),
    "HTTP/1.1 200",
  )
  process.kill(started.pid)
}

/// Shrunk by e2e/scenarios/clients/daemon_test.py's framing property: stock mist kept a
/// connection open after a request that said `Connection: close` until its
/// idle time ran out (RFC 9112 section 9.6).
pub fn a_request_that_says_close_closes_the_connection_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let port = free_port()
  let assert Ok(started) =
    mist.new(hello)
    |> mist.bind("127.0.0.1")
    |> mist.port(port)
    |> mist.after_start(fn(_, _, _) { Nil })
    |> mist.start
  process.unlink(started.pid)
  let assert Ok(socket) = connect(port)
  let _ =
    tcp_send(socket, <<
      "GET / HTTP/1.1\r\nhost: x\r\nconnection: keep-alive, Close\r\n\r\n":utf8,
    >>)
  let assert Ok(answer) = tcp_recv(socket, 0, 5000)
  assert string.starts_with(bit_string(answer), "HTTP/1.1 200")
  // Well inside mist's 10 s idle time.
  assert tcp_recv(socket, 0, 5000)
    == Error(atom.to_dynamic(atom.create("closed")))
  let _ = tcp_close(socket)
  process.kill(started.pid)
}

/// A client that writes its whole body before it reads, as API clients do,
/// must read the 413 for an oversized body rather than a reset: the server
/// reads and discards the rest first, whether the body declares its length
/// or arrives chunked.
pub fn an_oversized_body_is_answered_after_it_is_discarded_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let port = free_port()
  let assert Ok(started) =
    mist.new(oversized)
    |> mist.bind("127.0.0.1")
    |> mist.port(port)
    |> mist.after_start(fn(_, _, _) { Nil })
    |> mist.start
  process.unlink(started.pid)
  let body = <<0:size(8_388_608)-unit(8)>>
  let fixed =
    bit_array.concat([
      <<"POST / HTTP/1.1\r\nhost: x\r\ncontent-length: 8388608\r\n\r\n":utf8>>,
      body,
    ])
  assert string.starts_with(written_then_read(port, fixed), "HTTP/1.1 413")
  let chunk = <<"100000\r\n":utf8, 0:size(1_048_576)-unit(8), "\r\n":utf8>>
  let chunked =
    bit_array.concat([
      <<
        "POST / HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\n":utf8,
      >>,
      ..list.append(list.repeat(chunk, 8), [<<"0\r\n\r\n":utf8>>])
    ])
  assert string.starts_with(written_then_read(port, chunked), "HTTP/1.1 413")
  process.kill(started.pid)
}

/// Refuses a body over 1000 bytes with 413 once the rest is discarded.
fn oversized(
  req: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let declared =
    request.get_header(req, "content-length")
    |> result.try(int.parse)
    |> option.from_result
  let too_large = case declared {
    Some(length) -> length > 1000
    None -> http_api.read_chunked(req.body, 1000) == Error(mist.ExcessBody)
  }
  case too_large {
    True -> {
      http_api.discard(req.body, declared, 64_000_000)
      response.new(413)
      |> response.set_header("connection", "close")
      |> response.set_body(mist.Bytes(bytes_tree.from_string("too large")))
    }
    False -> hello(req)
  }
}

/// Writes all of `request` before reading, and answers what came back. A
/// client like httpc fails the whole request when its write fails, so the
/// write must succeed too.
fn written_then_read(port: Int, request: BitArray) -> String {
  let assert Ok(socket) = connect(port)
  assert tcp_send(socket, request) == atom.to_dynamic(atom.create("ok"))
  let answer = tcp_recv(socket, 0, 10_000) |> result.map(bit_string)
  let _ = tcp_close(socket)
  result.unwrap(answer, "")
}

fn bit_string(bits: BitArray) -> String {
  bit_array.to_string(bits) |> result.unwrap("")
}
