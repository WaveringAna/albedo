//// These real loopback probes catch pre-write admission and pooled implicit
//// replay bugs. Daemon E2E cannot insert a trusted host callback between
//// socket acquisition and the first HTTP write.

import albedo_clock
import albedo_http
import albedo_http/address
import albedo_http/guard_fixture.{type Fixture, DropSecond, KeepAlive}
import albedo_http/loopback
import albedo_http/route
import albedo_http/scripted
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import gleam/uri
import gleeunit/should

type Guard =
  fn(albedo_http.Peer) -> Result(Nil, String)

fn open(
  fixture: Fixture,
  guard: Option(Guard),
) -> Result(albedo_http.Connection, albedo_http.Error) {
  albedo_http.open(
    albedo_http.Options(..albedo_http.options(), guard:),
    guard_fixture.url(fixture),
    [],
    string_tree.from_string("payload"),
    2000,
  )
}

fn get(
  fixture: Fixture,
  guard: Option(Guard),
) -> Result(BitArray, albedo_http.Error) {
  use connection <- result.try(open(fixture, guard))
  use <- albedo_http.with_connection(connection)
  let assert Ok(albedo_http.Headers(200, _, False)) =
    albedo_http.receive(connection)
  let assert Ok(albedo_http.Data(bytes, True)) = albedo_http.receive(connection)
  guard_fixture.connected(fixture, 1) |> should.be_true
  Ok(bytes)
}

fn refuse(fixture: Fixture, count: Int, reason: String) -> Result(Nil, String) {
  guard_fixture.connected(fixture, count) |> should.be_true
  Error(reason)
}

fn expect_refused(
  fixture: Fixture,
  guard: Guard,
  count: Int,
  reason: String,
) -> Nil {
  let assert Error(error) = open(fixture, Some(guard))
  error |> should.equal(albedo_http.RequestRefused(reason))
  guard_fixture.closed(fixture, count) |> should.be_true
}

/// Makes one request on a connection of its own, outside the pool, and returns
/// its size in bytes. The peer accepts in order, so once this is answered its
/// counts include every connection made before.
fn fence(fixture: Fixture) -> Int {
  let assert Ok(uri.Uri(port: Some(port), ..)) =
    uri.parse(guard_fixture.url(fixture))
  let assert Ok(socket) =
    tcp_connect(loopback.v4(), port, [
      loopback.Binary,
      loopback.Active(False),
    ])
  let request = <<"GET /fence HTTP/1.1\r\ncontent-length: 0\r\n\r\n">>
  let assert Ok(Nil) = loopback.send(socket, request)
  let assert Ok(<<"HTTP/1.1 200 OK", _:bytes>>) =
    loopback.recv(socket, 0, 10_000)
  let _ = loopback.close(socket)
  bit_array.byte_size(request)
}

@external(erlang, "gen_tcp", "connect")
fn tcp_connect(
  address: Dynamic,
  port: Int,
  options: List(loopback.Option),
) -> Result(loopback.Socket, Dynamic)

pub fn rejection_sees_connected_peer_and_writes_zero_bytes_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  expect_refused(
    fixture,
    fn(_) { refuse(fixture, 1, "not admitted") },
    1,
    "not admitted",
  )
  guard_fixture.stats(fixture) |> should.equal(#(1, 0, 0))
  guard_fixture.stop(fixture)
}

pub fn raised_guard_has_safe_constant_and_discards_socket_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  expect_refused(
    fixture,
    fn(_) {
      guard_fixture.connected(fixture, 1) |> should.be_true
      guard_fixture.raise_guard()
    },
    1,
    "request guard failed",
  )
  guard_fixture.stats(fixture) |> should.equal(#(1, 0, 0))
  // A failed guard must not leak into the next unguarded request.
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  guard_fixture.requested(fixture, 1) |> should.be_true
  guard_fixture.connected(fixture, 2) |> should.be_true
  guard_fixture.stats(fixture).0 |> should.equal(2)
  guard_fixture.stop(fixture)
}

