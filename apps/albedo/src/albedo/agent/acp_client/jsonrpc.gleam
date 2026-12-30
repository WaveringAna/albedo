//// Newline JSON-RPC 2.0 as an ACP agent speaks it over stdio: the frames the
//// client sends, and what each line the agent sends means. The frame shapes
//// are `acp_client.openapi.yaml`'s.

import albedo/agent/acp_client/generated/wire/rpc
import albedo_sdk/local_agent
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string_tree.{type StringTree}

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
  Request(id: local_agent.Id, method: String, params: Dynamic)
  Notification(method: String, params: Dynamic)
}

pub const method_not_found = -32_601

pub fn request(id: Int, method: String, params: Json) -> StringTree {
  rpc.RequestFrame(id:, method:, params:)
  |> rpc.encode_request_frame
  |> json.to_string_tree
}

pub fn notification(method: String, params: Json) -> StringTree {
  rpc.NotificationFrame(method:, params:)
  |> rpc.encode_notification_frame
  |> json.to_string_tree
}

pub fn result(id: local_agent.Id, value: Json) -> StringTree {
  rpc.ResultFrame(id: encode_id(id), result: value)
  |> rpc.encode_result_frame
  |> json.to_string_tree
}

pub fn error(id: local_agent.Id, code: Int, message: String) -> StringTree {
  rpc.ErrorFrame(id: encode_id(id), error: rpc.ErrorObject(code:, message:))
  |> rpc.encode_error_frame
  |> json.to_string_tree
}

fn encode_id(id: local_agent.Id) -> Json {
  case id {
    local_agent.NumberId(n) -> json.int(n)
    local_agent.TextId(text) -> json.string(text)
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
  use envelope <- decode.then(rpc.envelope_decoder())
  case option.flatten(envelope.method), option.flatten(envelope.id) {
    Some(method), id -> {
      let params = option.unwrap(envelope.params, dynamic.nil())
      decode.success(
        Some(case id {
          Some(rpc.RequestIdInt(id)) ->
            Request(local_agent.NumberId(id), method, params)
          Some(rpc.RequestIdString(id)) ->
            Request(local_agent.TextId(id), method, params)
          None -> Notification(method, params)
        }),
      )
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
