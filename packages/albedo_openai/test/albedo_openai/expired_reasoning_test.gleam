//// Storage drops the encrypted content of old reasoning items. The defects:
//// a request carrying the emptied item, or an id the API ties to it, which
//// the API refuses for the rest of the session; a call parted from its output
//// or moved; reasoning that still has its content left out too; and content
//// dropped that a later request needs.

import albedo_model as types
import albedo_openai/replay
import albedo_openai/request
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub fn an_expired_item_and_the_ids_tied_to_it_are_not_sent_test() -> Nil {
  let assert Some(expired) = replay.expire(reasoning("rs_1"))
  let inputs = [
    types.User("first"),
    types.Replay(expired),
    types.Replay(message("msg_1")),
    types.Replay(call("fc_1", "call_1")),
    types.Replay(call("fc_2", "call_2")),
    types.ToolOutput("call_1", "one", []),
    types.ToolOutput("call_2", "two", []),
    types.Replay(reasoning("rs_2")),
    types.Replay(call("fc_3", "call_3")),
    types.ToolOutput("call_3", "three", []),
  ]
  let assert Ok(sent) = request.inputs(types.Responses, inputs)
  assert list.map(sent, shape)
    == [
      #("", None, None),
      #("message", None, None),
      #("function_call", None, Some("call_1")),
      #("function_call", None, Some("call_2")),
      #("function_call_output", None, Some("call_1")),
      #("function_call_output", None, Some("call_2")),
      #("reasoning", Some("rs_2"), None),
      #("function_call", Some("fc_3"), Some("call_3")),
      #("function_call_output", None, Some("call_3")),
    ]
  let body = json.to_string(json.preprocessed_array(sent))
  assert !string.contains(body, "albedo_expired")
  assert string.contains(body, blob())
  assert string.contains(body, "\"phase\":\"commentary\"")
}

pub fn history_with_nothing_expired_is_sent_as_it_was_test() -> Nil {
  let inputs = [
    types.User("first"),
    types.Replay(reasoning("rs_1")),
    types.Replay(message("msg_1")),
    types.Replay(call("fc_1", "call_1")),
    types.ToolOutput("call_1", "one", []),
    // A server that never encrypts its reasoning still gets it back.
    types.Replay(item("{\"type\":\"reasoning\",\"summary\":[]}")),
    types.Replay(message("msg_2")),
  ]
  assert replay.sendable(inputs) == inputs
}

pub fn only_encrypted_reasoning_expires_test() -> Nil {
  let kept = [
    // The compacted conversation itself.
    item(
      "{\"type\":\"compaction\",\"id\":\"cmp_1\",\"encrypted_content\":\""
      <> blob()
      <> "\"}",
    ),
    // The response id albedo's proxy carries in this field.
    item(
      "{\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":\"resp_"
      <> string.repeat("a", 32)
      <> "\"}",
    ),
    item("{\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":null}"),
    message("msg_1"),
    call("fc_1", "call_1"),
  ]
  use item <- list.each(kept)
  assert replay.expire(item) == None
}

fn shape(
  sent: json.Json,
) -> #(String, option.Option(String), option.Option(String)) {
  let text = fn(name, next) {
    decode.optional_field(name, None, decode.map(decode.string, Some), next)
  }
  let assert Ok(shape) =
    json.parse(json.to_string(sent), {
      use kind <- text("type")
      use id <- text("id")
      use call_id <- text("call_id")
      decode.success(#(option.unwrap(kind, ""), id, call_id))
    })
  shape
}

fn blob() -> String {
  "gAAAAAB" <> string.repeat("x", 600)
}

fn reasoning(id: String) -> types.ReplayItem {
  item(
    "{\"type\":\"reasoning\",\"id\":\""
    <> id
    <> "\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"weighing it\"}],\"encrypted_content\":\""
    <> blob()
    <> "\"}",
  )
}

fn message(id: String) -> types.ReplayItem {
  item(
    "{\"type\":\"message\",\"id\":\""
    <> id
    <> "\",\"role\":\"assistant\",\"phase\":\"commentary\",\"content\":[{\"type\":\"output_text\",\"text\":\"on it\"}]}",
  )
}

fn call(id: String, call_id: String) -> types.ReplayItem {
  item(
    "{\"type\":\"function_call\",\"id\":\""
    <> id
    <> "\",\"call_id\":\""
    <> call_id
    <> "\",\"name\":\"python\",\"arguments\":\"{}\"}",
  )
}

fn item(raw: String) -> types.ReplayItem {
  let assert Ok(item) = json.parse(raw, types.replay_decoder(types.Responses))
  item
}