pub fn next_logical_request_checks_new_guard_and_reuses_socket_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  get(
    fixture,
    Some(fn(_) {
      guard_fixture.connected(fixture, 1) |> should.be_true
      guard_fixture.record(fixture, "first")
      Ok(Nil)
    }),
  )
  |> should.equal(Ok(<<"ok">>))
  get(
    fixture,
    Some(fn(_) {
      guard_fixture.record(fixture, "second")
      Ok(Nil)
    }),
  )
  |> should.equal(Ok(<<"ok">>))
  guard_fixture.requested(fixture, 2) |> should.be_true
  guard_fixture.stats(fixture).0 |> should.equal(1)
  guard_fixture.stats(fixture).1 |> should.equal(2)
  guard_fixture.events(fixture) |> should.equal(["first", "second"])
  guard_fixture.stop(fixture)
}

pub fn cached_socket_rejection_has_no_fresh_fallback_or_http_write_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  guard_fixture.requested(fixture, 1) |> should.be_true
  let before = guard_fixture.stats(fixture)
  expect_refused(
    fixture,
    fn(_) {
      guard_fixture.record(fixture, "rejected")
      refuse(fixture, 1, "expired")
    },
    1,
    "expired",
  )
  guard_fixture.stats(fixture) |> should.equal(before)
  guard_fixture.events(fixture) |> should.equal(["rejected"])
  guard_fixture.stop(fixture)
}

pub fn guarded_cached_send_failure_has_no_fresh_fallback_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  guard_fixture.requested(fixture, 1) |> should.be_true
  let before = guard_fixture.stats(fixture)
  let assert Error(albedo_http.TransportError(_)) =
    open(
      fixture,
      Some(fn(_) {
        guard_fixture.record(fixture, "closed before write")
        guard_fixture.close_client_socket(fixture)
      }),
    )
  guard_fixture.closed(fixture, 1) |> should.be_true
  guard_fixture.stats(fixture) |> should.equal(before)
  guard_fixture.events(fixture) |> should.equal(["closed before write"])
  guard_fixture.stop(fixture)
}

pub fn cached_close_before_response_never_replays_guarded_request_test() -> Nil {
  let fixture = guard_fixture.start(DropSecond)
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  let assert Ok(connection) =
    open(
      fixture,
      Some(fn(_) {
        guard_fixture.record(fixture, "once")
        Ok(Nil)
      }),
    )
  let response = albedo_http.receive(connection)
  albedo_http.close(connection)
  let assert Error(albedo_http.TransportError(_)) = response
  guard_fixture.closed(fixture, 1) |> should.be_true
  guard_fixture.stats(fixture).0 |> should.equal(1)
  guard_fixture.stats(fixture).1 |> should.equal(2)
  guard_fixture.events(fixture) |> should.equal(["once"])
  // A new logical call may connect afresh and run a new admission check.
  get(
    fixture,
    Some(fn(_) {
      guard_fixture.connected(fixture, 2) |> should.be_true
      guard_fixture.record(fixture, "fresh logical call")
      Ok(Nil)
    }),
  )
  |> should.equal(Ok(<<"ok">>))
  guard_fixture.events(fixture) |> should.equal(["fresh logical call"])
  guard_fixture.requested(fixture, 3) |> should.be_true
  guard_fixture.stats(fixture).0 |> should.equal(2)
  guard_fixture.stop(fixture)
}

pub fn expired_prewrite_authorization_refuses_without_shortening_timeout_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  let expires_at = albedo_clock.monotonic_ms() - 1
  expect_refused(
    fixture,
    fn(_) {
      guard_fixture.connected(fixture, 1) |> should.be_true
      case albedo_clock.monotonic_ms() >= expires_at {
        True -> Error("authorization expired")
        False -> Ok(Nil)
      }
    },
    1,
    "authorization expired",
  )
  guard_fixture.stats(fixture) |> should.equal(#(1, 0, 0))
  guard_fixture.stop(fixture)
}

/// A direct connection's check is told the address the socket reached, so
/// it can refuse an address a name was made to resolve to after it was
/// checked.
pub fn a_direct_check_is_told_the_address_it_reached_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  let assert Ok(loopback) = address.parse("127.0.0.1")
  expect_refused(
    fixture,
    fn(peer) {
      case peer == albedo_http.Reached(loopback) {
        True -> Error("reached")
        False -> Error("elsewhere")
      }
    },
    1,
    "reached",
  )
  guard_fixture.stop(fixture)
}

fn answer_ok(_: Int, socket: loopback.Socket) -> Nil {
  scripted.reply(socket, <<"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}">>)
}

fn open_with(
  options: albedo_http.Options,
  url: String,
) -> Result(albedo_http.Connection, albedo_http.Error) {
  albedo_http.open_method(options, "GET", url, [], string_tree.new(), 3000)
}

