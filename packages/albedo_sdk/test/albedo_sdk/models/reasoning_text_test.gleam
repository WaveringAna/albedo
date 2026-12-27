//// A reasoning item is never the assistant's answer. A server that streams
//// raw reasoning (`reasoning_text`, as DeepSeek and llama.cpp do) keeps it in
//// the item's `content`, where an answer's text lives too, so the history
//// read it as thinking and then again as a reply.

import albedo_model as types
import albedo_sdk/message_content
import albedo_sdk/projection
import albedo_sdk/transcript
import gleam/json
import gleam/list
import gleam/option
import gleam/string
import gleeunit/should

fn responses(body: String) -> types.ReplayItem {
  let assert Ok(item) = json.parse(body, types.replay_decoder(types.Responses))
  item
}

const raw_reasoning =
  "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"content\":[{\"type\":\"reasoning_text\",\"text\":\"weighing the two routes\"}]}"

pub fn raw_reasoning_is_thinking_and_not_an_answer_test() -> Nil {
  let item = responses(raw_reasoning)
  message_content.thinking_text(item) |> should.equal("weighing the two routes")
  message_content.output_text(item) |> should.equal("")
  message_content.visible_assistant_text(types.Replay(item))
  |> should.equal(option.None)
}

pub fn a_message_item_is_still_an_answer_test() -> Nil {
  let item =
    responses(
      "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"use the first\"},{\"type\":\"output_text\",\"text\":\" route\"}]}",
    )
  message_content.output_text(item) |> should.equal("use the first route")
  message_content.thinking_text(item) |> should.equal("")
}

/// Copilot's Gemini route keeps its thinking in `reasoning_text`. Moved to
/// another profile, the answer and that thinking both reach the new model as
/// portable text.
pub fn chat_reasoning_text_stays_portable_on_another_profile_test() -> Nil {
  let assert Ok(item) =
    json.parse(
      "{\"role\":\"assistant\",\"content\":\"answer\",\"reasoning_text\":\"weigh it\"}",
      types.replay_decoder(types.ChatCompletions),
    )
  let entry =
    transcript.Entry(
      types.Replay(item),
      option.None,
      option.Some("first"),
      option.None,
      option.None,
      option.None,
      False,
    )
  let assert Ok(inputs) =
    projection.for_model([entry], "second", types.ChatCompletions, fn(item) {
      item
    })
  let texts =
    list.filter_map(inputs, fn(input) {
      case input {
        types.Assistant(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  assert list.any(texts, string.contains(_, "weigh it"))
  assert list.any(texts, string.contains(_, "answer"))
}
