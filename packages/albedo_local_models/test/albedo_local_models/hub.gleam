//// A loopback stand-in for Hugging Face. It serves files by repository path,
//// honours byte ranges, and records the range each request asked for.

import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import mist

pub type Hub {
  Hub(origin: String, requests: Subject(String))
}

pub type Behaviour {
  Whole
  /// Sends at most this many bytes of the range, then ends the body.
  AtMost(Int)
  /// Ignores ranges and always sends the whole file.
  NoRanges
  /// Sends the client to another address first.
  Redirect(to: String)
  Status(Int)
}

pub fn start(files: List(#(String, BitArray)), behaviour: Behaviour) -> Hub {
  let requests = process.new_subject()
  let ports = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(request) {
      let range =
        request.get_header(request, "range") |> result.unwrap("everything")
      process.send(requests, range)
      answer(files, behaviour, request.path, range)
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(ports, port) })
    |> mist.start
  let assert Ok(port) = process.receive(ports, 5000)
  Hub("http://127.0.0.1:" <> int.to_string(port), requests)
}

/// The ranges asked for so far, oldest first.
pub fn asked(hub: Hub) -> List(String) {
  case process.receive(hub.requests, 0) {
    Ok(range) -> [range, ..asked(hub)]
    Error(Nil) -> []
  }
}

fn answer(
  files: List(#(String, BitArray)),
  behaviour: Behaviour,
  path: String,
  range: String,
) -> response.Response(mist.ResponseData) {
  let moved = string.starts_with(path, "/moved")
  let path = string.replace(path, "/moved", "")
  case behaviour, list.key_find(files, path) {
    Redirect(to), _ if !moved ->
      reply(302, <<>>) |> response.set_header("location", to <> path)
    Status(status), _ -> reply(status, <<>>)
    _, Error(Nil) -> reply(404, <<>>)
    NoRanges, Ok(bytes) -> reply(200, bytes)
    _, Ok(bytes) -> {
      let from =
        string.replace(range, "bytes=", "")
        |> string.replace("-", "")
        |> int.parse
      let start = result.unwrap(from, 0)
      let rest = bit_array.byte_size(bytes) - start
      let length = case behaviour {
        AtMost(limit) -> int.min(limit, rest)
        _ -> rest
      }
      let assert Ok(body) = bit_array.slice(bytes, start, length)
      case from {
        Ok(_) -> reply(206, body)
        Error(Nil) -> reply(200, body)
      }
    }
  }
}

fn reply(status: Int, body: BitArray) -> response.Response(mist.ResponseData) {
  response.new(status)
  |> response.set_body(mist.Bytes(bytes_tree.from_bit_array(body)))
}
