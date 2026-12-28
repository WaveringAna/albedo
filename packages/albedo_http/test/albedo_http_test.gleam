//// Hard process death cannot execute callback cleanup; real socket ownership,
//// receive deadlines, responses split at every byte, connection reuse, and
//// certificate verification need a real server on loopback. Header probes
//// also observe refusal before connection acquisition and the exact signed
//// bytes.

import albedo_clock
import albedo_http
import albedo_http/body as request_body
import albedo_http/framing
import albedo_http/route
import albedo_http/test_server.{
  type Fixture, ChunkedTrickle, CloseAfterHeaders, CloseDelimited, CloseEnds,
  ContentLength, DropSecond, HeaderProbe, HoldEnd, KeepAlive, SilentBody,
  SilentHead,
}
import albedo_http/tls
import albedo_property/poll
import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/string
import gleam/string_tree
import gleeunit
import gleeunit/should

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn empty_request_body_finishes_without_a_socket_write_test() -> Nil {
  let assert Ok(#(0, prepared)) = request_body.prepare(string_tree.new())
  request_body.write(prepared, fn(_) {
    panic as "the peer can close after receiving the request head"
  })
  |> should.equal(Ok(Nil))
}

/// A body with a deferred part the transport reads only while sending.
fn deferred_body() -> string_tree.StringTree {
  string_tree.concat([
    string_tree.from_string("{\"image\":\""),
    request_body.deferred(3, fn() { Ok(<<"abc">>) }),
    string_tree.from_string("\"}"),
  ])
}

pub fn invalid_headers_are_refused_before_connecting_test() -> Nil {
  let invalid = [
    #("x-probe", "secret\rvalue"),
    #("x-probe", "secret\nvalue"),
    #("x-probe", "secret\r\nx-injected: yes"),
    #("x-\rprobe", "value"),
    #("x-\nprobe", "value"),
    #("x-first: ok\r\nx-injected", "value"),
    #("", "value"),
    #("x probe", "value"),
    #("x:probe", "value"),
  ]
  use header <- list.each(invalid)
  let fixture = test_server.start(HeaderProbe)
  albedo_http.open(
    albedo_http.options(),
    test_server.url(fixture),
    [header],
    string_tree.new(),
    1000,
  )
  |> should.equal(Error(albedo_http.InvalidHeaders))
  test_server.unopened(fixture) |> should.be_true
  albedo_http.open_method(
    albedo_http.options(),
    "GET",
    test_server.url(fixture),
    [header],
    string_tree.new(),
    1000,
  )
  |> should.equal(Error(albedo_http.InvalidHeaders))
  test_server.unopened(fixture) |> should.be_true
  test_server.stop(fixture)
}

pub fn valid_signed_headers_keep_their_bytes_test() -> Nil {
  use method <- list.each(["POST", "GET"])
  let fixture = test_server.start(HeaderProbe)
  let headers = [
    #("Host", "signed.example:8443"),
    #("X-Signed", "  a\tb  "),
    #("Authorization", "Fixture SignedHeaders=host;x-signed,Signature=dummy"),
    #("X-Empty", ""),
  ]
  let opened = case method {
    "POST" ->
      albedo_http.open(
        albedo_http.options(),
        test_server.url(fixture),
        headers,
        string_tree.new(),
        1000,
      )
    _ ->
      albedo_http.open_method(
        albedo_http.options(),
        method,
        test_server.url(fixture),
        headers,
        string_tree.new(),
        1000,
      )
  }
  let assert Ok(connection) = opened
  let captured = test_server.await_headers(fixture)
  list.each(headers, fn(header) {
    let #(name, value) = header
    string.contains(captured, "\r\n" <> name <> ": " <> value <> "\r\n")
    |> should.be_true
  })
  // A signed Host must also suppress the generated destination Host.
  string.split(string.lowercase(captured), "\r\nhost:")
  |> list.length
  |> should.equal(2)
  albedo_http.close(connection)
  test_server.stop(fixture)
}

pub fn a_body_asked_for_compression_is_compressed_unless_it_carries_images_test() -> Nil {
  use #(compressed, encoding, decompress) <- list.each([
    #(request_body.zstd, "zstd", test_server.unzstd),
    #(request_body.gzip, "gzip", test_server.gunzip),
  ])
  let text = string.repeat("{\"role\":\"user\",\"content\":\"hello\"},", 200)
  let body = compressed(string_tree.from_string(text))
  let fixture = test_server.start(HeaderProbe)
  let assert Ok(connection) =
    albedo_http.open(
      albedo_http.options(),
      test_server.url(fixture),
      [],
      body,
      1000,
    )
  let head = test_server.await_headers(fixture)
  string.contains(head, "\r\ncontent-encoding: " <> encoding <> "\r\n")
  |> should.be_true
  albedo_http.close(connection)
  test_server.stop(fixture)

  let fixture = test_server.start(ContentLength)
  let assert Ok(connection) =
    albedo_http.open(
      albedo_http.options(),
      test_server.url(fixture),
      [],
      body,
      1000,
    )
  let sent = test_server.await_body(fixture)
  { bit_array.byte_size(sent) < string.code_unit_size(text) } |> should.be_true
  decompress(sent) |> should.equal(<<text:utf8>>)
  albedo_http.close(connection)
  test_server.stop(fixture)

  let fixture = test_server.start(HeaderProbe)
  let assert Ok(connection) =
    albedo_http.open(
      albedo_http.options(),
      test_server.url(fixture),
      [],
      compressed(deferred_body()),
      1000,
    )
  string.contains(test_server.await_headers(fixture), "content-encoding")
  |> should.be_false
  albedo_http.close(connection)
  test_server.stop(fixture)
}

