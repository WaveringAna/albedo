//// Mistral's Chat Completions as albedo's shared client speaks it, with the
//// endpoint-specific fields: thinking streams as typed content
//// chunks, and replayed assistant messages and tool results carry only the
//// fields and the tool call ids Mistral accepts.

import albedo_bytes/scalars
import albedo_ext_mistral/generated/chat
import albedo_ext_mistral/generated/unreferenced as sub
import albedo_model.{
  type Control, type Error, type Event, type Input, type Request, type Turn,
  Assistant, ChatCompletions, InvalidRequest, Replay, ToolOutput, User,
  UserImage,
} as types
import albedo_model/refusal as openai_refusal
import albedo_model_stream.{type Reducer}
import albedo_openai
import albedo_openai/request as shared
import albedo_openai/stream
import albedo_sdk/network_context
import albedo_sse as sse
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

pub type Client {
  Client(connection: albedo_openai.Client, session_id: String)
}

pub fn stream(
  client: Client,
  request: Request,
  on_event: fn(Event) -> Control,
) -> Result(Turn, Error) {
  use _ <- result.try(albedo_openai.validate_client(client.connection))
  use _ <- result.try(
    case
      string.trim(client.session_id) == ""
      || albedo_openai.unsafe_header(client.session_id)
    {
      True -> Error(types.InvalidRequest("invalid Mistral session identity"))
      False -> Ok(Nil)
    },
  )
  use request <- result.try(prepare(request))
  use prepared <- result.try(
    albedo_openai.encode_request(
      client.connection,
      request,
      fn(protocol, request) { encode(client.session_id, protocol, request) },
    ),
  )
  albedo_openai.exchange(
    albedo_openai.Exchange(..prepared, refusal: refusal),
    network_context.transport(),
    reducer(),
    on_event,
  )
}

/// Mistral's failures: 401 and 403 both mean the key, and a model it does not
/// serve answers 404, or a 400 that says so only in its message.
pub fn refusal(status: Int, body: String) -> types.Error {
  let detail = detail(body)
  let reason = case status {
    401 | 403 -> types.CredentialRejected
    404 -> types.ModelUnavailable
    400 ->
      case string.contains(string.lowercase(body), "invalid model") {
        True -> types.ModelUnavailable
        False -> types.Rejected
      }
    _ ->
      case openai_refusal.openai(status, body) {
        types.Refused(reason, ..) -> reason
        _ -> openai_refusal.by_status(status)
      }
  }
  types.Refused(reason, Some(status), detail)
}

/// Mistral's errors carry `message` at the top level: a string, or for a
/// refused field the validation detail, which is passed on as JSON.
fn detail(body: String) -> String {
  json.parse(body, chat.error_response_decoder())
  |> result.replace_error(Nil)
  |> result.try(extract_error_message)
  |> result.unwrap(body)
  |> string.trim
}

fn extract_error_message(error: chat.ErrorResponse) -> Result(String, Nil) {
  case error.message {
    Some(value) ->
      Ok(
        decode.run(value, decode.string)
        |> result.unwrap(json.to_string(types.encode_value(value))),
      )
    None -> {
      use nested <- result.try(option.to_result(error.error, Nil))
      decode.run(nested, sub.nested_error_decoder())
      |> result.map(fn(parsed) { parsed.message })
      |> result.replace_error(Nil)
    }
  }
}

/// Mistral takes no user message straight after tool results, so one of these
/// stands between them, as pi and oh-my-pi send.
const bridge = "I have processed the tool results."

/// The request with every replayed assistant message and tool result in
/// Mistral's shape. Reasoning is replayed only to a request that reasons:
/// Mistral Vibe sends none at effort `none`, and a model without efforts may
/// not take a thinking chunk at all.
fn prepare(request: Request) -> Result(Request, Error) {
  let thinking = case request.options.effort {
    None | Some(types.NoReasoning) -> False
    Some(_) -> True
  }
  use input <- result.map(prepare_inputs(request.input, thinking, [], []))
  types.Request(..request, input:)
}

