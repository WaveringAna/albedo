//// Assistant replay messages, tool calls, and provider detail blocks.

import albedo_json
import albedo_json/fields
import albedo_model as types
import albedo_model/reasoning
import albedo_protect
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Fields allowed in portable assistant replay and Chat Completions deltas.
pub const portable_fields = [
  "role",
  "content",
  "refusal",
  "tool_calls",
  "reasoning_details",
  ..reasoning.text_fields
]

/// A chat-completions tool call: id, type, and its function envelope.
pub fn tool_call(call: types.ToolCall) -> Json {
  json.object(tool_call_fields(call))
}

/// The fields of `tool_call`, for callers that add their own, such as an index.
pub fn tool_call_fields(call: types.ToolCall) -> List(#(String, Json)) {
  let types.ToolCall(id, name, arguments) = call
  [
    #("id", json.string(id)),
    #("type", json.string("function")),
    #(
      "function",
      json.object([
        #("name", json.string(name)),
        #("arguments", json.string(arguments)),
      ]),
    ),
  ]
}

/// A chat-shaped assistant replay message: content, then reasoning text and
/// provider details, then whole tool calls. Every optional field is omitted
/// when empty, and later fields encode first.
pub fn message(
  content: Json,
  thinking: String,
  details: Option(Json),
  calls: List(types.ToolCall),
) -> Json {
  let fields = [
    #("role", json.string("assistant")),
    #("content", content),
  ]
  let fields = case thinking {
    "" -> fields
    thinking -> [#("reasoning_content", json.string(thinking)), ..fields]
  }
  let fields = case details {
    Some(details) -> [#("reasoning_details", details), ..fields]
    None -> fields
  }
  let fields = case calls {
    [] -> fields
    calls -> [#("tool_calls", json.array(calls, tool_call)), ..fields]
  }
  json.object(fields)
}

/// A tool call as chat-completions messages carry it.
pub fn tool_call_decoder() -> decode.Decoder(types.ToolCall) {
  use id <- decode.field("id", decode.string)
  use name <- decode.subfield(["function", "name"], decode.string)
  use arguments <- decode.subfield(["function", "arguments"], decode.string)
  decode.success(types.ToolCall(id, name, arguments))
}

/// A tool call as a completed Responses `function_call` item.
pub fn function_call(call: types.ToolCall) -> Json {
  let types.ToolCall(id, name, arguments) = call
  json.object([
    #("type", json.string("function_call")),
    #("call_id", json.string(id)),
    #("name", json.string(name)),
    #("arguments", json.string(arguments)),
    #("status", json.string("completed")),
  ])
}

/// A Responses function_call output item, complete with its identity.
pub fn function_call_decoder() -> decode.Decoder(types.ToolCall) {
  use id <- decode.field("call_id", decode.string)
  use name <- decode.field("name", decode.string)
  use arguments <- decode.field("arguments", decode.string)
  use status <- decode.optional_field("status", "completed", decode.string)
  case id != "" && name != "" && status == "completed" {
    True -> decode.success(types.ToolCall(id, name, arguments))
    False ->
      decode.failure(
        types.ToolCall(id, name, arguments),
        "completed function call with identity",
      )
  }
}

/// A replayed assistant message's portable parts: its text, its whole tool
/// calls, and every provider detail `detail` matched, in arrival order.
pub type Message(a) {
  Message(text: String, calls: List(types.ToolCall), details: List(a))
}

pub fn message_decoder(
  detail: decode.Decoder(Option(a)),
) -> decode.Decoder(Message(a)) {
  use text <- decode.optional_field(
    "content",
    None,
    decode.optional(decode.string),
  )
  use calls <- decode.optional_field(
    "tool_calls",
    [],
    decode.optional(decode.list(tool_call_decoder()))
      |> decode.map(option.unwrap(_, [])),
  )
  use details <- decode.optional_field(
    "reasoning_details",
    [],
    decode.optional(decode.list(detail)) |> decode.map(option.unwrap(_, [])),
  )
  decode.success(Message(option.unwrap(text, ""), calls, option.values(details)))
}

/// `item` with the input of every call to the tool `tool` replaced by what
/// `rewrite` answers for it: a Responses `function_call`, the `tool_calls`
/// of a Chat Completions message, and the Bedrock Converse `toolUse` blocks
/// in the `reasoning_details` of a message whose calls changed, which mirror
/// those calls. `rewrite` takes the call's input decoded as a JSON object,
/// and answers its replacement or `Error(Nil)` to keep it. A call whose
/// arguments are not a JSON object, or whose replacement cannot be encoded,
/// such as text cut inside a multibyte character, keeps its arguments. An
/// item with no call rewritten is answered as it is, the same term, so its
/// stored and sent bytes stay the same.
pub fn rewrite_tool_input(
  item: types.ReplayItem,
  tool: String,
  rewrite: fn(Dynamic) -> Result(Dynamic, Nil),
) -> types.ReplayItem {
  let protocol = types.replay_protocol(item)
  case rewrite_value(protocol, types.replay_value(item), tool, rewrite) {
    Ok(updated) -> types.replay_item(protocol, updated)
    Error(Nil) -> item
  }
}

fn rewrite_value(
  protocol: types.Protocol,
  value: Dynamic,
  tool: String,
  rewrite: fn(Dynamic) -> Result(Dynamic, Nil),
) -> Result(Dynamic, Nil) {
  case protocol {
    types.Responses -> {
      use <- fields.require(
        fields.string(value, "type") == Ok("function_call")
        && fields.string(value, "name") == Ok(tool),
      )
      use arguments <- result.try(fields.string(value, "arguments"))
      use arguments <- result.try(rewrite_arguments(arguments, rewrite))
      put(value, "arguments", dynamic.string(arguments))
    }
    types.ChatCompletions -> {
      use calls <- result.try(fields.list(value, "tool_calls"))
      use calls <- result.try(rewrite_calls(calls, tool, rewrite, False, []))
      use updated <- result.map(put(value, "tool_calls", dynamic.list(calls)))
      rewrite_converse_details(updated, tool, rewrite)
    }
  }
}

fn rewrite_calls(
  calls: List(Dynamic),
  tool: String,
  rewrite: fn(Dynamic) -> Result(Dynamic, Nil),
  changed: Bool,
  kept: List(Dynamic),
) -> Result(List(Dynamic), Nil) {
  case calls {
    [] if changed -> Ok(list.reverse(kept))
    [] -> Error(Nil)
    [call, ..rest] ->
      case rewrite_call(call, tool, rewrite) {
        Ok(call) -> rewrite_calls(rest, tool, rewrite, True, [call, ..kept])
        Error(Nil) ->
          rewrite_calls(rest, tool, rewrite, changed, [call, ..kept])
      }
  }
}

fn rewrite_call(
  call: Dynamic,
  tool: String,
  rewrite: fn(Dynamic) -> Result(Dynamic, Nil),
) -> Result(Dynamic, Nil) {
  use function <- result.try(fields.object(call, "function"))
  use <- fields.require(fields.string(function, "name") == Ok(tool))
  use arguments <- result.try(fields.string(function, "arguments"))
  use arguments <- result.try(rewrite_arguments(arguments, rewrite))
  use updated_function <- result.try(put(
    function,
    "arguments",
    dynamic.string(arguments),
  ))
  put(call, "function", updated_function)
}

fn rewrite_converse_details(
  value: Dynamic,
  tool: String,
  rewrite: fn(Dynamic) -> Result(Dynamic, Nil),
) -> Dynamic {
  case fields.list(value, "reasoning_details") {
    Ok(details) ->
      put(
        value,
        "reasoning_details",
        dynamic.list(
          list.map(details, rewrite_converse_detail(_, tool, rewrite)),
        ),
      )
      |> result.unwrap(value)
    Error(Nil) -> value
  }
}

fn rewrite_converse_detail(
  detail: Dynamic,
  tool: String,
  rewrite: fn(Dynamic) -> Result(Dynamic, Nil),
) -> Dynamic {
  case
    fields.string(detail, "type") == Ok("bedrock_converse"),
    fields.list(detail, "blocks")
  {
    True, Ok(blocks) ->
      put(
        detail,
        "blocks",
        dynamic.list(list.map(blocks, rewrite_converse_block(_, tool, rewrite))),
      )
      |> result.unwrap(detail)
    _, _ -> detail
  }
}

fn rewrite_converse_block(
  block: Dynamic,
  tool: String,
  rewrite: fn(Dynamic) -> Result(Dynamic, Nil),
) -> Dynamic {
  let rewritten = {
    use tool_use <- result.try(fields.object(block, "toolUse"))
    use <- fields.require(fields.string(tool_use, "name") == Ok(tool))
    use input <- result.try(fields.object(tool_use, "input"))
    use input <- result.try(rewrite(input))
    use updated_tool_use <- result.try(put(tool_use, "input", input))
    put(block, "toolUse", updated_tool_use)
  }
  result.unwrap(rewritten, block)
}

// Arguments that are a JSON object `rewrite` replaces, re-encoded. OTP's
// `json:encode` raises on invalid UTF-8, which keeps the arguments.
fn rewrite_arguments(
  arguments: String,
  rewrite: fn(Dynamic) -> Result(Dynamic, Nil),
) -> Result(String, Nil) {
  case
    albedo_protect.attempt(fn() {
      use object <- result.try(
        json.parse(arguments, decode.dynamic) |> result.replace_error(Nil),
      )
      use replaced <- result.map(rewrite(object))
      albedo_json.encode(replaced)
    })
  {
    Ok(rewritten) -> rewritten
    Error(_) -> Error(Nil)
  }
}

fn put(object: Dynamic, key: String, value: Dynamic) -> Result(Dynamic, Nil) {
  use map <- result.map(
    fields.object_fields(object) |> result.replace_error(Nil),
  )
  dict.insert(map, key, value)
  |> dict.to_list
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}
