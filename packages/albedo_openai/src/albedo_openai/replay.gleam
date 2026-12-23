//// Request-only repair of provider replay. Stored output remains unchanged.

import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_json/fields
import albedo_model as types
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result
import gleam/string

/// Send function-call arguments that are a JSON object within the backend's
/// argument size limit byte for byte, and any others, broken, not an object,
/// or too large, as `{}`. A provider can send arguments that a strict backend
/// refuses when replaying them. A Responses `call_id` too long to send is
/// shortened by `call_id`. Other replay fields and the stored item are left
/// intact.
pub fn repair(item: types.ReplayItem) -> types.ReplayItem {
  repair_with(item, call_id)
}

/// `repair` with `call_id` spelling each Responses `call_id`.
pub fn repair_with(
  item: types.ReplayItem,
  call_id: fn(String) -> String,
) -> types.ReplayItem {
  let protocol = types.replay_protocol(item)
  let value = types.replay_value(item)
  let repaired = case protocol {
    types.Responses -> {
      use <- fields.require(fields.string(value, "type") == Ok("function_call"))
      repair_call(value, call_id)
    }
    types.ChatCompletions -> {
      use calls <- result.try(fields.list(value, "tool_calls"))
      use calls <- result.try(repair_calls(calls, False, []))
      put(value, "tool_calls", dynamic.list(calls))
    }
  }
  case repaired {
    Ok(value) -> types.replay_item(protocol, value)
    Error(Nil) -> item
  }
}

/// The Responses API refuses a `call_id` over 64 characters, such as one
/// another provider or the proxy minted. A longer id is sent as its SHA-256 in
/// hex, the same on every request, so a call and its output still pair.
pub fn call_id(id: String) -> String {
  use <- bool.guard(when: scalars.length(id) <= 64, return: id)
  digest.hex(digest.sha256(bit_array.from_string(id)))
}

fn repair_call(
  call: Dynamic,
  call_id: fn(String) -> String,
) -> Result(Dynamic, Nil) {
  let repaired = result.unwrap(repair_arguments(call), call)
  let repaired = case fields.string(repaired, "call_id") {
    Ok(id) ->
      put(repaired, "call_id", dynamic.string(call_id(id)))
      |> result.unwrap(repaired)
    Error(Nil) -> repaired
  }
  case repaired == call {
    True -> Error(Nil)
    False -> Ok(repaired)
  }
}

fn repair_calls(
  calls: List(Dynamic),
  changed: Bool,
  kept: List(Dynamic),
) -> Result(List(Dynamic), Nil) {
  case calls {
    [] if changed -> Ok(list.reverse(kept))
    [] -> Error(Nil)
    [call, ..rest] -> {
      let repaired = {
        use function <- result.try(fields.object(call, "function"))
        use function <- result.try(repair_arguments(function))
        put(call, "function", function)
      }
      case repaired {
        Ok(call) -> repair_calls(rest, True, [call, ..kept])
        Error(Nil) -> repair_calls(rest, changed, [call, ..kept])
      }
    }
  }
}

/// The Responses API rejects function-call arguments longer than 1 MiB.
const max_arguments_bytes = 1_048_576

fn repair_arguments(object: Dynamic) -> Result(Dynamic, Nil) {
  use arguments <- result.try(fields.string(object, "arguments"))
  let size = string.code_unit_size(arguments)
  case json.parse(arguments, decode.dict(decode.string, decode.dynamic)) {
    Ok(_) if size <= max_arguments_bytes -> Error(Nil)
    _ -> put(object, "arguments", dynamic.string("{}"))
  }
}

fn put(object: Dynamic, key: String, value: Dynamic) -> Result(Dynamic, Nil) {
  use object_fields <- result.map(
    fields.object_fields(object) |> result.replace_error(Nil),
  )
  dict.insert(object_fields, key, value)
  |> dict.to_list
  |> list.map(fn(pair) { #(dynamic.string(pair.0), pair.1) })
  |> dynamic.properties
}