pub fn close_delimited_transport_releases_owned_sockets_test() -> Nil {
  let killed = test_server.start(CloseDelimited)
  let owner = test_server.owner_after_headers(killed)
  test_server.kill_owner(owner) |> should.be_true
  test_server.await_closed(killed) |> should.be_true
  test_server.stop(killed)

  let idle = test_server.start(SilentHead)
  let assert Ok(connection) =
    albedo_http.open(
      albedo_http.options(),
      test_server.url(idle),
      [],
      string_tree.new(),
      100,
    )
  albedo_http.receive(connection) |> should.equal(Error(albedo_http.TimedOut))
  albedo_http.close(connection)
  test_server.await_closed(idle) |> should.be_true
  test_server.stop(idle)
}

/// A server that buffers a whole tool call sends nothing while it generates
/// it; once the headers are in, the body is awaited past the open timeout.
pub fn a_silent_body_is_awaited_past_the_timeout_test() -> Nil {
  let fixture = test_server.start(SilentBody)
  let assert Ok(connection) =
    albedo_http.open(
      albedo_http.options(),
      test_server.url(fixture),
      [],
      string_tree.new(),
      500,
    )
  let assert Ok(albedo_http.Headers(200, _, False)) =
    albedo_http.receive(connection)
  let _ = albedo_clock.send_after(test_server.paused(fixture), 800, Nil)
  body(connection, <<>>) |> should.equal(Ok(<<"hello world, all">>))
  albedo_http.close(connection)
  test_server.stop(fixture)
}

