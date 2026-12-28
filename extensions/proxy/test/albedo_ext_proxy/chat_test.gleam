// Proxy history and encoded provider-state IDs have malformed and truncated wire inputs the E2E flow cannot reliably generate.
import albedo_ext_proxy/chat
import albedo_model as types
import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn parse(body: String) -> Result(chat.Completion, String) {
  chat.parse(<<body:utf8>>)
}

fn inputs(completion: chat.Completion) -> List(types.Input) {
  chat.history(completion, Ok(dict.new())).0
  |> list.map(fn(entry) { entry.input })
}

pub fn tool_history_becomes_replay_and_tool_output_test() -> List(types.Tool) {
  let assert Ok(completion) =
    parse(
      "{\"model\":\"p/m\",\"messages\":[{\"role\":\"user\",\"content\":\"go\"},{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]},{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"ok\"}],\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"bash\"}}]}",
    )
  let assert [
    types.User("go"),
    types.Replay(item),
    types.ToolOutput("c1", "ok", []),
  ] = inputs(completion)
  assert types.inspect_item(
      item,
      decode.at(["tool_calls"], decode.list(decode.at(["id"], decode.string))),
    )
    == Ok(["c1"])
  let assert [types.Tool("bash", "", _, False)] = completion.request.tools
}

pub fn tool_choices_preserve_the_client_selection_test() -> Nil {
  list.each(
    [
      #("\"auto\"", types.AutoTool),
      #("\"none\"", types.NoTool),
      #("\"required\"", types.AnyTool),
      #(
        "{\"type\":\"function\",\"function\":{\"name\":\"bash\"}}",
        types.NamedTool("bash"),
      ),
    ],
    fn(example) {
      let #(choice, expected) = example
      let assert Ok(parsed) =
        parse(
          "{\"model\":\"p/m\",\"messages\":[{\"role\":\"user\",\"content\":\"go\"}],\"tool_choice\":"
          <> choice
          <> "}",
        )
      assert parsed.request.options.tool_choice == Some(expected)
    },
  )
}

pub fn remote_images_are_refused_test() -> Nil {
  let assert Error(message) =
    parse(
      "{\"model\":\"p/m\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"image_url\":{\"url\":\"https://x/y.png\"}}]}]}",
    )
  assert string.contains(message, "data urls")
}

const tiny_wav =
  "UklGRkQDAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YSADAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=="

fn audio_request(format: String, role: String) -> String {
  "{\"model\":\"p/m\",\"messages\":[{\"role\":\""
  <> role
  <> "\",\"content\":[{\"type\":\"text\",\"text\":\"listen\"},{\"type\":\"input_audio\",\"input_audio\":{\"data\":\""
  <> tiny_wav
  <> "\",\"format\":\""
  <> format
  <> "\"}}]}]}"
}

pub fn input_audio_arrives_as_a_clip_test() -> Nil {
  let assert Ok(completion) = parse(audio_request("wav", "user"))
  let assert [types.UserImage("listen", [clip])] = inputs(completion)
  assert types.media_kind(clip) == types.Audio
  assert types.image_meta(clip).0 == "audio/wav"
}

/// Responses names the same clip by a data url.
pub fn responses_audio_arrives_as_a_clip_test() -> Nil {
  let assert Ok(clip) = chat.data_audio("data:audio/wav;base64," <> tiny_wav)
  assert types.image_meta(clip).0 == "audio/wav"
  let assert Error(message) =
    chat.data_audio("data:audio/mpeg;base64," <> tiny_wav)
  assert string.contains(message, "audio/mpeg")
  let assert Error(_) = chat.data_audio("data:audio/ogg;base64," <> tiny_wav)
  let assert Error(_) = chat.data_audio("https://example.com/a.wav")
  Nil
}

pub fn input_audio_must_be_the_format_it_names_test() -> Nil {
  let assert Error(message) = parse(audio_request("mp3", "user"))
  assert string.contains(message, "mp3")
}