/// socks5 has albedo resolve the host, so the proxy is asked for an address
/// albedo knows, and the checks are told that address rather than Proxied.
pub fn a_socks5_check_is_told_the_address_albedo_resolved_test() -> Nil {
  let asked = process.new_subject()
  let proxy = scripted.socks5(asked, answer_ok)
  let told = process.new_subject()
  let options =
    albedo_http.Options(
      ..albedo_http.options(),
      route: route.Proxy(route.Socks5, "127.0.0.1", scripted.port(proxy)),
      guard: Some(fn(peer) {
        process.send(told, peer)
        Ok(Nil)
      }),
    )
  let assert Ok(connection) = open_with(options, "http://localhost:9/x")
  albedo_http.close(connection)
  scripted.stop(proxy)
  let assert Ok(loopback) = address.parse("127.0.0.1")
  assert process.receive(told, 1000) == Ok(albedo_http.Reached(loopback))
  assert process.receive(asked, 1000) == Ok(#(1, <<127, 0, 0, 1>>))
}

/// A check before connecting refuses a request before any connection is
/// made: no TCP handshake to a refused address, no socks5 CONNECT for one,
/// and no proxy reached when it is the proxy that is refused.
pub fn a_refused_request_makes_no_connection_test() -> Nil {
  let refuse = Some(fn(_) { Error("not there") })
  let refused = albedo_http.RequestRefused("not there")
  let fixture = guard_fixture.start(KeepAlive)
  let direct = albedo_http.Options(..albedo_http.options(), admit: refuse)
  assert open_with(direct, guard_fixture.url(fixture)) == Error(refused)
  assert open_with(direct, "http://localhost:9/x") == Error(refused)
  let fenced = fence(fixture)
  assert guard_fixture.stats(fixture) == #(1, 1, fenced)
  guard_fixture.stop(fixture)
  let asked = process.new_subject()
  let socks = scripted.socks5(asked, answer_ok)
  let through = fn(scheme, proxy) {
    albedo_http.Options(
      ..albedo_http.options(),
      route: route.Proxy(scheme, "127.0.0.1", scripted.port(proxy)),
      admit: refuse,
    )
  }
  assert open_with(through(route.Socks5, socks), "http://localhost:9/x")
    == Error(refused)
  assert process.receive(asked, 100) == Error(Nil)
  assert scripted.accepted(socks) == 0
  scripted.stop(socks)
  let http_proxy = scripted.start(answer_ok)
  assert open_with(
      through(route.HttpConnect, http_proxy),
      "http://name.example/x",
    )
    == Error(refused)
  assert scripted.accepted(http_proxy) == 0
  scripted.stop(http_proxy)
}

/// A direct request dials only the addresses its check admits, and its
/// guard is told the one it reached. The peer listens on 127.0.0.1 alone,
/// so a request whose check admits only ::1 reaches nothing.
pub fn a_direct_request_dials_only_what_its_check_admits_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  let assert Ok(v4) = address.parse("127.0.0.1")
  let seen = process.new_subject()
  let told = process.new_subject()
  let options =
    albedo_http.Options(
      ..albedo_http.options(),
      admit: Some(fn(peer) {
        process.send(seen, peer)
        case peer == albedo_http.Reached(v4) {
          True -> Ok(Nil)
          False -> Error("not v4")
        }
      }),
      guard: Some(fn(peer) {
        process.send(told, peer)
        Ok(Nil)
      }),
    )
  let url = string.replace(guard_fixture.url(fixture), "127.0.0.1", "localhost")
  let assert Ok(connection) = open_with(options, url)
  albedo_http.close(connection)
  assert process.receive(told, 1000) == Ok(albedo_http.Reached(v4))
  assert process.receive(seen, 1000) == Ok(albedo_http.Reached(v4))
  assert guard_fixture.connected(fixture, 1)
  let v6_only =
    albedo_http.Options(
      ..albedo_http.options(),
      admit: Some(fn(peer) {
        case peer == albedo_http.Reached(v4) {
          True -> Error("not v6")
          False -> Ok(Nil)
        }
      }),
    )
  let assert Error(_) = open_with(v6_only, url)
  fence(fixture)
  // The first request's and the fence's, none from the refused address.
  let #(connections, _, _) = guard_fixture.stats(fixture)
  guard_fixture.stop(fixture)
  assert connections == 2
}
