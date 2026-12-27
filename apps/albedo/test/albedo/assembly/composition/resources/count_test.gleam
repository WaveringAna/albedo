//// The bodies count endpoints take carry what the model reads and nothing
//// that only steers generation, which those endpoints refuse.

import albedo_ext_anthropic_api/wire as anthropic_wire
import albedo_model as types
import albedo_openai
import albedo_openai/count
import gleam/json
import gleam/option.{Some}
import gleam/string

fn sample() -> types.Request {
  types.Request(
    ..albedo_openai.request("model-a", [types.User("hello")]),
    instructions: Some("be brief"),
    max_output_tokens: Some(4096),
  )
}

pub fn responses_count_body_reads_like_the_request_without_generation_test() -> Nil {
  let assert Ok(body) = count.responses_body(sample())
  let body = json.to_string(body)
  assert string.contains(body, "\"model\":\"model-a\"")
  assert string.contains(body, "\"instructions\":\"be brief\"")
  assert string.contains(body, "hello")
  assert !string.contains(body, "max_output_tokens")
  assert !string.contains(body, "\"stream\"")
  assert !string.contains(body, "\"store\"")
}

pub fn messages_count_body_has_no_output_limit_or_stream_test() -> Nil {
  let assert Ok(body) = anthropic_wire.count_body(sample())
  let body = json.to_string(body)
  assert string.contains(body, "\"model\":\"model-a\"")
  assert string.contains(body, "be brief")
  assert !string.contains(body, "max_tokens")
  assert !string.contains(body, "\"stream\"")
}

pub fn a_chat_history_counts_as_responses_input_test() -> Nil {
  let assert Ok(item) =
    json.parse(
      "{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}",
      types.replay_decoder(types.ChatCompletions),
    )
  let request =
    albedo_openai.request("model-a", [
      types.User("hello"),
      types.Replay(item),
      types.ToolOutput("c1", "done", []),
    ])
  // The Responses encoder refuses a Chat Completions turn as it is.
  let assert Error(_) = count.responses_body(request)
  let assert Ok(body) = count.portable_responses_body(request)
  let body = json.to_string(body)
  assert string.contains(body, "\"type\":\"function_call\"")
  assert string.contains(body, "\"call_id\":\"c1\"")
  assert string.contains(body, "function_call_output")
  assert !string.contains(body, "tool_calls")
}