pub fn plain_http_bodies_end_where_their_framing_says_test() -> Nil {
  use mode <- list.each([ChunkedTrickle, ContentLength])
  let fixture = test_server.start(mode)
  get(test_server.url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  test_server.stop(fixture)
}

/// The fixture closes its listener after one connection, so the second
/// request succeeds only on the connection the first one left open.
pub fn a_finished_response_leaves_its_connection_for_the_next_request_test() -> Nil {
  let fixture = test_server.start(KeepAlive)
  get(test_server.url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  get(test_server.url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  test_server.stop(fixture)
}

/// A kept connection is only reused on its own route: one that cannot reach
/// its proxy fails instead of going direct.
pub fn a_proxy_route_never_reuses_a_direct_connection_test() -> Nil {
  let fixture = test_server.start(KeepAlive)
  get(test_server.url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  let unreachable =
    albedo_http.Options(
      ..albedo_http.options(),
      route: route.Proxy(route.Socks5h, "127.0.0.1", 1),
    )
  albedo_http.open(
    unreachable,
    test_server.url(fixture),
    [],
    string_tree.new(),
    10_000,
  )
  |> should.be_error
  get(test_server.url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  test_server.stop(fixture)
}

pub fn a_kept_connection_the_server_dropped_is_replaced_test() -> Nil {
  let fixture = test_server.start(DropSecond)
  get(test_server.url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  get(test_server.url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  test_server.stop(fixture)
}

/// A stream that has its last event returns before the chunked terminator,
/// which the fixture sends 10 ms later. A request sent at once waits for
/// that connection instead of opening one the fixture would refuse.
pub fn a_finished_exchange_keeps_its_connection_before_the_response_ends_test() -> Nil {
  let fixture = test_server.start(HoldEnd)
  first_chunk(test_server.url(fixture), Ok)
  |> should.equal(Ok(<<"hello world, all">>))
  let _ = albedo_clock.send_after(test_server.paused(fixture), 10, Nil)
  check_reuse(fixture)
}

/// The same request, with the terminator arriving past the pool's wait for
/// it: the retry reuses the connection once the response has ended.
pub fn a_connection_that_ends_after_the_wait_is_still_reused_test() -> Nil {
  let fixture = test_server.start(HoldEnd)
  let url = test_server.url(fixture)
  first_chunk(url, Ok) |> should.equal(Ok(<<"hello world, all">>))
  let resume = test_server.paused(fixture)
  let attempt =
    albedo_http.open(albedo_http.options(), url, [], string_tree.new(), 10_000)
  process.send(resume, Nil)
  let assert Error(albedo_http.TransportError("connection failed: econnrefused")) =
    attempt
  check_reuse(fixture)
}

fn check_reuse(fixture: Fixture) -> Nil {
  first_chunk(test_server.url(fixture), Ok)
  |> should.equal(Ok(<<"hello world, all">>))
  process.send(test_server.paused(fixture), Nil)
  test_server.stop(fixture)
}

pub fn a_failed_exchange_closes_its_connection_test() -> Nil {
  let fixture = test_server.start(HoldEnd)
  first_chunk(test_server.url(fixture), fn(_) { Error(Nil) })
  |> should.equal(Error(Nil))
  process.send(test_server.paused(fixture), Nil)
  test_server.await_closed(fixture) |> should.be_true
  test_server.stop(fixture)
}

/// A server that hangs up while the body is still going out fails the send
/// with its socket reason, which names the network fault for the caller.
pub fn a_failed_body_send_reports_the_socket_reason_test() -> Nil {
  let fixture = test_server.start(CloseAfterHeaders)
  // Each deferred part is its own send, and together they far exceed what
  // loopback buffers hold, so a send after the hang-up fails.
  let payload = bit_array.from_string(string.repeat("x", 1_048_576))
  let body =
    string_tree.concat(list.repeat(
      request_body.deferred(1_048_576, fn() { Ok(payload) }),
      64,
    ))
  let assert Error(albedo_http.TransportError(reason)) =
    albedo_http.open(
      albedo_http.options(),
      test_server.url(fixture),
      [],
      body,
      10_000,
    )
  test_server.stop(fixture)
  assert string.starts_with(reason, "request failed: ")
}

pub fn https_verifies_the_server_certificate_test() -> Nil {
  // Each fixture has a CA of its own, so one's roots do not trust another.
  let other = test_server.start_tls(KeepAlive)
  let untrusted = test_server.start_tls(KeepAlive)
  let assert Error(albedo_http.TransportError(reason)) =
    albedo_http.open(
      trusting(other),
      test_server.url(untrusted),
      [],
      string_tree.new(),
      10_000,
    )
  string.contains(reason, "Unknown CA") |> should.be_true
  test_server.stop(untrusted)
  test_server.stop(other)

  // The caller's roots decide; the second request reuses the connection the
  // first verified.
  let trusted = test_server.start_tls(KeepAlive)
  let first = get_with(trusting(trusted), test_server.url(trusted))
  let second = get_with(trusting(trusted), test_server.url(trusted))
  test_server.stop(trusted)
  first |> should.equal(Ok(<<"hello world, all">>))
  second |> should.equal(Ok(<<"hello world, all">>))
}

/// A body trickled a byte a millisecond comes back in a few gathered reads,
/// each holding everything that arrived during its wait.
pub fn a_gathered_read_takes_what_trickled_in_test() -> Nil {
  let fixture = test_server.start(ChunkedTrickle)
  let assert Ok(connection) =
    opened(albedo_http.options(), test_server.url(fixture), 5)
  let assert Ok(albedo_http.Headers(200, _, False)) =
    albedo_http.receive(connection)
  let #(read, reads) = gathered(connection, <<>>, 0)
  albedo_http.close(connection)
  test_server.stop(fixture)
  read |> should.equal(Ok(<<"hello world, all">>))
  // About 60 bytes of chunk framing at a millisecond each.
  assert reads <= 8
}

/// A server that closes while the socket is held still ends a close-delimited
/// body, over TCP and TLS.
pub fn a_close_during_a_gathered_read_ends_the_body_test() -> Nil {
  let check = fn(fixture, options) {
    let assert Ok(connection) = opened(options, test_server.url(fixture), 5)
    let assert Ok(albedo_http.Headers(200, _, False)) =
      albedo_http.receive(connection)
    let _ = albedo_clock.send_after(test_server.paused(fixture), 20, Nil)
    let #(read, _) = gathered(connection, <<>>, 0)
    albedo_http.close(connection)
    test_server.stop(fixture)
    assert read == Ok(<<"hello world, all">>)
  }
  check(test_server.start(CloseEnds), albedo_http.options())
  let secure = test_server.start_tls(CloseEnds)
  check(secure, trusting(secure))
}

/// The body read through gathered reads that each wait 30 ms, and how many
/// reads that took.
fn gathered(
  connection: albedo_http.Connection,
  read: BitArray,
  reads: Int,
) -> #(Result(BitArray, albedo_http.Error), Int) {
  let until = albedo_clock.monotonic_ms() + 30
  case albedo_http.receive_gathered(connection, 5000, until) {
    Ok(albedo_http.Data(bytes, True)) -> #(
      Ok(bit_array.append(read, bytes)),
      reads + 1,
    )
    Ok(albedo_http.Data(bytes, False)) ->
      gathered(connection, bit_array.append(read, bytes), reads + 1)
    Ok(albedo_http.Headers(..)) -> #(
      Error(albedo_http.TransportError("headers again")),
      reads,
    )
    Error(error) -> #(Error(error), reads)
  }
}

/// Options that trust only the CA `fixture`'s certificate chains to.
fn trusting(fixture: Fixture) -> albedo_http.Options {
  albedo_http.Options(
    ..albedo_http.options(),
    trust: tls.Roots(fn() { test_server.roots(fixture) }),
  )
}

/// The bytes on the wire are the body's materialized bytes: deferred parts
/// read in place, and the digest computed over the whole body with its
/// placeholder in its place.
pub fn deferred_and_digest_parts_go_out_as_materialized_test() -> Nil {
  let body =
    string_tree.concat([
      string_tree.from_string("head:"),
      request_body.deferred(5, fn() { Ok(<<"image">>) }),
      string_tree.from_string(":sum="),
      request_body.digest(
        init: fn() { 0 },
        update: fn(total, bytes) { total + bit_array.byte_size(bytes) },
        emit: fn(total) { <<int.to_string(total):utf8>> },
        placeholder: <<"00":utf8>>,
      ),
      string_tree.from_string(":tail"),
    ])
  let expected = <<"head:image:sum=22:tail":utf8>>
  request_body.materialize(body) |> should.equal(Ok(expected))
  let fixture = test_server.start(ContentLength)
  let assert Ok(connection) =
    albedo_http.open(
      albedo_http.options(),
      test_server.url(fixture),
      [],
      body,
      1000,
    )
  test_server.await_body(fixture) |> should.equal(expected)
  albedo_http.close(connection)
  test_server.stop(fixture)
}

/// The body module refuses a body that breaks its rules, before a byte is
/// sent.
pub fn bodies_that_break_the_part_rules_are_refused_test() -> Nil {
  let digest = fn(emitted) {
    request_body.digest(
      init: fn() { Nil },
      update: fn(state, _) { state },
      emit: fn(_) { emitted },
      placeholder: <<"00":utf8>>,
    )
  }
  let deferred = request_body.deferred(2, fn() { Ok(<<"ab">>) })
  [
    #(
      string_tree.concat([digest(<<"11">>), digest(<<"22">>)]),
      request_body.SecondDigest,
    ),
    #(
      string_tree.concat([digest(<<"11">>), deferred]),
      request_body.DeferredAfterDigest,
    ),
    #(digest(<<"111">>), request_body.DigestLength),
    #(raw_body([256]), request_body.Malformed),
    #(raw_body([-1]), request_body.Malformed),
    #(raw_body(1), request_body.Malformed),
    #(
      request_body.deferred(3, fn() { Ok(<<"ab">>) }),
      request_body.UnreadablePart,
    ),
    #(
      request_body.deferred(2, fn() { Error(Nil) }),
      request_body.UnreadablePart,
    ),
  ]
  |> list.each(fn(case_) {
    request_body.materialize(case_.0) |> should.equal(Error(case_.1))
  })
}

