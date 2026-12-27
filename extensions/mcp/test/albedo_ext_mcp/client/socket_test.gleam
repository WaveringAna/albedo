//// The unix socket transport speaks the stdio framing over the socket it
//// connects to: a real AF_LOCAL server answers the handshake and a request,
//// and a connection that cannot open or that ends reports as stdio's does.

import albedo_ext_mcp/client
import albedo_sdk/mcp_check
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/result
import gleam/string
import gleeunit/should

const startup_ms = 5000

const call_ms = 5000

/// A test's own wait for its peer, inside the client's timeouts.
const read_ms = 4000

type Listener =
  Port

type Socket =
  Port

/// A socket transport completes the handshake and answers a request.
pub fn socket_transport_completes_the_handshake_and_answers_a_request_test() -> Nil {
  let path = socket_path("request")
  let server =
    serve(path, fn(socket) {
      handshake(socket)
      let request = read_frame(socket)
      send_result(
        socket,
        id_of(request),
        "{\"tools\":[{\"name\":\"echo\",\"inputSchema\":{\"type\":\"object\"}}]}",
      )
    })

  let assert Ok(connection) =
    client.start(client.Socket(path), startup_ms, process.self())
  client.modern(connection) |> should.be_false

  let assert Ok(page) = client.request(connection, "tools/list", "{}", call_ms)
  let assert Ok(names) =
    decode.run(
      page,
      decode.at(["tools"], decode.list(decode.at(["name"], decode.string))),
    )
  names |> should.equal(["echo"])
  await_end(client.pid(connection))
  await_end(server)
}

/// A frame the peer writes in two pieces is joined, as a port's long line
/// is: having no newline yet is what makes a message a part.
pub fn a_frame_split_between_socket_writes_is_joined_test() -> Nil {
  let path = socket_path("split")
  let server =
    serve(path, fn(socket) {
      handshake(socket)
      let request = read_frame(socket)
      send_frame(
        socket,
        "{\"jsonrpc\":\"2.0\",\"id\":" <> int.to_string(id_of(request)),
      )
      send_frame(
        socket,
        ",\"result\":{\"tools\":[{\"name\":\"echo\",\"inputSchema\":{\"type\":\"object\"}}]}}\n",
      )
      Nil
    })

  let assert Ok(connection) =
    client.start(client.Socket(path), startup_ms, process.self())
  let assert Ok(page) = client.request(connection, "tools/list", "{}", call_ms)
  let assert Ok(names) =
    decode.run(
      page,
      decode.at(["tools"], decode.list(decode.at(["name"], decode.string))),
    )
  names |> should.equal(["echo"])
  await_end(client.pid(connection))
  await_end(server)
}

/// A frame larger than the socket's part size arrives in parts, as a port's
/// long line does, and is joined before it is read.
pub fn a_frame_larger_than_a_socket_part_is_joined_test() -> Nil {
  let path = socket_path("large")
  let server =
    serve(path, fn(socket) {
      handshake(socket)
      let request = read_frame(socket)
      let padding = string.repeat("p", 1_048_576)
      send_frame(
        socket,
        "{\"jsonrpc\":\"2.0\",\"id\":"
          <> int.to_string(id_of(request))
          <> ",\"result\":{\"tools\":[{\"name\":\"echo\",\"inputSchema\":{\"type\":\"object\"},\"description\":\""
          <> padding
          <> "\"}]}}\n",
      )
      let _ = read_frame(socket)
      Nil
    })

  let assert Ok(connection) =
    client.start(client.Socket(path), startup_ms, process.self())
  let assert Ok(page) = client.request(connection, "tools/list", "{}", call_ms)
  let assert Ok(names) =
    decode.run(
      page,
      decode.at(["tools"], decode.list(decode.at(["name"], decode.string))),
    )
  names |> should.equal(["echo"])
  client.close(connection)
  await_end(client.pid(connection))
  await_end(server)
}

/// A path nothing answers on is the start error that names why.
pub fn refused_socket_connect_is_unreachable_with_the_reason_test() -> Nil {
  let path = socket_path("refused")
  let assert Error(client.Failed(reason, mcp_check.Unreachable)) =
    client.start(client.Socket(path), startup_ms, process.self())
  string.contains(reason, "enoent") |> should.be_true
}

