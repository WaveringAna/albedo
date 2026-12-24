//// Converts durable provider output into the portable model-input subset.
//// Raw replay remains untouched only for the provider/protocol that produced it.

import albedo_json/decoding
import albedo_model as types
import albedo_model/replay
import albedo_sdk/message_content as events
import albedo_sdk/transcript
import gleam/dict.{type Dict}
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Project newest-first transcript entries for a provider and protocol.
/// The result is also newest-first. Matching native replay is retained;
/// nonportable cross-provider semantics return an error. `repair` rewrites
/// each replay item first; the host chooses it, such as
/// `python_repair.replay_item`.
pub fn for_model(
  newest_first: List(transcript.Entry),
  provider: String,
  protocol: types.Protocol,
  repair: fn(types.ReplayItem) -> types.ReplayItem,
) -> Result(List(types.Input), String) {
  entries_for_model(newest_first, provider, protocol, repair)
  |> result.map(list.map(_, fn(entry) { entry.input }))
}

/// Project newest-first transcript entries for a provider and protocol, keeping
/// each projected item's source timestamp.
pub fn entries_for_model(
  newest_first: List(transcript.Entry),
  provider: String,
  protocol: types.Protocol,
  repair: fn(types.ReplayItem) -> types.ReplayItem,
) -> Result(List(transcript.Entry), String) {
  newest_first
  |> list.reverse
  |> entries_for_model_chronological(provider, protocol, repair)
}

/// Project chronological transcript entries while preserving source timestamps.
pub fn entries_for_model_chronological(
  entries: List(transcript.Entry),
  provider: String,
  protocol: types.Protocol,
  repair: fn(types.ReplayItem) -> types.ReplayItem,
) -> Result(List(transcript.Entry), String) {
  project(entries, provider, protocol, repair, [], empty_chat())
}

fn project(
  entries: List(transcript.Entry),
  provider: String,
  protocol: types.Protocol,
  repair: fn(types.ReplayItem) -> types.ReplayItem,
  projected: List(transcript.Entry),
  pending_chat: ChatSemantic,
) -> Result(List(transcript.Entry), String) {
  case entries {
    [] -> flush_chat(projected, pending_chat)
    [entry, ..rest] -> {
      // Both continuations capture this row's position in the walk.
      let ahead = fn(inputs: List(types.Input)) {
        use projected <- result.try(flush_chat(projected, pending_chat))
        let stamped =
          inputs
          |> list.map(fn(input) { transcript.Entry(..entry, input:) })
        project(
          rest,
          provider,
          protocol,
          repair,
          list.append(list.reverse(stamped), projected),
          empty_chat(),
        )
      }
      let carry = fn(chat: ChatSemantic) {
        project(rest, provider, protocol, repair, projected, chat)
      }
      case entry.input {
        types.Replay(item) ->
          project_replay(
            item,
            entry,
            provider,
            protocol,
            repair,
            pending_chat,
            ahead,
            carry,
          )
        input -> ahead([input])
      }
    }
  }
}

fn project_replay(
  item: types.ReplayItem,
  entry: transcript.Entry,
  provider: String,
  protocol: types.Protocol,
  repair: fn(types.ReplayItem) -> types.ReplayItem,
  pending_chat: ChatSemantic,
  ahead: fn(List(types.Input)) -> Result(List(transcript.Entry), String),
  carry: fn(ChatSemantic) -> Result(List(transcript.Entry), String),
) -> Result(List(transcript.Entry), String) {
  let item = repair(item)
  case
    unfinished(item),
    types.replay_protocol(item) == protocol && entry.provider == Some(provider)
  {
    True, _ -> ahead(unfinished_inputs(item))
    False, True -> ahead([types.Replay(item)])
    False, False ->
      project_portable_replay(item, entry, protocol, pending_chat, ahead, carry)
  }
}

fn project_portable_replay(
  item: types.ReplayItem,
  entry: transcript.Entry,
  protocol: types.Protocol,
  pending_chat: ChatSemantic,
  ahead: fn(List(types.Input)) -> Result(List(transcript.Entry), String),
  carry: fn(ChatSemantic) -> Result(List(transcript.Entry), String),
) -> Result(List(transcript.Entry), String) {
  case types.replay_protocol(item), protocol {
    types.Responses, types.ChatCompletions ->
      project_response_to_chat(item, entry, pending_chat, carry)
    types.Responses, types.Responses -> {
      use inputs <- result.try(canonical_response(item))
      ahead(inputs)
    }
    types.ChatCompletions, target -> {
      use semantics <- result.try(chat_semantics(item))
      use inputs <- result.try(chat_inputs(semantics, target))
      ahead(inputs)
    }
  }
}

