//// Where the loopback listener accepts a browser's redirect. The defect: a
//// `localhost` redirect served on 127.0.0.1 alone, so a browser that resolves
//// `localhost` to ::1 and does not fall back never delivers the callback,
//// and the sign-in waits out its timeout. A redirect naming 127.0.0.1 must
//// not open ::1, where another program may hold the port. And what it
//// answers: only a request whose Host is the redirect's own, so a page that
//// rebinds its name to the loopback address (DNS rebinding) cannot deliver
//// or read a callback, and only one Host; no repeated `code`, `state`,
//// `error` or `iss`; headers bounded in total but not a line at a time, so
//// a browser's large localhost cookies still deliver; and a page kept out
//// of caches, referrers and frames.

import albedo_oauth/listener
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/string

const v4 = #(127, 0, 0, 1)

const v6 = #(0, 0, 0, 0, 0, 0, 0, 1)

pub fn a_localhost_redirect_reaches_the_flow_on_either_loopback_test() -> Nil {
  case has_ipv6_loopback() {
    False -> Nil
    True -> {
      let callbacks = process.new_subject()
      let assert Ok(open) =
        listener.listen(
          host: "localhost",
          port: 0,
          fallbacks: [0],
          path: "/cb",
          pages: pages(),
          callbacks:,
        )
      let port = listener.port(open)
      let host = "localhost"
      assert callback(host, to_dynamic(v4), port, "four") == Ok(Nil)
      assert process.receive(callbacks, 10_000)
        == Ok(dict.from_list([#("code", "four"), #("state", "s")]))
      assert callback(host, to_dynamic(v6), port, "six") == Ok(Nil)
      assert process.receive(callbacks, 10_000)
        == Ok(dict.from_list([#("code", "six"), #("state", "s")]))
      listener.close(open)
    }
  }
}

pub fn a_numeric_redirect_is_served_on_its_address_alone_test() -> Nil {
  let callbacks = process.new_subject()
  let assert Ok(open) =
    listener.listen(
      host: "127.0.0.1",
      port: 0,
      fallbacks: [0],
      path: "/cb",
      pages: pages(),
      callbacks:,
    )
  let port = listener.port(open)
  let host = "127.0.0.1"
  assert callback(host, to_dynamic(v4), port, "four") == Ok(Nil)
  assert process.receive(callbacks, 10_000)
    == Ok(dict.from_list([#("code", "four"), #("state", "s")]))
  case has_ipv6_loopback() {
    True -> {
      assert callback(host, to_dynamic(v6), port, "six") == Error(Nil)
    }
    False -> Nil
  }
  listener.close(open)
}

fn pages() -> listener.Pages {
  listener.Pages(
    title: "Sign-in",
    completed: listener.Text("Done."),
    failed: listener.Text("Failed."),
  )
}

pub fn an_html_page_is_served_as_given_test() -> Nil {
  let callbacks = process.new_subject()
  let doc = "<!doctype html><title>ok</title><canvas></canvas>"
  let assert Ok(open) =
    listener.listen(
      host: "127.0.0.1",
      port: 0,
      fallbacks: [0],
      path: "/cb",
      pages: listener.Pages(
        title: "Sign-in",
        completed: listener.Html(doc),
        failed: listener.Text("Failed."),
      ),
      callbacks:,
    )
  let assert Ok(response) =
    callback_body("127.0.0.1", to_dynamic(v4), listener.port(open), "code=ok")
  assert response == doc
  listener.close(open)
}

pub fn only_a_request_for_its_own_host_is_answered_test() -> Nil {
  let callbacks = process.new_subject()
  let assert Ok(open) =
    listener.listen(
      host: "127.0.0.1",
      port: 0,
      fallbacks: [0],
      path: "/cb",
      pages: pages(),
      callbacks:,
    )
  let port = listener.port(open)
  let own = "127.0.0.1:" <> int.to_string(port)
  let request = fn(target, headers) {
    "GET " <> target <> " HTTP/1.1\r\n" <> headers <> "\r\n"
  }
  let host = "Host: " <> own <> "\r\n"
  let evil = "Host: evil.example:" <> int.to_string(port) <> "\r\n"
  let refused = [
    request("/cb?code=rebound&state=s", evil),
    request("/cb?code=rebound&state=s", "Host: 127.0.0.1:1\r\n"),
    request("/cb?code=rebound&state=s", ""),
    request("/cb?code=rebound&state=s", evil <> host),
    request("/cb?code=rebound&state=s", host <> evil),
    request("/cb?code=a&code=b&state=s", host),
    request("/cb?code=a&state=s&state=s", host),
    request("/cb?code=a&state=s&iss=x&iss=y", host),
    request("/cb?error=a&error=b&state=s", host),
    request("/cb?code=" <> string.repeat("x", 70_000), host),
    request(
      "/cb?code=rebound&state=s",
      host <> string.repeat("X-Pad: 1\r\n", 70),
    ),
    request(
      "/cb?code=rebound&state=s",
      host
        <> string.repeat("X-Long: " <> string.repeat("y", 7000) <> "\r\n", 10),
    ),
  ]
  let answered = list.map(refused, exchange(port, _))
  assert list.filter(answered, fn(raw) {
      !string.starts_with(raw, "HTTP/1.1 400 ") && raw != ""
    })
    == []
  // A browser's cookies for the loopback host may make one long line.
  let cookies = "Cookie: " <> string.repeat("c", 20_000) <> "\r\n"
  let raw =
    exchange(
      port,
      request(
        "/cb?code=ok&state=s",
        cookies <> "host: 127.0.0.1:" <> int.to_string(port) <> "\r\n",
      ),
    )
  let head = string.lowercase(raw)
  assert string.starts_with(head, "http/1.1 200 ")
  assert string.contains(head, "\r\ncache-control: no-store\r\n")
  assert string.contains(head, "\r\nreferrer-policy: no-referrer\r\n")
  assert string.contains(head, "\r\nx-frame-options: deny\r\n")
  // Each refused request was answered before this one was sent, and none
  // reached the flow.
  assert process.receive(callbacks, 10_000)
    == Ok(dict.from_list([#("code", "ok"), #("state", "s")]))
  assert process.receive(callbacks, 0) == Error(Nil)
  listener.close(open)
}

/// Send `request` to the IPv4 listener at `port` and read until it closes.
fn exchange(port: Int, request: String) -> String {
  let assert Ok(socket) = connect(to_dynamic(v4), port, options(), 10_000)
  let _ = send(socket, request)
  let raw = read_all(socket, <<>>)
  let _ = close(socket)
  let assert Ok(raw) = bit_array.to_string(raw)
  raw
}

fn read_all(socket: Socket, read: BitArray) -> BitArray {
  case recv(socket, 0, 10_000) {
    Ok(bytes) -> read_all(socket, bit_array.append(read, bytes))
    Error(_) -> read
  }
}

/// Deliver a redirect for `host` to `address`, as a browser would.
fn callback(
  host: String,
  address: Dynamic,
  port: Int,
  code: String,
) -> Result(Nil, Nil) {
  case callback_body(host, address, port, "code=" <> code <> "&state=s") {
    Ok(_) -> Ok(Nil)
    Error(_) -> Error(Nil)
  }
}

/// Deliver a redirect for `host` to `address`, as a browser would, and
/// return its body.
fn callback_body(
  host: String,
  address: Dynamic,
  port: Int,
  query: String,
) -> Result(String, Nil) {
  case connect(address, port, options(), 10_000) {
    Error(_) -> Error(Nil)
    Ok(socket) -> {
      let _ =
        send(
          socket,
          "GET /cb?"
            <> query
            <> " HTTP/1.1\r\nHost: "
            <> host
            <> ":"
            <> int.to_string(port)
            <> "\r\n\r\n",
        )
      let read = recv(socket, 0, 10_000)
      let _ = close(socket)
      case read {
        Ok(bytes) ->
          case bit_array.to_string(bytes) {
            Ok(raw) ->
              case string.split_once(raw, "\r\n\r\n") {
                Ok(#(_, body)) -> Ok(body)
                Error(Nil) -> Error(Nil)
              }
            Error(Nil) -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
    }
  }
}

fn options() -> List(Dynamic) {
  [
    atom.to_dynamic(atom.create("binary")),
    to_dynamic(#(atom.create("active"), False)),
  ]
}

/// Whether this machine can listen on ::1 at all; some CI sandboxes cannot.
fn has_ipv6_loopback() -> Bool {
  case
    listen(0, [
      atom.to_dynamic(atom.create("inet6")),
      to_dynamic(#(atom.create("ip"), v6)),
    ])
  {
    Ok(socket) -> {
      let _ = close(socket)
      True
    }
    Error(_) -> False
  }
}

type Socket

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "gen_tcp", "listen")
fn listen(port: Int, options: List(Dynamic)) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "connect")
fn connect(
  address: Dynamic,
  port: Int,
  options: List(Dynamic),
  timeout: Int,
) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "send")
fn send(socket: Socket, data: String) -> Dynamic

@external(erlang, "gen_tcp", "recv")
fn recv(socket: Socket, length: Int, timeout: Int) -> Result(BitArray, Dynamic)

@external(erlang, "gen_tcp", "close")
fn close(socket: Socket) -> Dynamic