/// A peer that closes the socket ends the connection, so the request it never
/// answered fails as lost, as a stdio server's exit does.
pub fn a_socket_that_closes_fails_a_pending_caller_with_lost_test() -> Nil {
  let path = socket_path("closed")
  let server =
    serve(path, fn(socket) {
      handshake(socket)
      let _request = read_frame(socket)
      Nil
    })

  let assert Ok(connection) =
    client.start(client.Socket(path), startup_ms, process.self())
  let answer = client.request(connection, "tools/call", "{}", call_ms)
  let assert Error(client.Lost(_)) = answer
  client.close(connection)
  await_end(client.pid(connection))
  await_end(server)
}

/// A socket path of this test's own, short enough for `sun_path`.
fn socket_path(name: String) -> String {
  "/tmp/albedo-mcp-" <> name <> "-" <> int.to_string(unique()) <> ".sock"
}

/// Listens on `path` and runs `script` for the client that connects, then
/// closes the socket and removes its file.
fn serve(path: String, script: fn(Socket) -> Nil) -> process.Pid {
  // A run that failed left its file, and unique integers repeat across runs.
  let _ = delete_file(path)
  let assert Ok(listener) = listen(path)
  process.spawn_unlinked(fn() {
    case accept(listener) {
      Ok(socket) -> {
        script(socket)
        let _ = gen_tcp_close(socket)
        Nil
      }
      Error(_) -> Nil
    }
    let _ = gen_tcp_close(listener)
    let _ = delete_file(path)
  })
}

/// Answers the client's opening as a 2025-11-25 server does: an error to
/// `server/discover`, `initialize`, and then its notification.
fn handshake(socket: Socket) -> Nil {
  send_error(socket, id_of(read_frame(socket)), -32_601, "Method not found")
  send_result(
    socket,
    id_of(read_frame(socket)),
    "{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"serverInfo\":{\"name\":\"fake\",\"version\":\"1\"}}",
  )
  let _ = read_frame(socket)
  Nil
}

fn read_frame(socket: Socket) -> String {
  case gen_tcp_recv(socket, 0, read_ms) {
    Ok(bytes) -> bit_array.to_string(bytes) |> result.unwrap("")
    Error(_) -> ""
  }
}

fn id_of(frame: String) -> Int {
  json.parse(frame, decode.at(["id"], decode.int)) |> result.unwrap(-1)
}

fn send_result(socket: Socket, id: Int, result: String) -> Nil {
  send_frame(
    socket,
    "{\"jsonrpc\":\"2.0\",\"id\":"
      <> int.to_string(id)
      <> ",\"result\":"
      <> result
      <> "}\n",
  )
}

fn send_error(socket: Socket, id: Int, code: Int, message: String) -> Nil {
  send_frame(
    socket,
    "{\"jsonrpc\":\"2.0\",\"id\":"
      <> int.to_string(id)
      <> ",\"error\":{\"code\":"
      <> int.to_string(code)
      <> ",\"message\":\""
      <> message
      <> "\"}}\n",
  )
}

fn send_frame(socket: Socket, text: String) -> Nil {
  let _ = gen_tcp_send(socket, <<text:utf8>>)
  Nil
}

/// Waits for the process to end, so a test leaves nothing running.
fn await_end(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(read_ms)
  Nil
}

fn listen(path: String) -> Result(Listener, Dynamic) {
  gen_tcp_listen(0, [
    term(#(atom_of("ifaddr"), term(#(atom_of("local"), path)))),
    atom_of("binary"),
    term(#(atom_of("packet"), atom_of("line"))),
    term(#(atom_of("active"), dynamic.bool(False))),
    term(#(atom_of("reuseaddr"), dynamic.bool(True))),
  ])
}

fn atom_of(name: String) -> Dynamic {
  atom.to_dynamic(atom.create(name))
}

/// The positive integer that keeps this run's socket paths apart.
fn unique() -> Int {
  unique_integer([atom.create("positive")])
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(atom.Atom)) -> Int

@external(erlang, "gen_tcp", "listen")
fn gen_tcp_listen(
  port: Int,
  options: List(Dynamic),
) -> Result(Listener, Dynamic)

@external(erlang, "gen_tcp", "accept")
fn accept(listener: Listener) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "recv")
fn gen_tcp_recv(
  socket: Socket,
  length: Int,
  timeout_ms: Int,
) -> Result(BitArray, Dynamic)

@external(erlang, "gen_tcp", "send")
fn gen_tcp_send(socket: Socket, bytes: BitArray) -> Dynamic

@external(erlang, "gen_tcp", "close")
fn gen_tcp_close(socket: Socket) -> Dynamic

@external(erlang, "file", "delete")
fn delete_file(path: String) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn term(value: a) -> Dynamic