pub fn input_audio_belongs_to_user_messages_test() -> Nil {
  list.each(["system", "developer", "assistant", "tool"], fn(role) {
    let assert Error(_) = parse(audio_request("wav", role))
    Nil
  })
}

const token = "0123456789abcdef0123456789abcdef"

pub fn a_saved_turn_replays_its_native_output_test() -> Nil {
  let carried = chat.carrying(responses_turn(), token)
  let assert [first, second] = carried.tool_calls
  assert first.id == "call_1__albedo__" <> token
  assert second.id == "call_2"
  let assert Ok(completion) = parse(echoed(carried))
  assert chat.tokens(completion) == [token]
  let saved =
    dict.from_list([
      #(token, chat.state(responses_turn(), "cx", types.Responses)),
    ])
  let assert #([_, reasoning, call, first_result, second_result], []) =
    chat.history(completion, Ok(saved))
  // The native items return tagged with the profile that produced them.
  assert reasoning.provider == Some("cx")
  let assert types.Replay(item) = reasoning.input
  assert types.replay_protocol(item) == types.Responses
  assert types.inspect_item(
      item,
      decode.at(["encrypted_content"], decode.string),
    )
    == Ok("opaque-state")
  assert call.provider == Some("cx")
  // Results point at the provider's own call ids again.
  assert first_result.input == types.ToolOutput("call_1", "ok", [])
  assert second_result.input == types.ToolOutput("call_2", "ok", [])
}

/// A token no saved turn answers, or a store that cannot be read, replays
/// the turn portably and says why.
pub fn a_missing_saved_turn_replays_portably_test() -> Nil {
  let assert Ok(completion) =
    parse(echoed(chat.carrying(responses_turn(), token)))
  let portable = fn(saved) {
    let #(history, lost) = chat.history(completion, saved)
    let assert [_, call, first_result, _] = history
    assert call.provider == None
    assert first_result.input == types.ToolOutput("call_1", "ok", [])
    lost
  }
  assert portable(Ok(dict.new())) == [chat.Unknown(token)]
  assert portable(Error("busy")) == [chat.Unavailable("busy")]
}

/// Clients still hold ids from before the proxy saved turns: the state
/// packed into the id itself as URL-safe base64.
pub fn a_packed_id_from_before_saved_turns_still_replays_test() -> Nil {
  let packed =
    chat.state(responses_turn(), "cx", types.Responses)
    |> bit_array.base64_url_encode(False)
  let assert [first, second] = responses_turn().tool_calls
  let turn =
    types.Turn(..responses_turn(), tool_calls: [
      types.ToolCall(..first, id: first.id <> "__albedo__" <> packed),
      second,
    ])
  let assert Ok(completion) = parse(echoed(turn))
  assert chat.tokens(completion) == []
  let assert #([_, reasoning, _, first_result, _], []) =
    chat.history(completion, Ok(dict.new()))
  assert reasoning.provider == Some("cx")
  assert first_result.input == types.ToolOutput("call_1", "ok", [])
}

pub fn damaged_state_falls_back_to_portable_history_test() -> Nil {
  let assert Ok(completion) =
    parse(
      "{\"model\":\"cx/m\",\"messages\":[{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"call_1__albedo__not-state\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]},{\"role\":\"tool\",\"tool_call_id\":\"call_1__albedo__not-state\",\"content\":\"ok\"}]}",
    )
  let assert #([call, result], [chat.Damaged]) =
    chat.history(completion, Ok(dict.new()))
  assert call.provider == None
  let assert types.Replay(item) = call.input
  assert types.inspect_item(
      item,
      decode.at(["tool_calls"], decode.list(decode.at(["id"], decode.string))),
    )
    == Ok(["call_1"])
  assert result.input == types.ToolOutput("call_1", "ok", [])
}