/// Rewrites `inputs` in order. `images` holds the user messages carrying the
/// current run of tool results' images, which follow the run after a bridge.
fn prepare_inputs(
  inputs: List(Input),
  thinking: Bool,
  images: List(Input),
  done: List(Input),
) -> Result(List(Input), Error) {
  case inputs, done {
    [Assistant(""), ..rest], _ -> prepare_inputs(rest, thinking, images, done)
    [ToolOutput(id, text, attached), ..rest], _ -> {
      let id = tool_id(id)
      let #(text, images) = case attached {
        [] -> #(text, images)
        _ -> #(
          case text {
            "" -> "(see attached image)"
            _ -> text
          },
          [UserImage("Images from tool call " <> id <> ":", attached), ..images],
        )
      }
      prepare_inputs(rest, thinking, images, [ToolOutput(id, text, []), ..done])
    }
    _, [ToolOutput(..), ..] if images != [] ->
      prepare_inputs(
        inputs,
        thinking,
        [],
        list.append(images, [Assistant(bridge), ..done]),
      )
    [User(_) as next, ..rest], [ToolOutput(..), ..]
    | [UserImage(_, _) as next, ..rest], [ToolOutput(..), ..]
    -> prepare_inputs(rest, thinking, [], [next, Assistant(bridge), ..done])
    [Replay(item), ..rest], _ -> {
      use replayed <- result.try(replay(item, thinking))
      prepare_inputs(rest, thinking, [], list.append(replayed, done))
    }
    [other, ..rest], _ -> prepare_inputs(rest, thinking, [], [other, ..done])
    [], _ -> Ok(list.reverse(done))
  }
}

/// A replayed assistant message in Mistral's shape, or nothing when it has
/// neither content nor tool calls left. A Responses item passes through; the
/// shared encoder refuses it for any chat provider.
fn replay(
  item: types.ReplayItem,
  thinking: Bool,
) -> Result(List(Input), Error) {
  case types.replay_protocol(item) {
    types.Responses -> Ok([Replay(item)])
    ChatCompletions -> replay_chat_completions(item, thinking)
  }
}

fn replay_chat_completions(
  item: types.ReplayItem,
  thinking: Bool,
) -> Result(List(Input), Error) {
  use raw <- result.try(
    types.inspect_item(item, sub.stored_replay_message_decoder())
    |> result.replace_error(InvalidRequest(
      "replayed assistant message is not portable to Mistral",
    )),
  )
  let text = lenient_string(raw.content)
  let reasoning = case lenient_string(raw.reasoning_content) {
    "" -> lenient_string(raw.reasoning)
    value -> value
  }
  let calls = replay_calls(raw.tool_calls)
  let content = replay_content(text, reasoning, thinking)
  case content, calls {
    None, [] -> Ok([])
    _, _ -> {
      let tool_calls = case calls {
        [] -> None
        _ -> Some(calls)
      }
      chat.ReplayAssistantMessage(content:, tool_calls:)
      |> chat.encode_replay_assistant_message
      |> types.replay_from_json(ChatCompletions, _)
      |> result.map(fn(item) { [Replay(item)] })
      |> result.replace_error(InvalidRequest(
        "replayed assistant message is not portable to Mistral",
      ))
    }
  }
}

/// The body Mistral is sent for `request` in `session`: the request in
/// Mistral's shape, encoded with only the fields Mistral documents.
pub fn body(session: String, request: Request) -> Result(StringTree, Error) {
  use request <- result.try(prepare(request))
  encode(session, ChatCompletions, request)
}

/// The shared Chat Completions reducer, fed each chunk once its content
/// chunks are read as text and reasoning.
pub fn reducer() -> Reducer {
  albedo_model_stream.wrap(
    stream.new(ChatCompletions),
    fn(state, data) { stream.feed(state, sse.Event("", chunk(data))) },
    fn(_) { Error(types.UnexpectedEnd) },
  )
}

fn chunk(data: String) -> String {
  case json.parse(data, chat.stream_chunk_decoder()) {
    Ok(parsed) -> {
      let #(changed, choices) =
        list.map_fold(parsed.choices, False, fn(changed, item) {
          let #(next, item_changed) = normalize_choice(item)
          #(changed || item_changed, next)
        })
      case changed {
        True ->
          chat.StreamChunk(..parsed, choices:)
          |> chat.encode_stream_chunk
          |> json.to_string
        False -> data
      }
    }
    Error(_) -> data
  }
}

fn normalize_choice(
  item: chat.StreamChoiceItem,
) -> #(chat.StreamChoiceItem, Bool) {
  case item {
    chat.StreamChoiceItemRawJson(_) -> #(item, False)
    chat.StreamChoiceItemStreamChoice(choice) -> {
      let #(delta, changed) = normalize_delta(choice.delta)
      #(
        chat.StreamChoiceItemStreamChoice(chat.StreamChoice(..choice, delta:)),
        changed,
      )
    }
  }
}

