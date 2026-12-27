//// JSON-RPC 2.0 as MCP uses it: the frames albedo sends, and what each
//// message a server sends means. Params and results stay JSON text going out
//// and decoded terms coming in, so a tool's arguments reach the wire as the
//// model wrote them.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

/// The id of a request the server sent: a number or a string.
pub type Id {
  NumberId(Int)
  TextId(String)
}

/// A JSON-RPC error object; `data` is JSON null when it had none.
pub type Rejection {
  Rejection(code: Int, message: String, data: Dynamic)
}

pub type Incoming {
  /// The answer to one of albedo's requests, which always use integer ids.
  Response(id: Int, outcome: Result(Dynamic, Rejection))
  /// A request the server sent, which needs an answer.
  Request(id: Id, method: String)
  /// A notification the server sent, which needs no answer. `params` is the
  /// value it carried, JSON null when it carried none: untrusted, so each
  /// consumer decodes and bounds what it reads.
  Notification(method: String, params: Dynamic)
}

pub const method_not_found = -32_601

/// The errors only a 2026-07-28 server sends; one of them answering a probe
/// means the server is modern even though the request failed.
pub const header_mismatch = -32_020

pub const missing_client_capability = -32_021

pub const unsupported_protocol_version = -32_022

/// A request frame; `params` is a JSON object's text.
pub fn request(id: Int, method: String, params: String) -> StringTree {
  string_tree.from_strings([
    "{\"jsonrpc\":\"2.0\",\"id\":",
    int.to_string(id),
    ",\"method\":",
    json.to_string(json.string(method)),
    ",\"params\":",
    params,
    "}",
  ])
}

/// `params` (a JSON object's text) with `_meta` added as its first member.
pub fn with_meta(params: String, meta: Json) -> String {
  let meta = "{\"_meta\":" <> json.to_string(meta)
  case string.trim_start(params) {
    "{" <> rest ->
      case string.trim_start(rest) {
        "}" <> _ -> meta <> "}"
        _ -> meta <> "," <> rest
      }
    _ -> params
  }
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

/// The messages in one line, body, or event: a single message or a batch.
/// A message that is neither a request, a notification, nor a response to an
/// integer id is dropped; text that is not JSON is an error.
pub fn decode(text: String) -> Result(List(Incoming), Nil) {
  use value <- result.try(
    json.parse(text, decode.dynamic) |> result.replace_error(Nil),
  )
  let messages = case decode.run(value, decode.list(decode.dynamic)) {
    Ok(batch) -> batch
    Error(_) -> [value]
  }
  Ok(
    list.filter_map(messages, fn(message) {
      case decode.run(message, incoming()) {
        Ok(Some(incoming)) -> Ok(incoming)
        _ -> Error(Nil)
      }
    }),
  )
}

fn incoming() -> decode.Decoder(Option(Incoming)) {
  use method <- decode.optional_field(
    "method",
    None,
    decode.optional(decode.string),
  )
  use id <- decode.optional_field("id", None, decode.optional(id_decoder()))
  case method, id {
    Some(method), Some(id) -> decode.success(Some(Request(id, method)))
    Some(method), None -> {
      use params <- decode.optional_field(
        "params",
        dynamic.nil(),
        decode.dynamic,
      )
      decode.success(Some(Notification(method, params)))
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