/// One request read to its end and closed.
fn get(url: String) -> Result(BitArray, albedo_http.Error) {
  get_with(albedo_http.options(), url)
}

fn get_with(
  options: albedo_http.Options,
  url: String,
) -> Result(BitArray, albedo_http.Error) {
  let assert Ok(connection) = opened(options, url, 5)
  let read = {
    let assert Ok(albedo_http.Headers(200, _, False)) =
      albedo_http.receive(connection)
    body(connection, <<>>)
  }
  albedo_http.close(connection)
  read
}

/// One request whose exchange ends after the first body chunk, as `finish`
/// says.
fn first_chunk(
  url: String,
  finish: fn(BitArray) -> Result(BitArray, Nil),
) -> Result(BitArray, Nil) {
  let assert Ok(connection) = opened(albedo_http.options(), url, 5)
  use <- albedo_http.with_connection(connection)
  let assert Ok(albedo_http.Headers(200, _, False)) =
    albedo_http.receive(connection)
  let assert Ok(albedo_http.Data(bytes, False)) =
    albedo_http.receive(connection)
  finish(bytes)
}

/// Every fixture but DropSecond takes one connection and closes its listener,
/// so a request can only follow the previous one on the connection it left.
/// A loaded machine can outlast the pool's wait for a connection that is
/// still ending, and the server refuses the new one it would open instead;
/// a fresh attempt finds the kept connection idle by then and reuses it.
fn opened(
  options: albedo_http.Options,
  url: String,
  attempts: Int,
) -> Result(albedo_http.Connection, albedo_http.Error) {
  poll.settle_attempts(
    attempts,
    100,
    fn() { albedo_http.open(options, url, [], string_tree.new(), 10_000) },
    fn(outcome) {
      case outcome {
        Error(albedo_http.TransportError(reason)) ->
          !string.contains(reason, "econnrefused")
        _ -> True
      }
    },
  )
}

fn body(
  connection: albedo_http.Connection,
  read: BitArray,
) -> Result(BitArray, albedo_http.Error) {
  case albedo_http.receive(connection) {
    Ok(albedo_http.Data(bytes, True)) -> Ok(bit_array.append(read, bytes))
    Ok(albedo_http.Data(bytes, False)) ->
      body(connection, bit_array.append(read, bytes))
    Ok(albedo_http.Headers(..)) ->
      Error(albedo_http.TransportError("headers again"))
    Error(error) -> Error(error)
  }
}

pub fn connection_options_match_whole_tokens_test() -> Nil {
  assert !framing.closing([#("connection", "x-close")])
  assert !framing.closing([#("connection", "closed")])
  assert framing.closing([#("connection", "x-close, ClOsE")])
}

/// Iodata enters the classifier as an untyped Erlang term.
@external(erlang, "gleam_stdlib", "identity")
fn raw_body(value: a) -> string_tree.StringTree
