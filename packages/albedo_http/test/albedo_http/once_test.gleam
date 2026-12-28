//// open_once must inherit upstream method, request-guard and clock
//// contracts without inheriting pooled retries. E2E cannot inspect captured
//// guards or transport retry state or socket budgets, nor insert a refusal
//// immediately before HTTP write or malformed internal headers rejected by
//// public APIs.

import albedo_clock
import albedo_http
import albedo_http/guard_fixture.{KeepAlive}
import albedo_http/loopback
import albedo_http/socket
import albedo_protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/string
import gleam/string_tree

pub fn invalid_headers_never_connect_test() -> Nil {
  list.each(
    [
      [#("", "value")],
      [#("bad name", "value")],
      [#("name:injected", "value")],
      [#("name", "value\rInjected: yes")],
      [#("name", "value\nInjected: yes")],
    ],
    invalid_headers_never_connect,
  )
}

fn invalid_headers_never_connect(headers: List(#(String, String))) -> Nil {
  let listener = listen()
  use <- albedo_protect.finally(after: fn() { loopback.close(listener) })
  assert albedo_http.open_once(
      albedo_http.options(),
      url(listener, "/images"),
      headers,
      string_tree.from_string("payload"),
      2000,
    )
    == Error(albedo_http.InvalidHeaders)
  // A completed connect would be queued even with no acceptor running.
  case loopback.accept_within(listener, 0) {
    Ok(unexpected) -> {
      let _ = loopback.close(unexpected)
      panic as "invalid headers opened a connection"
    }
    Error(reason) -> {
      assert reason == loopback.timeout()
    }
  }
}

pub fn network_budget_ignores_scaled_clock_test() -> Nil {
  let previous = albedo_clock.scale()
  let fixture = guard_fixture.start(KeepAlive)
  albedo_clock.set_scale(10)
  use <- albedo_protect.finally(after: fn() {
    albedo_clock.set_scale(previous)
    guard_fixture.stop(fixture)
  })
  assert albedo_clock.delay_ms(2100) == 210
  let assert Ok(connection) =
    albedo_http.open_once(
      albedo_http.options(),
      guard_fixture.url(fixture),
      [],
      string_tree.from_string("payload"),
      2100,
    )
  use <- albedo_protect.finally(after: fn() { albedo_http.close(connection) })
  let assert Some(captured) = albedo_http.inspect(connection)
  assert captured.timeout == 2100
  assert send_timeout(captured.socket)
    == loopback.dynamic_of(Ok([#(atom.create("send_timeout"), 2100)]))
  assert !captured.replayable
  let assert Ok(albedo_http.Headers(200, _, False)) =
    albedo_http.receive(connection)
  assert albedo_http.receive(connection) == Ok(albedo_http.Data(<<"ok">>, True))
}

pub fn refused_guard_writes_no_bytes_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  use <- albedo_protect.finally(after: fn() { guard_fixture.stop(fixture) })
  let guard = fn(_) {
    assert guard_fixture.connected(fixture, 1)
    Error("cancelled before write")
  }
  assert albedo_http.open_once(
      guarded(guard),
      guard_fixture.url(fixture),
      [],
      string_tree.from_string("image prompt"),
      2000,
    )
    == Error(albedo_http.RequestRefused("cancelled before write"))
  assert guard_fixture.closed(fixture, 1)
  assert guard_fixture.stats(fixture) == #(1, 0, 0)
}

pub fn fresh_even_with_idle_connection_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  use <- albedo_protect.finally(after: fn() { guard_fixture.stop(fixture) })
  let url = guard_fixture.url(fixture)
  let assert Ok(first) =
    albedo_http.open(
      albedo_http.options(),
      url,
      [],
      string_tree.from_string("first"),
      2000,
    )
  finish(first)
  let assert Ok(second) =
    albedo_http.open_once(
      albedo_http.options(),
      url,
      [],
      string_tree.from_string("second"),
      2000,
    )
  use <- albedo_protect.finally(after: fn() { albedo_http.close(second) })
  assert guard_fixture.connected(fixture, 2)
  let assert Some(captured) = albedo_http.inspect(second)
  assert !captured.replayable
  assert guard_fixture.requested(fixture, 2)
}

pub fn post_guard_timeout_and_early_close_test() -> Nil {
  let listener = listen()
  let requests = process.new_subject()
  let server =
    process.spawn_unlinked(fn() {
      let assert Ok(socket) = loopback.accept(listener)
      process.send(requests, read_request(socket, <<>>))
      loopback.close(socket)
    })
  let monitor = process.monitor(server)
  use <- albedo_protect.finally(after: fn() {
    loopback.close(listener)
    process.kill(server)
    process.demonitor_process(monitor)
  })
  let guard = fn(_) { Ok(Nil) }
  let assert Ok(connection) =
    albedo_http.open_once(
      guarded(guard),
      url(listener, "/images"),
      [],
      string_tree.from_string("payload"),
      2100,
    )
  albedo_protect.finally(
    run: fn() {
      let assert Some(captured) = albedo_http.inspect(connection)
      assert captured.guard == Some(guard)
      assert captured.timeout == 2100
      assert !captured.replayable
      let assert Ok(request) = process.receive(requests, 10_000)
        as "the server read no request"
      let assert Ok(request) = bit_array.to_string(request)
      assert string.starts_with(request, "POST /images HTTP/1.1\r\n")
      assert string.contains(request, "content-length: 7\r\n")
      let assert Error(_) = albedo_http.receive(connection)
      // Failed reads cannot resurrect the side-effecting request.
      let assert Some(captured) = albedo_http.inspect(connection)
      assert !captured.replayable
      let assert Error(_) = albedo_http.receive(connection)
      Nil
    },
    after: fn() { albedo_http.close(connection) },
  )
  let ended =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down.reason })
    |> process.selector_receive(10_000)
  assert ended == Ok(process.Normal) as "the server did not finish"
}

/// The client's default options with `guard` as their admission check.
fn guarded(
  guard: fn(albedo_http.Peer) -> Result(Nil, String),
) -> albedo_http.Options {
  albedo_http.Options(..albedo_http.options(), guard: Some(guard))
}

fn finish(connection: albedo_http.Connection) -> Nil {
  use <- albedo_protect.finally(after: fn() { albedo_http.close(connection) })
  let assert Ok(albedo_http.Headers(200, _, False)) =
    albedo_http.receive(connection)
  assert albedo_http.receive(connection) == Ok(albedo_http.Data(<<"ok">>, True))
}

fn listen() -> loopback.Socket {
  let assert Ok(listener) =
    loopback.listen(0, [
      loopback.Binary,
      loopback.Ip(loopback.v4()),
      loopback.Active(False),
      loopback.Packet(loopback.Raw),
    ])
  listener
}

fn url(listener: loopback.Socket, path: String) -> String {
  "http://127.0.0.1:" <> int.to_string(loopback.port(listener)) <> path
}

/// The request head and at least the 7 bytes of its body.
fn read_request(socket: loopback.Socket, buffer: BitArray) -> BitArray {
  case has_head_and_body(buffer, 0) {
    True -> buffer
    False -> {
      let assert Ok(bytes) = loopback.recv(socket, 0, 10_000)
      read_request(socket, <<buffer:bits, bytes:bits>>)
    }
  }
}

fn has_head_and_body(buffer: BitArray, from: Int) -> Bool {
  case bit_array.slice(buffer, from, 4) {
    Ok(<<"\r\n\r\n">>) -> bit_array.byte_size(buffer) >= from + 4 + 7
    Ok(_) -> has_head_and_body(buffer, from + 1)
    Error(Nil) -> False
  }
}

fn send_timeout(socket: socket.Socket) -> Dynamic {
  getopts(socket, [atom.create("send_timeout")])
}

@external(erlang, "inet", "getopts")
fn getopts(socket: socket.Socket, options: List(atom.Atom)) -> Dynamic