fn project_response_to_chat(
  item: types.ReplayItem,
  entry: transcript.Entry,
  pending_chat: ChatSemantic,
  carry: fn(ChatSemantic) -> Result(List(transcript.Entry), String),
) -> Result(List(transcript.Entry), String) {
  use semantic <- result.try(response_semantics(item))
  case semantic {
    ResponseReasoning("") -> carry(pending_chat)
    ResponseReasoning(summary) ->
      carry(add_text(pending_chat, summary, entry.source))
    ResponseCall(call) -> carry(add_call(pending_chat, call, entry.source))
    ResponseText(text) -> carry(add_text(pending_chat, text, entry.source))
  }
}

type ResponseSemantic {
  ResponseReasoning(String)
  ResponseText(String)
  ResponseCall(types.ToolCall)
}

fn canonical_response(
  item: types.ReplayItem,
) -> Result(List(types.Input), String) {
  use semantic <- result.try(response_semantics(item))
  case semantic {
    ResponseReasoning("") -> Ok([])
    ResponseReasoning(summary) -> Ok([types.Assistant(summary)])
    ResponseText(text) -> Ok([types.Assistant(text)])
    ResponseCall(call) ->
      response_call(call)
      |> result.map(fn(item) { [types.Replay(item)] })
  }
}

fn response_semantics(
  item: types.ReplayItem,
) -> Result(ResponseSemantic, String) {
  use kind <- result.try(inspect(
    item,
    decode.field("type", decode.string, decode.success),
    "Responses output item type",
  ))
  case kind {
    "reasoning" -> Ok(ResponseReasoning(events.thinking_text(item)))
    "message" -> response_text(item) |> result.map(ResponseText)
    "function_call" -> response_call_semantics(item) |> result.map(ResponseCall)
    other ->
      Error(
        "cannot transfer Responses output item type "
        <> json.to_string(json.string(other))
        <> "; its semantics are not portable",
      )
  }
}

fn response_text(item: types.ReplayItem) -> Result(String, String) {
  let guard = {
    use role <- decode.field("role", decode.string)
    use _ <- decode.field("content", decode.list(response_part_guard()))
    case role {
      "assistant" -> decode.success(Nil)
      _ -> decode.failure(Nil, "assistant response message")
    }
  }
  use _ <- result.try(inspect(item, guard, "Responses assistant message"))
  use parts <- result.map(inspect_parts(item, "Responses assistant message"))
  parts.spoken
}

fn response_part_guard() -> decode.Decoder(Nil) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "output_text" ->
      decode.field("text", decode.string, fn(_) { decode.success(Nil) })
    "refusal" ->
      decode.field("refusal", decode.string, fn(_) { decode.success(Nil) })
    other ->
      decode.failure(Nil, "portable response content part, got " <> other)
  }
}

fn response_call_semantics(
  item: types.ReplayItem,
) -> Result(types.ToolCall, String) {
  let guard = {
    use status <- decode.optional_field("status", "completed", decode.string)
    case status {
      "completed" -> decode.success(Nil)
      _ -> decode.failure(Nil, "completed function call with identity")
    }
  }
  use _ <- result.try(inspect(item, guard, "Responses function call"))
  use parts <- result.try(inspect_parts(item, "Responses function call"))
  case parts.calls {
    [call] if call.id != "" && call.name != "" -> Ok(call)
    _ -> Error("Responses function call: completed function call with identity")
  }
}

type ChatSemantic {
  ChatSemantic(
    text: List(String),
    calls: List(types.ToolCall),
    source: Option(transcript.SourceRef),
  )
}

fn chat_semantics(item: types.ReplayItem) -> Result(ChatSemantic, String) {
  let guard = {
    use fields <- decode.then(decode.dict(decode.string, decode.dynamic))
    use _ <- decode.then(reject_chat_semantics(fields))
    decode.optional_field(
      "tool_calls",
      [],
      decode.optional(decode.list(chat_call_kind_guard()))
        |> decode.map(option.unwrap(_, [])),
      decode.success,
    )
  }
  use _ <- result.try(inspect(item, guard, "Chat Completions assistant message"))
  use parts <- result.try(inspect_parts(
    item,
    "Chat Completions assistant message",
  ))
  use _ <- result.try(
    case list.all(parts.calls, fn(call) { call.id != "" && call.name != "" }) {
      True -> Ok(Nil)
      False ->
        Error(
          "Chat Completions assistant message: function tool call with identity",
        )
    },
  )
  let summary = case events.thinking_text(item) {
    "" -> []
    text -> [text]
  }
  let content = case parts.text {
    "" -> []
    text -> [text]
  }
  let refusal = case parts.refusal {
    Some(text) if text != "" -> [text]
    _ -> []
  }
  Ok(ChatSemantic(list.flatten([summary, content, refusal]), parts.calls, None))
}

fn reject_chat_semantics(
  fields: Dict(String, dynamic.Dynamic),
) -> decode.Decoder(Nil) {
  case
    fields
    |> dict.keys
    |> list.find(fn(name) { !list.contains(replay.portable_fields, name) })
  {
    Ok(name) ->
      decode.failure(Nil, "known portable assistant field, got " <> name)
    Error(_) -> decode.success(Nil)
  }
}

