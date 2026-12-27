//// Newline JSON-RPC 2.0 as an ACP agent speaks it over stdio: the frames the
//// client sends, and what each line the agent sends means.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string_tree.{type StringTree}

/// The id of a request the agent sent: a number or a string.
pub type Id {
  NumberId(Int)
  TextId(String)
}

/// A JSON-RPC error object; `data` is JSON null when it had none.
pub type Rejection {
  Rejection(code: Int, message: String, data: Dynamic)
}

/// `params` is JSON null when the message carried none. It is untrusted, so
/// each consumer decodes and bounds what it reads.
pub type Incoming {
  /// The answer to one of the client's requests, which use integer ids.
  Response(id: Int, outcome: Result(Dynamic, Rejection))
  /// A request the agent sent, which needs an answer.
  Request(id: Id, method: String, params: Dynamic)
  Notification(method: String, params: Dynamic)
}

pub const method_not_found = -32_601

pub fn request(id: Int, method: String, params: Json) -> StringTree {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", json.int(id)),
    #("method", json.string(method)),
    #("params", params),
  ])
  |> json.to_string_tree
}

pub fn notification(method: String, params: Json) -> StringTree {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("method", json.string(method)),
    #("params", params),
  ])
  |> json.to_string_tree
}

pub fn result(id: Id, value: Json) -> StringTree {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", encode_id(id)),
    #("result", value),
  ])
  |> json.to_string_tree
}

pub fn error(id: Id, code: Int, message: String) -> StringTree {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", encode_id(id)),
    #(
      "error",
      json.object([
        #("code", json.int(code)),
        #("message", json.string(message)),
      ]),
    ),
  ])
  |> json.to_string_tree
}

fn encode_id(id: Id) -> Json {
  case id {
    NumberId(n) -> json.int(n)
    TextId(text) -> json.string(text)
  }
}

/// The message in one line. A line that is not JSON, or is JSON but neither
/// a request, a notification, nor a response to an integer id, is an error.
pub fn decode(line: String) -> Result(Incoming, Nil) {
  json.parse(line, incoming())
  |> result.replace_error(Nil)
  |> result.try(option.to_result(_, Nil))
}

fn incoming() -> decode.Decoder(Option(Incoming)) {
  use method <- decode.optional_field(
    "method",
    None,
    decode.optional(decode.string),
  )
  use id <- decode.optional_field("id", None, decode.optional(id_decoder()))
  case method, id {
    Some(method), id -> {
      use params <- decode.optional_field(
        "params",
        dynamic.nil(),
        decode.dynamic,
      )
      decode.success(
        Some(case id {
          Some(id) -> Request(id, method, params)
          None -> Notification(method, params)
        }),
      )
    }
    None, Some(NumberId(id)) -> response(id)
    None, _ -> decode.success(None)
  }
}

fn response(id: Int) -> decode.Decoder(Option(Incoming)) {
  use rejection <- decode.optional_field(
    "error",
    None,
    decode.optional(rejection()),
  )
  case rejection {
    Some(rejection) -> decode.success(Some(Response(id, Error(rejection))))
    None -> {
      use value <- decode.field("result", decode.dynamic)
      decode.success(Some(Response(id, Ok(value))))
    }
  }
}

fn rejection() -> decode.Decoder(Rejection) {
  use code <- decode.field("code", decode.int)
  use message <- decode.optional_field("message", "", decode.string)
  use data <- decode.optional_field("data", dynamic.nil(), decode.dynamic)
  decode.success(Rejection(code, message, data))
}

fn id_decoder() -> decode.Decoder(Id) {
  decode.one_of(decode.int |> decode.map(NumberId), [
    decode.string |> decode.map(TextId),
  ])
}