/// Clients that normalize ids (LiteLLM #37849) must not corrupt a replay.
/// Short cuts can remove only the zlib checksum and leave complete JSON, so
/// every one replays portably instead of trusting unverified state.
pub fn a_shortened_packed_id_replays_portably_test() -> Nil {
  let packed =
    chat.state(responses_turn(), "cx", types.Responses)
    |> bit_array.base64_url_encode(False)
  let assert [first, second] = responses_turn().tool_calls
  list.each([1, 2, 3, 4, 5, 6], fn(n) {
    let cut = string.drop_end(first.id <> "__albedo__" <> packed, n)
    let shortened =
      types.Turn(..responses_turn(), tool_calls: [
        types.ToolCall(..first, id: cut),
        second,
      ])
    let assert Ok(completion) = parse(echoed(shortened))
    let assert #([_, call, first_result, _], [chat.Damaged]) =
      chat.history(completion, Ok(dict.new()))
    assert call.provider == None
    assert first_result.input == types.ToolOutput("call_1", "ok", [])
  })
}

fn responses_turn() -> types.Turn {
  let assert Ok(reasoning) =
    json.parse(
      "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"opaque-state\"}",
      types.replay_decoder(types.Responses),
    )
  let assert Ok(call) =
    json.parse(
      "{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"bash\",\"arguments\":\"{}\",\"status\":\"completed\"}",
      types.replay_decoder(types.Responses),
    )
  types.Turn(
    Some("r"),
    [reasoning, call],
    [
      types.ToolCall("call_1", "bash", "{}"),
      types.ToolCall("call_2", "bash", "{}"),
    ],
    None,
    types.ToolCalls,
    None,
    [#("call_1", 0), #("call_2", 1)],
    None,
  )
}

/// What a client sends back after this turn: plain chat with our ids.
fn echoed(turn: types.Turn) -> String {
  let calls =
    turn.tool_calls
    |> list.map(fn(call) {
      "{\"id\":\""
      <> call.id
      <> "\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}"
    })
    |> string.join(",")
  let results =
    turn.tool_calls
    |> list.map(fn(call) {
      ",{\"role\":\"tool\",\"tool_call_id\":\""
      <> call.id
      <> "\",\"content\":\"ok\"}"
    })
    |> string.concat
  "{\"model\":\"cx/m\",\"messages\":[{\"role\":\"user\",\"content\":\"go\"},{\"role\":\"assistant\",\"content\":null,\"tool_calls\":["
  <> calls
  <> "]}"
  <> results
  <> "]}"
}

/// Cache writes are not reasoning: a turn that wrote the cache and names no
/// reasoning reports none.
pub fn usage_reports_reasoning_only_when_the_provider_names_it_test() -> Nil {
  let reply = chat.Reply("chatcmpl-1", 0, "p/m")
  let reported = fn(usage) {
    let turn = types.Turn(..responses_turn(), usage: Some(usage))
    chat.completion(reply, turn) |> json.to_string
  }
  let wrote =
    reported(types.Usage(709, 20, Some(0), Some(705), None, None, None))
  assert string.contains(wrote, "\"cached_tokens\":0")
  assert !string.contains(wrote, "reasoning_tokens")
  let thought =
    reported(types.Usage(709, 20, None, Some(705), None, None, Some(12)))
  assert string.contains(thought, "\"reasoning_tokens\":12")
}

pub fn an_effort_the_model_does_not_take_names_the_ones_it_does_test() -> Nil {
  let efforts = [types.Low, types.Medium, types.High]
  assert chat.check_effort("m", None, []) == Ok(Nil)
  assert chat.check_effort("m", Some(types.Low), efforts) == Ok(Nil)
  assert chat.check_effort("m", Some(types.NoReasoning), efforts)
    == Error(
      "model m does not take reasoning effort none (available: low, medium, high)",
    )
  assert chat.check_effort("m", Some(types.Low), [])
    == Error("model m takes no reasoning effort")
}

/// A client names an effort as albedo spells one, at either field; any other
/// name is refused when the request is read.
pub fn a_named_effort_is_read_as_one_or_refused_test() -> Nil {
  let effort = fn(field) {
    parse(
      "{\"model\":\"p/m\",\"messages\":[{\"role\":\"user\",\"content\":\"go\"}],"
      <> field
      <> "}",
    )
    |> fn(parsed) {
      case parsed {
        Ok(completion) -> Ok(completion.request.options.effort)
        Error(_) -> Error(Nil)
      }
    }
  }
  assert effort("\"reasoning_effort\":\"xhigh\"") == Ok(Some(types.XHigh))
  assert effort("\"reasoning\":{\"effort\":\"none\"}")
    == Ok(Some(types.NoReasoning))
  assert effort("\"reasoning_effort\":\"turbo\"") == Error(Nil)
}

/// SDKs send history and provider extras the proxy does not use: a refusal
/// and reasoning text on an assistant turn, provider routing, cache keys and
/// thinking switches. Reading the request must not refuse them, and the tool
/// turn still pairs with its result.
pub fn sdk_extras_are_accepted_and_history_still_pairs_test() -> Nil {
  let assert Ok(completion) =
    parse(
      "{\"model\":\"p/m\",\"messages\":[{\"role\":\"system\",\"content\":\"be brief\"},{\"role\":\"user\",\"content\":\"list files\"},{\"role\":\"assistant\",\"content\":null,\"refusal\":null,\"reasoning_content\":\"checking\",\"tool_calls\":[{\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]},{\"role\":\"tool\",\"tool_call_id\":\"call-1\",\"content\":\"a.txt\"}],\"stream\":true,\"include_reasoning\":true,\"enable_thinking\":true,\"chat_template_kwargs\":{\"enable_thinking\":true},\"provider\":{\"order\":[\"z-ai\"]},\"prompt_cache_key\":\"conversation\",\"reasoning\":{\"enabled\":true}}",
    )
  let assert [
    types.User("list files"),
    types.Replay(_),
    types.ToolOutput("call-1", "a.txt", []),
  ] = inputs(completion)
  assert completion.request.instructions == Some("be brief")
}

pub fn image_only_conversations_use_the_first_images_bytes_test() -> Nil {
  let first =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
  let second =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNg+M8AAAICAQB7CYF4AAAAAElFTkSuQmCC"
  let request = fn(image, suffix) {
    parse(
      "{\"model\":\"p/m\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,"
      <> image
      <> "\"}}]}"
      <> suffix
      <> "]}",
    )
  }
  let assert Ok(original) = request(first, "")
  let assert Ok(other) = request(second, "")
  let assert Ok(continued) =
    request(first, ",{\"role\":\"user\",\"content\":\"another turn\"}")
  assert original.conversation != other.conversation
  assert original.conversation == continued.conversation
}

pub fn a_reply_takes_the_name_of_the_model_that_answers_test() -> Nil {
  let reply = chat.Reply("chatcmpl-1", 0, "p/m")
  let named = fn(event) { chat.answered_by(reply, event).model }
  assert named(types.Served(Some("claude-opus-9-20270101"), None))
    == "claude-opus-9-20270101"
  assert named(types.Served(None, Some("trace"))) == "p/m"
  assert named(types.Started("msg_far")) == "p/m"
}

/// Both token fields and both effort fields must be valid even when the
/// higher-priority field is present. The schema alone permits 1.0 and blanks.
pub fn shadowed_options_and_blank_tool_ids_are_rejected_test() -> Nil {
  let assert Error(_) =
    parse(
      "{\"model\":\"p\",\"messages\":[],\"max_completion_tokens\":8,\"max_tokens\":1.0}",
    )
  let assert Error(_) =
    parse(
      "{\"model\":\"p\",\"messages\":[],\"reasoning_effort\":\"low\",\"reasoning\":{\"effort\":\"unknown\"}}",
    )
  let assert Error(_) =
    parse(
      "{\"model\":\"p\",\"messages\":[{\"role\":\"tool\",\"tool_call_id\":\" \"}]}",
    )
  Nil
}