fn chat_call_kind_guard() -> decode.Decoder(Nil) {
  use kind <- decode.optional_field("type", "function", decode.string)
  case kind {
    "function" -> decode.success(Nil)
    _ -> decode.failure(Nil, "function tool call with identity")
  }
}

fn inspect_parts(
  item: types.ReplayItem,
  context: String,
) -> Result(events.ReplayParts, String) {
  events.replay_parts(item)
  |> result.replace_error(context <> ": invalid replay item")
}

fn empty_chat() -> ChatSemantic {
  ChatSemantic([], [], None)
}

/// A call joins the message being assembled.
fn add_call(
  chat: ChatSemantic,
  call: types.ToolCall,
  source: Option(transcript.SourceRef),
) -> ChatSemantic {
  let ChatSemantic(text, calls, _) = chat
  ChatSemantic(text, [call, ..calls], source)
}

/// Answer text joins the message being assembled.
fn add_text(
  chat: ChatSemantic,
  text: String,
  source: Option(transcript.SourceRef),
) -> ChatSemantic {
  let ChatSemantic(texts, calls, _) = chat
  ChatSemantic([text, ..texts], calls, source)
}

fn chat_inputs(
  semantic: ChatSemantic,
  protocol: types.Protocol,
) -> Result(List(types.Input), String) {
  let ChatSemantic(text, calls, _) = semantic
  case protocol {
    types.ChatCompletions ->
      case calls {
        [] -> Ok(list.map(text, types.Assistant))
        _ ->
          chat_message(text, calls)
          |> result.map(fn(item) { [types.Replay(item)] })
      }
    types.Responses -> {
      use tools <- result.try(
        list.try_map(calls, fn(call) {
          response_call(call) |> result.map(types.Replay)
        }),
      )
      Ok(list.append(list.map(text, types.Assistant), tools))
    }
  }
}

fn flush_chat(
  projected: List(transcript.Entry),
  pending: ChatSemantic,
) -> Result(List(transcript.Entry), String) {
  let ChatSemantic(text, calls, source) = pending
  case text, calls {
    [], [] -> Ok(projected)
    _, _ -> {
      use item <- result.try(chat_message(
        list.reverse(text),
        list.reverse(calls),
      ))
      Ok([
        transcript.Entry(
          types.Replay(item),
          None,
          None,
          None,
          source,
          None,
          False,
        ),
        ..projected
      ])
    }
  }
}

fn chat_message(
  text: List(String),
  calls: List(types.ToolCall),
) -> Result(types.ReplayItem, String) {
  replay_item(
    types.ChatCompletions,
    replay.message(
      case text {
        [] -> json.null()
        text -> json.string(string.concat(text))
      },
      "",
      None,
      calls,
    ),
  )
}

fn response_call(call: types.ToolCall) -> Result(types.ReplayItem, String) {
  replay_item(types.Responses, replay.function_call(call))
}

/// Marks output a turn streamed but never finished. No provider signed or
/// encrypted it, so it is never replayed natively.
const unfinished_field = "albedo_unfinished"

/// The text and thinking a turn streamed before it stopped, as one
/// assistant item the history shows like any other response.
pub fn unfinished_output(
  text: String,
  thinking: String,
) -> Result(types.ReplayItem, String) {
  let fields = [
    #("role", json.string("assistant")),
    #("content", json.string(text)),
    #(unfinished_field, json.bool(True)),
  ]
  replay_item(
    types.ChatCompletions,
    json.object(case thinking {
      "" -> fields
      thinking -> [#("reasoning_content", json.string(thinking)), ..fields]
    }),
  )
}

/// What a model reads of unfinished output: only its text. Its thinking
/// stays in history: Anthropic blocks every later request that carries
/// unsigned reasoning back to the model as `reasoning_extraction`.
fn unfinished_inputs(item: types.ReplayItem) -> List(types.Input) {
  case events.output_text(item) {
    "" -> []
    text -> [types.Assistant(text)]
  }
}

fn unfinished(item: types.ReplayItem) -> Bool {
  types.replay_protocol(item) == types.ChatCompletions
  && types.inspect_item(
    item,
    decode.optional_field(unfinished_field, False, decode.bool, decode.success),
  )
  == Ok(True)
}

fn replay_item(
  protocol: types.Protocol,
  value: json.Json,
) -> Result(types.ReplayItem, String) {
  types.replay_from_json(protocol, value)
  |> result.map_error(fn(error) {
    "could not construct portable replay item: " <> decoding.json_error(error)
  })
}

fn inspect(
  item: types.ReplayItem,
  decoder: decode.Decoder(a),
  context: String,
) -> Result(a, String) {
  types.inspect_item(item, decoder)
  |> result.map_error(fn(error) {
    context <> ": " <> decoding.decode_errors(error)
  })
}
