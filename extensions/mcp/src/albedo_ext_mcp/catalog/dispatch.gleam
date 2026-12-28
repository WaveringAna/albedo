//// One call to an advertised operation: the request its kind sends, the
//// size limit on its result, and what a caller is told when it cannot run.
//// `bundle.call` owns the worker that runs it and its deadline.

import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/client
import albedo_ext_mcp/client/client_progress
import albedo_ext_mcp/protocol/param_headers
import albedo_model as types
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result
import gleam/string

const max_result_bytes = 4_194_304

/// Sends `operation` with `arguments` to its server's client: a tool call,
/// a resource read by `uri`, or a prompt by `name` with its `arguments`.
/// Each asks for progress as `reporting` says, so its timeout is the longest
/// it may wait without hearing any.
pub fn dispatch(
  operation: catalogue.Operation,
  connection: client.Client,
  arguments: Dynamic,
  reporting: client_progress.Reporting,
) -> Result(Dynamic, client.Failure) {
  case operation.kind {
    catalogue.Tool ->
      client.request_with_progress(
        connection,
        "tools/call",
        encode(
          object([
            #("name", dynamic.string(operation.raw)),
            #("arguments", arguments),
          ]),
        ),
        param_headers.values(operation.headers, arguments),
        operation.timeout,
        reporting,
      )
    catalogue.Resource ->
      case decode.run(arguments, decode.at(["uri"], decode.string)) {
        Ok(uri) ->
          request(
            connection,
            "resources/read",
            [#("uri", dynamic.string(uri))],
            operation,
            reporting,
          )
        Error(_) -> Error(invalid_arguments)
      }
    catalogue.Prompt ->
      case decode.run(arguments, prompt_decoder()) {
        Ok(#(name, prompt_arguments)) ->
          request(
            connection,
            "prompts/get",
            [
              #("name", dynamic.string(name)),
              #("arguments", prompt_arguments),
            ],
            operation,
            reporting,
          )
        Error(_) -> Error(invalid_arguments)
      }
  }
}

const invalid_arguments = client.Invalid("invalid arguments")

fn prompt_decoder() -> decode.Decoder(#(String, Dynamic)) {
  use name <- decode.field("name", decode.string)
  use prompt_arguments <- decode.optional_field(
    "arguments",
    object([]),
    decode.dynamic,
  )
  case
    decode.run(prompt_arguments, decode.dict(decode.dynamic, decode.dynamic))
  {
    Ok(_) -> decode.success(#(name, prompt_arguments))
    Error(_) -> decode.failure(#(name, prompt_arguments), "prompt arguments")
  }
}

fn request(
  connection: client.Client,
  method: String,
  params: List(#(String, Dynamic)),
  operation: catalogue.Operation,
  reporting: client_progress.Reporting,
) -> Result(Dynamic, client.Failure) {
  client.request_with_progress(
    connection,
    method,
    encode(object(params)),
    [],
    operation.timeout,
    reporting,
  )
}

/// A server's result as JSON, when it is within the safe output limit.
pub fn encode_result(value: Dynamic) -> Result(String, String) {
  let encoded = encode(value)
  case string.code_unit_size(encoded) <= max_result_bytes {
    True -> Ok(encoded)
    False -> Error("MCP result exceeded the safe output limit")
  }
}

/// Rejects a server's result when its JSON encoding exceeds the safe output limit.
pub fn check_result(value: Dynamic) -> Result(Dynamic, String) {
  encode_result(value) |> result.replace(value)
}

pub fn unavailable(name: String) -> String {
  "MCP server '" <> name <> "' is unavailable"
}

/// What a session is told of a server that needs a sign-in, which differs
/// by where the user signs in to it: the model's context line for a server's
/// name and reason, the session's warning for its name, and the error of a
/// request it refused for its name and reason.
pub type Advice {
  Advice(
    context: fn(String, String) -> String,
    warning: fn(String) -> String,
    call: fn(String, String) -> String,
  )
}

/// The advice for configured servers, which sign in from the MCP settings.
pub fn settings_advice() -> Advice {
  Advice(
    context: fn(name, reason) {
      "MCP server '"
      <> name
      <> "' needs the user to sign in ("
      <> reason
      <> "); its tools join once they sign in from the MCP settings."
    },
    warning: fn(name) {
      "MCP server '"
      <> name
      <> "' needs you to sign in; sign in from /mcp and its tools join the session"
    },
    call: fn(name, reason) {
      "MCP server '"
      <> name
      <> "' needs the user to sign in: "
      <> reason
      <> ". The request did not run; ask the user to sign in from the MCP settings."
    },
  )
}

fn object(fields: List(#(String, Dynamic))) -> Dynamic {
  fields
  |> list.map(fn(field) { #(dynamic.string(field.0), field.1) })
  |> dynamic.properties
}

fn encode(value: Dynamic) -> String {
  types.encode_value(value) |> json.to_string
}
