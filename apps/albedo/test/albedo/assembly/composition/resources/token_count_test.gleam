//// A count endpoint that answers some requests and refuses others. Counting
//// is skipped for a day once an endpoint looks absent, so which refusal
//// marks it absent decides whether every later request is sized by
//// estimate; an end-to-end run cannot reach a subscription's endpoint.

import albedo/support/tcp
import albedo_anthropic/refusal
import albedo_model as types
import albedo_process/atomic
import albedo_property/poll
import albedo_sdk/token_count
import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import mist

/// A local endpoint that refuses a body naming "refuse" and counts the rest.
fn serve() -> String {
  let bound = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(request: request.Request(mist.Connection)) {
      let assert Ok(request) = mist.read_body(request, 1_000_000)
      let body = bit_array.to_string(request.body) |> result.unwrap("")
      case string.contains(body, "refuse") {
        True ->
          response.new(400)
          |> response.set_body(
            mist.Bytes(bytes_tree.from_string(
              "{\"error\":{\"message\":\"bad request\"}}",
            )),
          )
        False ->
          response.new(200)
          |> response.set_body(
            mist.Bytes(bytes_tree.from_string("{\"input_tokens\":7}")),
          )
      }
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(bound, port) })
    |> mist.start
  let assert Ok(port) = process.receive(bound, 5000)
  "http://127.0.0.1:" <> int.to_string(port)
}

fn endpoint(base: String, path: String) -> token_count.Endpoint {
  token_count.Endpoint(
    base <> path,
    [#("content-type", "application/json")],
    ["input_tokens"],
    refusal.http,
    token_count.AnyRefusal,
  )
}

fn ask(
  endpoint: token_count.Endpoint,
  text: String,
) -> Result(Int, types.Error) {
  token_count.ask(endpoint, json.object([#("text", json.string(text))]))
}

pub fn a_refusal_before_any_count_marks_the_endpoint_absent_test() -> Nil {
  let fresh = endpoint(serve(), "/never-counted")
  let assert Error(types.Refused(..)) = ask(fresh, "refuse")
  let assert Error(types.Unsupported(_)) = ask(fresh, "count this")
  Nil
}

pub fn a_refusal_after_a_count_keeps_the_endpoint_test() -> Nil {
  let served = endpoint(serve(), "/counted")
  let assert Ok(7) = ask(served, "count this")
  let assert Error(types.Refused(..)) = ask(served, "refuse")
  let assert Ok(7) = ask(served, "count this too")
  Nil
}

/// A server without the endpoint can answer 404 without reading the body, and
/// close while the pictures in it still go out: the 404 never arrives.
pub fn an_endpoint_that_hangs_up_is_not_asked_again_test() -> Nil {
  let hung_up = atomic.new(1)
  let unserved =
    token_count.Endpoint(
      ..endpoint(hang_up(hung_up), "/unserved"),
      absence: token_count.NotFound,
    )
  let payload = string.repeat("a", 400_000)
  let picture =
    types.StoredData("hash", 400_000, fn() {
      assert poll.eventually(5000, 1, fn() { atomic.get(hung_up, 1) > 0 })
      Ok(payload)
    })
  let body =
    list.repeat(picture, 5)
    |> list.map(types.base64_string)
    |> json.preprocessed_array
  let assert Error(types.ConnectionError(_)) = token_count.ask(unserved, body)
  let assert Error(types.Unsupported(_)) = token_count.ask(unserved, body)
  assert atomic.get(hung_up, 1) == 1
}

/// A local server that answers each request's first bytes and closes,
/// counting in `hung_up`.
fn hang_up(hung_up: atomic.Atomic) -> String {
  let bound = process.new_subject()
  process.spawn(fn() {
    let assert Ok(listener) =
      tcp.listen(0, [tcp.Binary, tcp.Active(False), tcp.Ip(tcp.loopback)])
    process.send(bound, tcp.port(listener))
    answer_and_close(listener, hung_up)
  })
  let assert Ok(port) = process.receive(bound, 5000)
  "http://127.0.0.1:" <> int.to_string(port)
}

fn answer_and_close(listener: tcp.Socket, hung_up: atomic.Atomic) -> Nil {
  let assert Ok(socket) = tcp.accept(listener)
  let assert Ok(_) = tcp.recv(socket, 0, 5000)
  let assert Ok(Nil) =
    tcp.send(socket, <<"HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n">>)
  let _closed = tcp.close(socket)
  atomic.add(hung_up, 1, 1)
  answer_and_close(listener, hung_up)
}