fn normalize_delta(delta: chat.StreamDelta) -> #(chat.StreamDelta, Bool) {
  let dropped_extra = !dict.is_empty(delta.extra_properties)
  let base = chat.StreamDelta(..delta, extra_properties: dict.new())
  let parts =
    delta.content
    |> option.to_result(Nil)
    |> result.try(fn(raw) {
      decode.run(raw, decode.list(decode.dynamic))
      |> result.replace_error(Nil)
    })
  case parts {
    Error(Nil) -> #(base, dropped_extra)
    Ok(items) -> {
      let #(text, thinking) = collect_parts(items)
      let content = case text {
        "" -> None
        _ -> Some(dynamic.string(text))
      }
      let reasoning_content = case thinking {
        "" -> base.reasoning_content
        _ -> Some(dynamic.string(thinking))
      }
      #(chat.StreamDelta(..base, content:, reasoning_content:), True)
    }
  }
}

fn collect_parts(items: List(Dynamic)) -> #(String, String) {
  let pairs =
    list.map(items, fn(item) {
      case decode.run(item, sub.content_part_decoder()) {
        Ok(sub.ContentPartText(part)) -> #(part.text, "")
        Ok(sub.ContentPartThinking(part)) -> #(
          "",
          part.thinking |> list.filter_map(thinking_text) |> string.concat,
        )
        Error(_) -> #("", "")
      }
    })
  #(
    pairs |> list.map(fn(pair) { pair.0 }) |> string.concat,
    pairs |> list.map(fn(pair) { pair.1 }) |> string.concat,
  )
}

fn thinking_text(item: Dynamic) -> Result(String, Nil) {
  case decode.run(item, sub.thinking_fragment_decoder()) {
    Ok(sub.ThinkingFragmentString(text)) -> Ok(text)
    Ok(sub.ThinkingFragmentThinkingTextObject(obj)) -> Ok(obj.text)
    Error(_) -> Error(Nil)
  }
}

fn lenient_string(value: Option(Dynamic)) -> String {
  value
  |> option.then(fn(raw) {
    decode.run(raw, decode.string) |> option.from_result
  })
  |> option.unwrap("")
}

fn replay_calls(raw: Option(Dynamic)) -> List(chat.ReplayToolCall) {
  raw
  |> option.map(fn(value) {
    decode.run(value, decode.list(decode.dynamic))
    |> result.unwrap([])
    |> list.filter_map(fn(entry) {
      use call <- result.map(
        decode.run(entry, sub.stored_replay_tool_call_decoder())
        |> result.replace_error(Nil),
      )
      chat.ReplayToolCall(
        id: tool_id(call.id),
        function: chat.ReplayToolFunction(
          name: call.function.name,
          arguments: option.unwrap(call.function.arguments, json.string("{}")),
        ),
      )
    })
  })
  |> option.unwrap([])
}

fn replay_content(
  text: String,
  reasoning: String,
  thinking: Bool,
) -> Option(chat.ReplayAssistantMessageContent) {
  case thinking, reasoning, text {
    True, reasoning, text if reasoning != "" -> {
      let head =
        chat.ReplayContentChunkThinking(
          chat.ReplayThinkingChunk([chat.ReplayTextChunk(reasoning)]),
        )
      let tail = case text {
        "" -> []
        _ -> [chat.ReplayContentChunkText(chat.ReplayTextChunk(text))]
      }
      Some(chat.ReplayAssistantMessageContentList([head, ..tail]))
    }
    _, _, "" -> None
    _, _, text -> Some(chat.ReplayAssistantMessageContentString(text))
  }
}

fn tool_id(id: String) -> String {
  use <- bool.guard(
    when: string.code_unit_size(id) == 9
      && alphanumeric(bit_array.from_string(id)),
    return: id,
  )
  crypto.hash(crypto.Sha256, bit_array.from_string(id))
  |> bit_array.base16_encode
  |> string.lowercase
  |> scalars.take(9)
}

fn alphanumeric(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<byte, rest:bytes>>
      if byte >= 65
      && byte <= 90
      || byte >= 97
      && byte <= 122
      || byte >= 48
      && byte <= 57
    -> alphanumeric(rest)
    _ -> False
  }
}

/// Mistral requests usage implicitly and accepts `max_tokens`, not OpenAI's alias.
pub fn encode(
  session: String,
  protocol: types.Protocol,
  request: Request,
) -> Result(StringTree, Error) {
  use fields <- result.map(shared.fields(protocol, request))
  let fields = list.filter(fields, fn(field) { field.0 != "service_tier" })
  let fields = case protocol {
    types.Responses -> fields
    ChatCompletions -> {
      let fields =
        fields
        |> list.filter(fn(field) { field.0 != "stream_options" })
        |> list.map(fn(field) {
          case field {
            #("max_completion_tokens", value) -> #("max_tokens", value)
            _ -> field
          }
        })
      case request.options.cache {
        False -> fields
        True -> [#("prompt_cache_key", json.string(session)), ..fields]
      }
    }
  }
  json.to_string_tree(json.object(fields))
}
