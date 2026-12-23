//// What a request says to another albedo's proxy. The defects: storing a
//// conversation nobody asked to keep; a continued request that repeats what
//// the proxy holds or drops what is new; a call id the proxy cannot pair with
//// its own copy; and history from an older proxy that a newer one refuses.

import albedo_ext_albedo_proxy/wire
import albedo_model as types
import albedo_model/replay
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

const long_id =
  "call_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

fn item(value: json.Json) -> types.ReplayItem {
  let assert Ok(item) = types.replay_from_json(types.Responses, value)
  item
}

fn thought() -> types.ReplayItem {
  item(
    json.object([
      #("type", json.string("reasoning")),
      #("encrypted_content", json.string("resp_1")),
      #("summary", json.preprocessed_array([])),
      #(
        "content",
        json.preprocessed_array([
          json.object([
            #("type", json.string("reasoning_text")),
            #("text", json.string("secret plan")),
          ]),
        ]),
      ),
    ]),
  )
}

fn called() -> types.ReplayItem {
  item(replay.function_call(types.ToolCall(long_id, "python", "{}")))
}

fn request() -> types.Request {
  types.Request(
    "claude/opus",
    Some("be brief"),
    [
      types.User("look"),
      types.Replay(thought()),
      types.Replay(called()),
      types.ToolOutput(long_id, "done", []),
      types.User("and?"),
    ],
    [types.Tool("python", "runs", json.object([]), False)],
    None,
    types.Options(..types.defaults, effort: Some(types.High)),
  )
}

fn sent(mode: Option(types.Thread)) -> #(Option(types.Thread), String) {
  let assert Ok(#(mode, fields)) = wire.body(request(), mode)
  #(mode, json.to_string(json.object(fields)))
}

fn read(body: String, path: List(String), decoder: decode.Decoder(a)) -> a {
  let assert Ok(value) = json.parse(body, decode.at(path, decoder))
  value
}

fn kinds(body: String) -> List(String) {
  read(
    body,
    ["input"],
    decode.list({
      use kind <- decode.optional_field("type", "message", decode.string)
      decode.success(kind)
    }),
  )
}

pub fn a_request_that_asks_for_no_thread_is_not_stored_test() -> Nil {
  let #(mode, body) = sent(None)
  assert mode == None
  assert !read(body, ["store"], decode.bool)
  assert !string.contains(body, "previous_response_id")
  assert list.length(kinds(body)) == 6
}

pub fn a_started_chain_is_stored_whole_test() -> Nil {
  let #(mode, body) = sent(Some(types.StartThread))
  assert mode == Some(types.StartThread)
  assert read(body, ["store"], decode.bool)
  assert !string.contains(body, "previous_response_id")
  assert string.contains(body, "be brief")
  assert kinds(body)
    == [
      "message", "message", "reasoning", "function_call", "function_call_output",
      "message",
    ]
  // The reply it echoes still says which response it was.
  assert string.contains(body, "\"encrypted_content\":\"resp_1\"")
}

pub fn a_continued_chain_sends_only_what_is_new_test() -> Nil {
  let #(_, body) = sent(Some(types.ContinueThread("resp_1")))
  assert read(body, ["previous_response_id"], decode.string) == "resp_1"
  assert read(body, ["store"], decode.bool)
  assert kinds(body) == ["function_call_output", "message"]
  assert !string.contains(body, "be brief")
  // What is not kept with the chain goes on every request.
  assert read(body, ["reasoning", "effort"], decode.string) == "high"
  assert read(body, ["tools"], decode.list(decode.at(["name"], decode.string)))
    == ["python"]
  // The proxy pairs the result with the id it gave the call.
  assert string.contains(body, long_id)
}

pub fn a_continuation_with_nothing_to_continue_starts_test() -> Nil {
  let request = types.Request(..request(), input: [types.User("look")])
  let assert Ok(#(Some(types.StartThread), fields)) =
    wire.body(request, Some(types.ContinueThread("resp_1")))
  let body = json.to_string(json.object(fields))
  assert !string.contains(body, "previous_response_id")
  assert string.contains(body, "be brief")
}

pub fn an_older_proxy_gets_portable_history_without_reasoning_test() -> Nil {
  let assert Ok([
    types.User("look"),
    types.Replay(message),
    types.ToolOutput(id, "done", []),
    types.User("and?"),
  ]) = wire.chat_input(request().input)
  assert id == long_id
  assert types.replay_protocol(message) == types.ChatCompletions
  let message = json.to_string(types.replay_json(message))
  assert string.contains(message, long_id)
  assert !string.contains(message, "secret plan")
}

pub fn an_older_proxys_reply_is_kept_as_responses_items_test() -> Nil {
  let calls = [types.ToolCall("call_1", "python", "{}")]
  let assert Ok(message) =
    types.replay_from_json(
      types.ChatCompletions,
      replay.message(json.string("on it"), "secret plan", None, calls),
    )
  let turn =
    types.Turn(
      Some("chatcmpl_1"),
      [message],
      calls,
      None,
      types.ToolCalls,
      None,
      [#("call_1", 0)],
      None,
    )
  let assert Ok(kept) = wire.responses_turn(turn)
  assert list.map(kept.output, types.replay_protocol)
    == [types.Responses, types.Responses, types.Responses]
  assert types.Turn(..kept, output: turn.output) == turn
  // The next request replays it on either route.
  let input =
    list.append(list.map(kept.output, types.Replay), [
      types.ToolOutput("call_1", "done", []),
    ])
  let assert Ok([types.Replay(_), types.ToolOutput(..)]) =
    wire.chat_input(input)
  let assert Ok(_) = wire.body(types.Request(..request(), input:), None)
  Nil
}

pub fn a_bare_host_gets_the_version_prefix_test() -> Nil {
  assert wire.base_url("http://mac:4318") == "http://mac:4318/v1"
  assert wire.base_url(" http://mac:4318/ ") == "http://mac:4318/v1"
  assert wire.base_url("http://mac:4318/v1/") == "http://mac:4318/v1"
  assert wire.base_url("https://gate.example/albedo/v1")
    == "https://gate.example/albedo/v1"
}
