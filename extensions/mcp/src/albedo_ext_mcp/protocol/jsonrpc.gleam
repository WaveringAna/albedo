//// JSON-RPC 2.0 as MCP uses it: the frames albedo sends, and what each
//// message a server sends means. Params and results stay JSON text going out
//// and decoded terms coming in, so a tool's arguments reach the wire as the
//// model wrote them. The other frame shapes are `mcp_client.openapi.yaml`'s.

import albedo_ext_mcp/generated/protocol/rpc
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
  rpc.NotificationFrame(method:, params:)
  |> rpc.encode_notification_frame
  |> json.to_string_tree
}

pub fn result(id: Id, value: Json) -> StringTree {
  rpc.ResultFrame(id: encode_id(id), result: value)
  |> rpc.encode_result_frame
  |> json.to_string_tree
}

pub fn error(id: Id, code: Int, message: String) -> StringTree {
  rpc.ErrorFrame(id: encode_id(id), error: rpc.ErrorObject(code:, message:))
  |> rpc.encode_error_frame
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
  use envelope <- decode.then(rpc.envelope_decoder())
  case option.flatten(envelope.method), option.flatten(envelope.id) {
    Some(method), Some(rpc.RequestIdInt(id)) ->
      decode.success(Some(Request(NumberId(id), method)))
    Some(method), Some(rpc.RequestIdString(id)) ->
      decode.success(Some(Request(TextId(id), method)))
    Some(method), None -> {
      let params = option.unwrap(envelope.params, dynamic.nil())
      decode.success(Some(Notification(method, params)))
    }
    None, Some(rpc.RequestIdInt(id)) -> response(id)
    None, _ -> decode.success(None)
  }
}

fn response(id: Int) -> decode.Decoder(Option(Incoming)) {
  use answer <- decode.then(rpc.response_envelope_decoder())
  case option.flatten(answer.error), answer.result {
    Some(error), _ -> {
      let rejection =
        Rejection(
          error.code,
          option.unwrap(error.message, ""),
          option.unwrap(error.data, dynamic.nil()),
        )
      decode.success(Some(Response(id, Error(rejection))))
    }
    None, Some(value) -> decode.success(Some(Response(id, Ok(value))))
    None, None -> decode.failure(None, "a result or an error")
  }
}
