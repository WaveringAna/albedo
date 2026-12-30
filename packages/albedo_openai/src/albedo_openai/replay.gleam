//// Request-only repair of provider replay. Stored output remains unchanged.

import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_bytes/term
import albedo_json/fields
import albedo_model as types
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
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
      fields.put(value, "tool_calls", dynamic.list(calls))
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

/// Marks a reasoning item whose `encrypted_content` storage dropped. The
/// Responses API refuses such an item, so `sendable` leaves it out.
const expired_field = "albedo_expired"

/// An `encrypted_content` this short holds no reasoning. Albedo's proxy puts
/// the id of the response it kept there, which a later request needs.
const min_encrypted_bytes = 128

/// A Responses reasoning item without its `encrypted_content`, marked so it is
/// never sent again. Its id, summary and every other field stay. None for any
/// other item, including a `compaction` item, whose encrypted content is the
/// only copy of the conversation it replaced.
pub fn expire(item: types.ReplayItem) -> Option(types.ReplayItem) {
  let expired = {
    use <- fields.require(types.replay_protocol(item) == types.Responses)
    let value = types.replay_value(item)
    use <- fields.require(fields.string(value, "type") == Ok("reasoning"))
    use encrypted <- result.try(fields.string(value, "encrypted_content"))
    use <- fields.require(
      string.code_unit_size(encrypted) >= min_encrypted_bytes,
    )
    use value <- result.try(without(value, "encrypted_content"))
    fields.put(value, expired_field, dynamic.bool(True))
  }
  case expired {
    Ok(value) -> Some(types.replay_item(types.Responses, value))
    Error(Nil) -> None
  }
}

/// The inputs a request can carry: without expired reasoning items. The
/// messages and calls that followed one in its response lose their `id`,
/// because the API ties an id it issued to the reasoning before it. A call
/// still pairs with its output by `call_id`.
pub fn sendable(inputs: List(types.Input)) -> List(types.Input) {
  sendable_after(inputs, False, [])
}

fn sendable_after(
  inputs: List(types.Input),
  orphaned: Bool,
  kept: List(types.Input),
) -> List(types.Input) {
  case inputs {
    [] -> list.reverse(kept)
    [types.Replay(item), ..rest] -> {
      let value = types.replay_value(item)
      case types.replay_protocol(item), fields.string(value, "type") {
        types.Responses, Ok("reasoning") ->
          case
            fields.bool_or(value, expired_field, False),
            types.replay_has(item, "encrypted_content")
          {
            Ok(True), False -> sendable_after(rest, True, kept)
            _, _ -> sendable_after(rest, False, [types.Replay(item), ..kept])
          }
        types.Responses, Ok("message")
        | types.Responses, Ok("function_call")
          if orphaned
        -> {
          let item =
            without(value, "id")
            |> result.map(types.replay_item(types.Responses, _))
            |> result.unwrap(item)
          sendable_after(rest, True, [types.Replay(item), ..kept])
        }
        _, _ -> sendable_after(rest, orphaned, [types.Replay(item), ..kept])
      }
    }
    [input, ..rest] -> sendable_after(rest, False, [input, ..kept])
  }
}

fn without(value: Dynamic, key: String) -> Result(Dynamic, Nil) {
  fields.object_fields(value)
  |> result.map(fn(object) { term.to_dynamic(dict.delete(object, key)) })
  |> result.replace_error(Nil)
}

fn repair_call(
  call: Dynamic,
  call_id: fn(String) -> String,
) -> Result(Dynamic, Nil) {
  let repaired = result.unwrap(repair_arguments(call), call)
  let repaired = case fields.string(repaired, "call_id") {
    Ok(id) ->
      fields.put(repaired, "call_id", dynamic.string(call_id(id)))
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
        fields.put(call, "function", function)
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
    _ -> fields.put(object, "arguments", dynamic.string("{}"))
  }
}
