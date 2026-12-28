//// The SDK's HTTP request answers the response's status, headers and exact
//// bytes, sends a body with its content type, keeps the transport's own
//// failure detail, and refuses an unknown method before any transport. A
//// loopback server is the only way to see the bytes on both sides.

import albedo_http/buffered
import albedo_http/route
import albedo_protect
import albedo_sdk/http
import albedo_sdk/network_context
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Subject}
import gleam/http as gleam_http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import mist

const fixture = <<0, 255, 42>>

pub fn retrying_asks_again_after_a_transport_failure_test() -> Nil {
  let answers = process.new_subject()
  process.send(answers, Error("closed"))
  process.send(answers, Ok(#(200, <<"ok">>)))
  let answer =
    http.retrying(
      fn() {
        let assert Ok(answer) = process.receive(answers, 0)
        answer
      },
      fn(_) { Nil },
    )
  assert answer == Ok(#(200, <<"ok">>))
}

pub fn retrying_asks_once_for_a_refusal_test() -> Nil {
  let answers = process.new_subject()
  process.send(answers, Ok(#(401, <<"no">>)))
  let answer =
    http.retrying(
      fn() {
        let assert Ok(answer) = process.receive(answers, 0)
        answer
      },
      fn(_) { panic as "a refusal must not wait" },
    )
  assert answer == Ok(#(401, <<"no">>))
}

/// A loopback server that answers 418 with `fixture` when the request
/// matches what `expect` wants, and 500 otherwise. Runs `run` with its URL.
fn with_endpoint(
  expect: fn(request.Request(BitArray)) -> Bool,
  run: fn(String) -> Nil,
) -> Nil {
  let ready = process.new_subject()
  let handler = fn(request) {
    case mist.read_body(request, 1024) {
      Ok(request) ->
        case expect(request) {
          True ->
            response.new(418)
            |> response.set_header("x-sdk-fixture", "present")
            |> response.set_body(mist.Bytes(bytes_tree.from_bit_array(fixture)))
          False ->
            response.new(500) |> response.set_body(mist.Bytes(bytes_tree.new()))
        }
      Error(_) ->
        response.new(400) |> response.set_body(mist.Bytes(bytes_tree.new()))
    }
  }
  let assert Ok(started) =
    mist.new(handler)
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(ready, port) })
    |> mist.start
  let assert Ok(port) = process.receive(ready, 5000)
  run("http://127.0.0.1:" <> string.inspect(port) <> "/sdk")
  process.unlink(started.pid)
  process.kill(started.pid)
}

fn timeouts() -> buffered.Timeouts {
  buffered.Timeouts(2000, 2000)
}

pub fn request_without_body_preserves_headers_status_and_bytes_test() -> Nil {
  use url <- with_endpoint(fn(request) {
    request.method == gleam_http.Get && request.body == <<>>
  })
  let assert Ok(answer) = http.request("gEt", url, [], None, timeouts())
  assert answer.status == 418
  assert answer.body == fixture
  assert list.any(answer.headers, fn(header) {
    string.lowercase(header.0) == "x-sdk-fixture" && header.1 == "present"
  })
}

pub fn request_with_body_sends_content_type_and_bytes_test() -> Nil {
  use url <- with_endpoint(fn(request) {
    request.method == gleam_http.Post
    && request.get_header(request, "content-type")
    == Ok("application/octet-stream")
    && request.body == fixture
  })
  let assert Ok(answer) =
    http.request(
      "POST",
      url,
      [],
      Some(buffered.Body("application/octet-stream", fixture)),
      timeouts(),
    )
  assert answer.status == 418
  assert answer.body == fixture
}

/// Nothing listens on port 1 of the loopback address.
pub fn connection_failure_retains_native_detail_test() -> Nil {
  let assert Error(detail) =
    http.request("gEt", "http://127.0.0.1:1/sdk", [], None, timeouts())
  assert string.contains(detail, "econnrefused")
}

pub fn unsupported_methods_fail_before_transport_test() -> Nil {
  assert http.request(
      "unrecognized-method",
      "http://invalid",
      [],
      None,
      timeouts(),
    )
    == Error("unsupported HTTP method")
}

pub fn post_form_uses_the_oauth_encoding_on_the_wire_test() -> Nil {
  use url <- with_endpoint(fn(request) {
    request.method == gleam_http.Post
    && request.get_header(request, "content-type")
    == Ok("application/x-www-form-urlencoded")
    && request.body == <<"key=a%26b%2Bc%3Dd%20e%2Ff":utf8>>
  })
  assert http.post_form(url, [], [#("key", "a&b+c=d e/f")], timeouts())
    == Ok(#(418, fixture))
}

const secret_headers = [#("authorization", "Bearer secret-token")]

const redirect_body = <<"redirect-body">>

pub fn direct_credential_requests_do_not_follow_redirects_test() -> Nil {
  let leaked = process.new_subject()
  let ready = process.new_subject()
  let handler = fn(req: request.Request(mist.Connection)) {
    case mist.read_body(req, 1024) {
      Ok(req) ->
        case req.path {
          "/redirect" ->
            case request.get_header(req, "authorization") {
              Ok("Bearer secret-token") -> {
                let status = case req.method {
                  gleam_http.Post -> 307
                  _ -> 302
                }
                response.new(status)
                |> response.set_header("location", "/leaked")
                |> response.set_body(
                  mist.Bytes(bytes_tree.from_bit_array(redirect_body)),
                )
              }
              _ ->
                response.new(500)
                |> response.set_body(mist.Bytes(bytes_tree.new()))
            }
          path -> {
            process.send(leaked, path)
            response.new(200)
            |> response.set_body(mist.Bytes(bytes_tree.from_string("leaked")))
          }
        }
      Error(_) ->
        response.new(400) |> response.set_body(mist.Bytes(bytes_tree.new()))
    }
  }
  let assert Ok(started) =
    mist.new(handler)
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(ready, port) })
    |> mist.start
  use <- albedo_protect.finally(after: fn() {
    process.unlink(started.pid)
    process.kill(started.pid)
  })
  let assert Ok(port) = process.receive(ready, 5000)
  let url = "http://127.0.0.1:" <> int.to_string(port) <> "/redirect"

  assert http.get(url, secret_headers, timeouts()) == Ok(#(302, redirect_body))
  assert http.get_no_redirect(url, secret_headers, timeouts())
    == Ok(#(302, redirect_body))
  let assert Ok(#(302, headers, body)) =
    http.get_with_headers(url, secret_headers, timeouts())
  assert body == redirect_body
  assert has_location(headers, "/leaked")

  assert http.post_json(
      url,
      secret_headers,
      json.object([#("token", json.string("abc"))]),
      timeouts(),
    )
    == Ok(#(307, redirect_body))
  assert http.post_form(url, secret_headers, [#("grant", "token")], timeouts())
    == Ok(#(307, redirect_body))

  let assert Ok(get_answer) =
    http.request("GET", url, secret_headers, None, timeouts())
  assert get_answer.status == 302
  assert get_answer.body == redirect_body
  assert has_location(get_answer.headers, "/leaked")

  let assert Ok(post_answer) =
    http.request(
      "POST",
      url,
      secret_headers,
      Some(buffered.Body("application/json", <<"{}">>)),
      timeouts(),
    )
  assert post_answer.status == 307
  assert post_answer.body == redirect_body
  assert has_location(post_answer.headers, "/leaked")

  assert process.receive(leaked, 100) == Error(Nil)
}

pub fn routed_credential_requests_do_not_follow_redirects_test() -> Nil {
  let seen = process.new_subject()
  let assert Ok(listener) =
    gen_tcp_listen(0, [
      Binary,
      Active(False),
      Reuseaddr(True),
      Ip(#(127, 0, 0, 1)),
    ])
  let assert Ok(port) = inet_port(listener)
  let proxy_pid = process.spawn(fn() { serve_redirect_proxy(listener, seen) })
  use <- albedo_protect.finally(after: fn() {
    let _ = gen_tcp_close(listener)
    process.unlink(proxy_pid)
    process.kill(proxy_pid)
  })

  let proxy = route.Proxy(route.HttpConnect, "127.0.0.1", port)
  let url = "http://127.0.0.1:9/redirect"
  let location = "http://127.0.0.1:9/leaked"

  network_context.with_route(proxy, fn() {
    assert http.get(url, secret_headers, timeouts())
      == Ok(#(302, redirect_body))
    assert http.get_no_redirect(url, secret_headers, timeouts())
      == Ok(#(302, redirect_body))
    let assert Ok(#(302, headers, body)) =
      http.get_with_headers(url, secret_headers, timeouts())
    assert body == redirect_body
    assert has_location(headers, location)

    assert http.post_json(
        url,
        secret_headers,
        json.object([#("token", json.string("abc"))]),
        timeouts(),
      )
      == Ok(#(307, redirect_body))
    assert http.post_form(
        url,
        secret_headers,
        [#("grant", "token")],
        timeouts(),
      )
      == Ok(#(307, redirect_body))

    let assert Ok(get_answer) =
      http.request("GET", url, secret_headers, None, timeouts())
    assert get_answer.status == 302
    assert get_answer.body == redirect_body
    assert has_location(get_answer.headers, location)

    let assert Ok(post_answer) =
      http.request(
        "POST",
        url,
        secret_headers,
        Some(buffered.Body("application/json", <<"{}">>)),
        timeouts(),
      )
    assert post_answer.status == 307
    assert post_answer.body == redirect_body
    assert has_location(post_answer.headers, location)
  })

  let lines = drain_messages(seen, [])
  assert list.length(lines) == 7
  assert list.all(lines, fn(line) {
    string.contains(line, " /redirect HTTP/1.1")
    && !string.contains(line, "/leaked")
  })
}

fn has_location(headers: List(#(String, String)), expected: String) -> Bool {
  list.any(headers, fn(header) {
    string.lowercase(header.0) == "location" && header.1 == expected
  })
}

fn drain_messages(subject: Subject(a), acc: List(a)) -> List(a) {
  case process.receive(subject, 100) {
    Ok(item) -> drain_messages(subject, [item, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}

fn serve_redirect_proxy(listener: Socket, seen: Subject(String)) -> Nil {
  case gen_tcp_accept(listener) {
    Ok(socket) -> {
      let _connect = read_http_head(socket, <<>>)
      let _ =
        gen_tcp_send(socket, <<"HTTP/1.1 200 Connection Established\r\n\r\n">>)
      let head = read_http_head(socket, <<>>)
      let first_line =
        string.split(head, "\r\n") |> list.first |> result.unwrap("")
      process.send(seen, first_line)
      let status_line = case string.starts_with(first_line, "POST ") {
        True -> "HTTP/1.1 307 Temporary Redirect"
        False -> "HTTP/1.1 302 Found"
      }
      let reply =
        status_line
        <> "\r\nLocation: http://127.0.0.1:9/leaked\r\nContent-Length: 13\r\nConnection: close\r\n\r\nredirect-body"
      let _ = gen_tcp_send(socket, bit_array.from_string(reply))
      let _ = gen_tcp_close(socket)
      serve_redirect_proxy(listener, seen)
    }
    Error(_) -> Nil
  }
}

fn read_http_head(socket: Socket, buffer: BitArray) -> String {
  let text = bit_array.to_string(buffer) |> result.unwrap("")
  case string.contains(text, "\r\n\r\n") {
    True -> text
    False ->
      case gen_tcp_recv(socket, 0, 5000) {
        Ok(bytes) -> read_http_head(socket, <<buffer:bits, bytes:bits>>)
        Error(_) -> text
      }
  }
}

type Socket

type ListenOption {
  Binary
  Active(Bool)
  Reuseaddr(Bool)
  Ip(#(Int, Int, Int, Int))
}

@external(erlang, "gen_tcp", "listen")
fn gen_tcp_listen(
  port: Int,
  options: List(ListenOption),
) -> Result(Socket, Dynamic)

@external(erlang, "inet", "port")
fn inet_port(socket: Socket) -> Result(Int, Dynamic)

@external(erlang, "gen_tcp", "accept")
fn gen_tcp_accept(listener: Socket) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "recv")
fn gen_tcp_recv(
  socket: Socket,
  length: Int,
  timeout: Int,
) -> Result(BitArray, Dynamic)

@external(erlang, "gen_tcp", "send")
fn gen_tcp_send(socket: Socket, bytes: BitArray) -> Result(Nil, Dynamic)

@external(erlang, "gen_tcp", "close")
fn gen_tcp_close(socket: Socket) -> Dynamic
