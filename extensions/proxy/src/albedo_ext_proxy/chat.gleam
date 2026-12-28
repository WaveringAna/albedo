//// OpenAI Chat Completions as seen from the client side of the proxy:
//// requests become albedo's request types, and turns and stream events
//// become completion objects and chunks.

import albedo_bytes
import albedo_bytes/digest
import albedo_bytes/ids
import albedo_bytes/zlib
import albedo_env/log
import albedo_ext_proxy/request
import albedo_model as types
import albedo_model/replay
import albedo_sdk/http_api as api
import albedo_sdk/image
import albedo_sdk/message_content as events
import albedo_sdk/transcript
import albedo_wire/proxy.{
  type ProxyMessageContentListValueItem as Part,
  ProxyMessageContentListValueItemImageUrl as ImageUrl,
  ProxyMessageContentListValueItemInputAudio as InputAudio,
  ProxyMessageContentListValueItemText as Text,
} as wire
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Completion {
  Completion(
    /// The requested model id, which a response repeats until the upstream
    /// names the model that answers.
    requested: String,
    profile: String,
    /// Empty when the client names only a profile: its saved model is used.
    model: String,
    /// Always without input: the conversation is `history`, which the
    /// proxy projects onto the resolved upstream.
    request: types.Request,
    /// The conversation as read. `history` makes it albedo history once the
    /// saved turns it names (`tokens`) are loaded.
    history: List(Read),
    stream: Bool,
    include_usage: Bool,
    /// Stable across one conversation's requests; seeds upstream identity.
    conversation: String,
  )
}

pub fn parse(body: BitArray) -> Result(Completion, String) {
  use raw <- result.try(
    json.parse_bits(body, decode.dynamic)
    |> result.map_error(fn(error) {
      "invalid chat completion request: " <> describe_json_error(error)
    }),
  )
  from_json(raw)
}

fn describe_json_error(error: json.DecodeError) -> String {
  case error {
    json.UnexpectedEndOfInput -> "unexpected end of JSON"
    json.UnexpectedByte(_) -> "unexpected JSON byte"
    json.UnexpectedSequence(_) -> "unexpected JSON sequence"
    json.UnableToDecode(_) -> "invalid JSON"
  }
}

pub fn from_json(raw: Dynamic) -> Result(Completion, String) {
  use req <- result.try(
    decode.run(raw, wire.proxy_completion_request_decoder())
    |> result.map_error(invalid_fields(raw, _)),
  )
  request.log_unknown("request", req.extra_properties)
  use _ <- result.try(
    request.nonblank("model", req.model)
    |> result.replace_error("invalid request fields: model"),
  )
  use _ <- result.try(
    request.token_limit(raw, "max_tokens", req.max_tokens)
    |> result.replace_error("invalid request fields: max_tokens"),
  )
  use _ <- result.try(
    request.token_limit(raw, "max_completion_tokens", req.max_completion_tokens)
    |> result.replace_error("invalid request fields: max_completion_tokens"),
  )
  use tools <- result.try(
    option.unwrap(req.tools, []) |> list.index_map(tool) |> result.all,
  )
  use _ <- result.try(
    req.messages |> list.index_map(validate_message) |> result.all,
  )
  use options <- result.try(options(req))
  let #(profile, model) = request.route(req.model)
  use #(instructions, history, seed) <- result.try(inputs(req.messages))
  let limit = option.or(req.max_completion_tokens, req.max_tokens)
  let include_usage = option.then(req.stream_options, fn(o) { o.include_usage })
  Ok(Completion(
    req.model,
    profile,
    model,
    types.Request(model, instructions, [], tools, limit, options),
    history,
    option.unwrap(req.stream, False),
    option.unwrap(include_usage, False),
    profile <> "\n" <> seed,
  ))
}

fn invalid_fields(raw: Dynamic, errors: List(decode.DecodeError)) -> String {
  case errors {
    [decode.DecodeError(path: ["stop"], found: "List", ..)] ->
      case decode.run(raw, decode.at(["stop"], decode.list(decode.string))) {
        Ok(_) -> "invalid sampling options"
        Error(_) -> "invalid request fields: stop"
      }
    [decode.DecodeError(path: ["tools"], found: "List", ..)] ->
      "invalid tool count or token limit"
    [decode.DecodeError(path: [field], found: found, ..)]
      if { field == "temperature" || field == "top_p" }
      && { found == "Int" || found == "Float" }
    -> "invalid sampling options"
    [
      decode.DecodeError(
        path: ["messages", index, "content"],
        found: "List",
        ..,
      ),
    ] ->
      image_error(raw, index)
      |> result.unwrap(
        "invalid request fields: messages." <> index <> ".content",
      )
    _ -> {
      let fields = list.map(errors, fn(error) { string.join(error.path, ".") })
      "invalid request fields: " <> string.join(fields, ", ")
    }
  }
}

// The generated content union reports the first alternative (String) when
// an image URL fails its pattern. Recover the actionable data URL diagnostic
// only for a rejected list, without weakening the decoder on the success path.
fn image_error(raw: Dynamic, index: String) -> Result(String, Nil) {
  use index <- result.try(int.parse(index))
  use messages <- result.try(
    decode.run(raw, decode.at(["messages"], decode.list(decode.dynamic)))
    |> result.replace_error(Nil),
  )
  use message <- result.try(list.first(list.drop(messages, index)))
  use parts <- result.try(
    decode.run(message, decode.at(["content"], decode.list(decode.dynamic)))
    |> result.replace_error(Nil),
  )
  list.find_map(parts, fn(part) {
    case decode.run(part, wire.proxy_image_part_decoder()) {
      Error([decode.DecodeError(expected: "request:ProxyImagePart", ..)]) ->
        case decode.run(part, decode.at(["image_url", "url"], decode.string)) {
          Ok(url) ->
            case data_image(url) {
              Error(reason) -> Ok(reason)
              Ok(_) -> Error(Nil)
            }
          Error(_) -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

fn tool(
  tool: wire.ProxyToolDefinition,
  index: Int,
) -> Result(types.Tool, String) {
  let function = tool.function
  case string.trim(function.name) {
    "" ->
      Error(
        "invalid request fields: tools."
        <> int.to_string(index)
        <> ".function.name",
      )
    _ ->
      Ok(request.tool(
        function.name,
        function.description,
        function.parameters,
        function.strict,
      ))
  }
}

fn options(req: wire.ProxyCompletionRequest) -> Result(types.Options, String) {
  use direct <- result.try(request.effort(
    req.reasoning_effort,
    "reasoning_effort",
  ))
  use nested <- result.try(request.effort(
    option.then(req.reasoning, fn(r) { r.effort }),
    "reasoning.effort",
  ))
  use choice <- result.try(tool_choice(req.tool_choice))
  let stop = case req.stop {
    None -> []
    Some(wire.ProxyCompletionRequestStopString(text)) -> [text]
    Some(wire.ProxyCompletionRequestStopList(texts)) -> texts
  }
  let format =
    option.map(req.response_format, fn(format) {
      case format {
        wire.ProxyCompletionRequestResponseFormatJsonObject -> types.JsonObject
        wire.ProxyCompletionRequestResponseFormatJsonSchema(spec) ->
          types.JsonSchema(
            spec.name,
            types.encode_value(spec.schema),
            option.unwrap(spec.strict, False),
          )
      }
    })
  Ok(
    types.Options(
      ..types.defaults,
      temperature: req.temperature,
      top_p: req.top_p,
      stop:,
      tool_choice: choice,
      parallel_tool_calls: req.parallel_tool_calls,
      effort: option.or(direct, nested),
      format:,
    ),
  )
}

fn tool_choice(
  choice: Option(wire.ProxyCompletionRequestToolChoice),
) -> Result(Option(types.ToolChoice), String) {
  case choice {
    None -> Ok(None)
    Some(wire.ProxyCompletionRequestToolChoiceString(value)) ->
      Ok(
        Some(case value {
          wire.ProxyCompletionRequestToolChoiceStringValueAuto -> types.AutoTool
          wire.ProxyCompletionRequestToolChoiceStringValueNone -> types.NoTool
          wire.ProxyCompletionRequestToolChoiceStringValueRequired ->
            types.AnyTool
        }),
      )
    Some(wire.ProxyCompletionRequestToolChoiceFunction(function)) ->
      case string.trim(function.name) {
        "" -> Error("invalid request fields: tool_choice.function.name")
        _ -> Ok(Some(types.NamedTool(function.name)))
      }
  }
}

fn parts(message: wire.ProxyMessage) -> List(Part) {
  case option.flatten(message.content) {
    None -> []
    Some(wire.ProxyMessageContentString(text)) -> [
      Text(wire.ProxyTextPart(text)),
    ]
    Some(wire.ProxyMessageContentList(parts)) -> parts
  }
}

fn validate_message(
  message: wire.ProxyMessage,
  index: Int,
) -> Result(Nil, String) {
  let calls = option.unwrap(message.tool_calls, [])
  let path = "invalid request fields: messages." <> int.to_string(index)
  let has_media =
    list.any(parts(message), fn(part) {
      case part {
        ImageUrl(_) | InputAudio(_) -> True
        Text(_) -> False
      }
    })

  use <- bool.guard(
    option.map(message.tool_call_id, string.trim) == Some(""),
    Error(path <> ".tool_call_id"),
  )
  use <- bool.guard(
    { has_media && message.role != wire.ProxyMessageRoleUser }
      || { calls != [] && message.role != wire.ProxyMessageRoleAssistant }
      || {
      message.role == wire.ProxyMessageRoleTool && message.tool_call_id == None
    },
    Error(path),
  )
  calls
  |> list.index_map(fn(call, i) {
    let path = path <> ".tool_calls." <> int.to_string(i)
    case string.trim(call.id), string.trim(call.function.name) {
      "", _ -> Error(path <> ".id")
      _, "" -> Error(path <> ".function.name")
      _, _ -> Ok(Nil)
    }
  })
  |> result.all
  |> result.map(fn(_) { Nil })
}

/// Leading system and developer messages are the instructions. A later one
/// stays where the client put it, as a note the model reads in order.
fn inputs(
  messages: List(wire.ProxyMessage),
) -> Result(#(Option(String), List(Read), String), String) {
  let #(leading, rest) =
    list.split_while(messages, fn(message) { system(message.role) })
  let instructions = case list.map(leading, fn(m) { text(parts(m)) }) {
    [] -> None
    texts -> Some(string.join(texts, "\n\n"))
  }
  use groups <- result.map(
    list.try_map(rest, fn(message) {
      input(message) |> result.map(fn(read) { #(message.role, read) })
    }),
  )
  let seed =
    list.find_map(groups, fn(group) {
      case group {
        #(wire.ProxyMessageRoleUser, read) -> seed(read)
        _ -> Error(Nil)
      }
    })
    |> result.unwrap("")
  #(instructions, list.map(groups, fn(group) { group.1 }), seed)
}

fn system(role: wire.ProxyMessageRole) -> Bool {
  role == wire.ProxyMessageRoleSystem || role == wire.ProxyMessageRoleDeveloper
}

fn input(message: wire.ProxyMessage) -> Result(Read, String) {
  let parts = parts(message)
  case message.role {
    wire.ProxyMessageRoleUser -> user(parts) |> result.map(portable)
    wire.ProxyMessageRoleSystem | wire.ProxyMessageRoleDeveloper ->
      Ok(system_note(text(parts)))
    wire.ProxyMessageRoleTool ->
      Ok(
        portable([
          types.ToolOutput(
            original(option.unwrap(message.tool_call_id, "")),
            text(parts),
            [],
          ),
        ]),
      )
    wire.ProxyMessageRoleAssistant -> {
      let thinking =
        option.or(
          option.flatten(message.reasoning_content),
          option.flatten(message.reasoning),
        )
      let calls =
        list.map(option.unwrap(message.tool_calls, []), fn(call) {
          types.ToolCall(call.id, call.function.name, call.function.arguments)
        })
      assistant_read(text(parts), option.unwrap(thinking, ""), calls)
    }
  }
}

/// A message whose inputs replay the same to every profile.
pub fn portable(inputs: List(types.Input)) -> Read {
  Portable(entries(inputs))
}

/// History the proxy kept itself, replayed as it was kept: native output
/// stays tagged with the profile that produced it.
pub fn restored(entries: List(transcript.Entry)) -> Read {
  Portable(entries)
}

/// The inputs a message replays when no saved turn answers it.
pub fn inputs_of(read: Read) -> List(types.Input) {
  case read {
    Portable(entries) | Carried(portable: entries, ..) ->
      list.map(entries, fn(entry) { entry.input })
  }
}

/// A system or developer message after the instructions, as a note the
/// model reads where the client put it.
pub fn system_note(text: String) -> Read {
  portable([types.User("<system>\n" <> text <> "\n</system>")])
}

fn entries(inputs: List(types.Input)) -> List(transcript.Entry) {
  list.map(inputs, transcript.Entry(_, None, None, None, None, None, False))
}

/// An assistant turn as the client echoes it. A tool-calling turn whose
/// first carried call id names a saved turn replays that turn's own output
/// to the profile that produced it.
pub fn assistant_read(
  content: String,
  thinking: String,
  calls: List(types.ToolCall),
) -> Result(Read, String) {
  case calls {
    [] ->
      case thinking {
        "" -> Ok(portable([types.Assistant(content)]))
        _ ->
          assistant(content, thinking, [])
          |> result.map(fn(item) { portable([item]) })
      }
    calls -> {
      use item <- result.map(assistant(
        content,
        thinking,
        list.map(calls, fn(call) {
          types.ToolCall(..call, id: original(call.id))
        }),
      ))
      case list.find_map(calls, fn(call) { carrier(call.id) }) {
        Ok(carrier) -> Carried(carrier, entries([item]))
        Error(Nil) -> portable([item])
      }
    }
  }
}

/// A tool's output for the call the client names, without the token a
/// carried call id holds.
pub fn tool_output(
  call_id: String,
  output: String,
  images: List(types.Image),
) -> types.Input {
  types.ToolOutput(original(call_id), output, images)
}

// ---- provider state in tool-call ids ---------------------------------------

/// Separates a tool call's own id from the token of its saved turn.
const marker = "__albedo__"

/// A conversation message as read: entries that replay the same to every
/// profile, or a tool-calling assistant turn whose first call id names where
/// its native output is kept, with the portable entries it falls back to.
pub opaque type Read {
  Portable(entries: List(transcript.Entry))
  Carried(carrier: Carrier, portable: List(transcript.Entry))
}

/// Where a tool-calling turn's native output is kept, as its call id says.
type Carrier {
  /// Saved by the proxy under this token (`turns`).
  Stored(token: String)
  /// Packed into the id itself as zlib and URL-safe base64, as the proxy did
  /// before it saved turns. Still read, never written.
  Packed(state: String)
}

/// Why a carried turn replays portably.
pub type Lost {
  /// No saved turn answers the token: it went unused past `turns.kept_seconds`,
  /// or its reply failed before the turn ended.
  Unknown(token: String)
  /// The state did not read back: the client cut or rewrote a packed id, or
  /// a saved row is damaged.
  Damaged
  /// The saved turns could not be read.
  Unavailable(reason: String)
}

/// A fresh token for a reply's saved turn: 16 random bytes as lowercase hex.
pub fn token() -> String {
  ids.random_hex(16)
}

/// The turn with `token` riding on its first call's id.
pub fn carrying(turn: types.Turn, token: String) -> types.Turn {
  case turn.tool_calls {
    [] -> turn
    [first, ..rest] ->
      types.Turn(..turn, tool_calls: [
        types.ToolCall(..first, id: first.id <> marker <> token),
        ..rest
      ])
  }
}

/// What the proxy saves for a turn: its native output, tagged with the
/// profile that produced it, as zlib-compressed JSON.
pub fn state(
  turn: types.Turn,
  profile: String,
  protocol: types.Protocol,
) -> BitArray {
  json.object([
    #("profile", json.string(profile)),
    #("protocol", json.string(types.protocol_name(protocol))),
    #("output", json.array(turn.output, types.replay_json)),
  ])
  |> json.to_string
  |> bit_array.from_string
  |> zlib.compress
}

/// The tokens of the saved turns the conversation replays.
pub fn tokens(completion: Completion) -> List(String) {
  list.filter_map(completion.history, fn(read) {
    case read {
      Carried(Stored(token), _) -> Ok(token)
      _ -> Error(Nil)
    }
  })
}

/// The conversation as albedo history, given the saved state of the tokens
/// it names. A carried turn replays its native output to the profile that
/// produced it; one whose state is missing replays portably, and why is
/// listed after the history.
pub fn history(
  completion: Completion,
  saved: Result(Dict(String, BitArray), String),
) -> #(List(transcript.Entry), List(Lost)) {
  let replayed =
    list.map(completion.history, fn(read) {
      case read {
        Portable(entries) -> #(entries, [])
        Carried(carrier, portable) ->
          case restore(carrier, saved) {
            Ok(entries) -> #(entries, [])
            Error(lost) -> #(portable, [lost])
          }
      }
    })
  #(
    list.flat_map(replayed, fn(pair) { pair.0 }),
    list.flat_map(replayed, fn(pair) { pair.1 }),
  )
}

/// Why a carried turn replays portably, for the daemon log.
pub fn describe_lost(lost: Lost) -> String {
  case lost {
    Unknown(token) -> "no saved turn " <> token
    Damaged -> "carried state did not read back"
    Unavailable(reason) -> "saved turns unavailable: " <> reason
  }
}

fn original(id: String) -> String {
  case string.split_once(id, marker) {
    Ok(#(id, _)) -> id
    Error(_) -> id
  }
}

fn carrier(id: String) -> Result(Carrier, Nil) {
  use #(_, carried) <- result.map(string.split_once(id, marker))
  case is_token(carried) {
    True -> Stored(carried)
    False -> Packed(carried)
  }
}

/// `token` makes 32 lowercase hex digits; packed state is never that short.
fn is_token(text: String) -> Bool {
  string.code_unit_size(text) == 32
  && list.all(string.to_graphemes(text), string.contains("0123456789abcdef", _))
}

fn restore(
  carrier: Carrier,
  saved: Result(Dict(String, BitArray), String),
) -> Result(List(transcript.Entry), Lost) {
  case carrier {
    Packed(state) ->
      albedo_bytes.base64_url_decode(state)
      |> result.try(native(_, max_packed_bytes))
      |> result.replace_error(Damaged)
    Stored(token) -> {
      use saved <- result.try(result.map_error(saved, Unavailable))
      use state <- result.try(
        dict.get(saved, token) |> result.replace_error(Unknown(token)),
      )
      native(state, max_saved_bytes) |> result.replace_error(Damaged)
    }
  }
}

/// The largest state a client-supplied packed id may inflate to.
const max_packed_bytes = 4_194_304

/// The largest saved state read back. The proxy wrote it, so this only
/// bounds a damaged row.
const max_saved_bytes = 67_108_864

/// The entries a turn's compressed state replays, tagged with its profile.
/// A truncated or rewritten state fails the zlib checksum.
fn native(
  state: BitArray,
  max_bytes: Int,
) -> Result(List(transcript.Entry), Nil) {
  use state <- result.try(zlib.inflate(state, max_bytes))
  let decoder = {
    use profile <- decode.field("profile", decode.string)
    use protocol <- decode.field("protocol", types.protocol_decoder())
    use output <- decode.field(
      "output",
      decode.list(types.replay_decoder(protocol)),
    )
    decode.success(
      list.map(output, fn(item) {
        transcript.Entry(
          types.Replay(item),
          None,
          Some(profile),
          None,
          None,
          None,
          False,
        )
      }),
    )
  }
  json.parse_bits(state, decoder) |> result.replace_error(Nil)
}

fn user(parts: List(Part)) -> Result(List(types.Input), String) {
  use images <- result.map(
    list.filter_map(parts, fn(part) {
      case part {
        ImageUrl(part) -> Ok(data_image(part.image_url.url))
        InputAudio(part) -> Ok(audio_clip(part.input_audio))
        Text(_) -> Error(Nil)
      }
    })
    |> result.all,
  )
  case images {
    [] -> [types.User(text(parts))]
    images -> [types.UserImage(text(parts), images)]
  }
}

/// Only inline images: the proxy never fetches a url on a client's behalf.
pub fn data_image(url: String) -> Result(types.Image, String) {
  case string.split_once(url, ";base64,") {
    Ok(#("data:image/" <> media, data)) ->
      case list.contains(["png", "jpeg", "gif", "webp"], media) {
        True -> image.from_base64(data)
        False -> Error("images must use supported base64 data urls")
      }
    _ -> Error("images must be base64 data urls")
  }
}

/// Inline audio as Responses names it: the clip must be the type its data url
/// says, and one Chat Completions could carry, so every route takes the same.
pub fn data_audio(url: String) -> Result(types.Image, String) {
  let refused = "audio must be a wav or mp3 base64 data url"
  case string.split_once(url, ";base64,") {
    Ok(#("data:" <> mime, data)) ->
      case list.contains(types.chat_audio, mime) {
        True -> clip_of(mime, mime, data)
        False -> Error(refused)
      }
    _ -> Error(refused)
  }
}

/// Chat Completions audio arrives inline as wav or mp3; the clip must be the
/// type its `format` names, read from its own container.
fn audio_clip(
  audio: wire.ProxyAudioPartInputAudio,
) -> Result(types.Image, String) {
  let mime = case audio.format {
    wire.ProxyAudioPartInputAudioFormatWav -> "audio/wav"
    wire.ProxyAudioPartInputAudioFormatMp3 -> "audio/mpeg"
  }
  clip_of(
    wire.proxy_audio_part_input_audio_format_to_string(audio.format),
    mime,
    audio.data,
  )
}

fn clip_of(
  name: String,
  mime: String,
  data: String,
) -> Result(types.Image, String) {
  use clip <- result.try(image.media_from_base64(data))
  case types.image_meta(clip).0 == mime {
    True -> Ok(clip)
    False -> Error("input_audio data is not the " <> name <> " it is named")
  }
}

/// OpenAI writes empty assistant content as JSON null, not "".
fn content_value(content: String) -> Option(String) {
  case content {
    "" -> None
    _ -> Some(content)
  }
}

fn assistant(
  content: String,
  thinking: String,
  calls: List(types.ToolCall),
) -> Result(types.Input, String) {
  replay.message(
    json.nullable(content_value(content), json.string),
    thinking,
    None,
    calls,
  )
  |> types.replay_from_json(types.ChatCompletions, _)
  |> result.map(types.Replay)
  |> result.replace_error("invalid assistant tool calls")
}

fn text(parts: List(Part)) -> String {
  parts
  |> list.filter_map(fn(part) {
    case part {
      Text(part) -> Ok(part.text)
      ImageUrl(_) | InputAudio(..) -> Error(Nil)
    }
  })
  |> string.join("\n")
}

/// What a user message seeds its conversation's id with: its text and the
/// hashes of its media. Only a message of one plain input seeds one.
pub fn seed(read: Read) -> Result(String, Nil) {
  case read {
    Portable([transcript.Entry(input: types.User(text), ..)]) -> Ok(text)
    Portable([transcript.Entry(input: types.UserImage(text, images), ..)]) ->
      Ok(
        json.array([text, ..list.map(images, media_hash)], json.string)
        |> json.to_string,
      )
    _ -> Error(Nil)
  }
}

fn media_hash(image: types.Image) -> String {
  case types.image_data(image) {
    types.InlineData(data) ->
      bit_array.base64_decode(data)
      |> result.map(fn(bytes) { digest.hex(digest.sha256(bytes)) })
      |> result.lazy_unwrap(fn() { types.image_identity(image) })
    types.StoredData(hash, ..) -> hash
    types.HeldData(file) -> file
  }
}

// ---- responses -----------------------------------------------------------

pub type Reply {
  Reply(id: String, created: Int, model: String)
}

/// The reply once `event` arrived: named for the model the upstream says is
/// answering, which is the requested one until then.
pub fn answered_by(reply: Reply, event: types.Event) -> Reply {
  case event {
    types.Served(Some(model), _) -> Reply(..reply, model:)
    _ -> reply
  }
}

pub fn completion(reply: Reply, turn: types.Turn) -> Json {
  let content = string.concat(list.map(turn.output, events.output_text))
  let thinking = string.concat(list.map(turn.output, events.thinking_text))
  let message =
    wire.ProxyCompletionChoicesItemMessage(
      content: content_value(content),
      refusal: blocked_text(turn.finish),
      reasoning_content: option.map(content_value(thinking), Some),
      tool_calls: case turn.tool_calls {
        [] -> None
        calls ->
          Some(
            list.map(calls, fn(call) {
              wire.ProxyToolCall(
                call.id,
                wire.ProxyToolCallFunction(call.name, call.arguments),
              )
            }),
          )
      },
    )
  wire.encode_proxy_completion(wire.ProxyCompletion(
    id: reply.id,
    created: reply.created,
    model: reply.model,
    choices: [wire.ProxyCompletionChoicesItem(0, message, finish(turn.finish))],
    usage: option.map(turn.usage, usage),
  ))
}

const empty_delta =
  wire.ProxyChunkChoicesItemDelta(
    role: None,
    content: None,
    refusal: None,
    reasoning_content: None,
    tool_calls: None,
  )

/// The chunk announcing the assistant's turn.
pub fn opening(reply: Reply) -> Json {
  chunk(
    reply,
    wire.ProxyChunkChoicesItemDelta(
      ..empty_delta,
      role: Some(wire.ProxyChunkChoicesItemDeltaRoleAssistant),
      content: Some(""),
    ),
    None,
  )
}

/// What a streamed reply has sent of its tool calls, by the provider's output
/// index, and the token its first call's id carries.
pub opaque type Calls {
  Calls(token: String, sent: Dict(Int, Sent), count: Int)
}

/// A call whose header went out: its index among the reply's calls, its id
/// as sent, and the argument text streamed for it so far, newest first.
type Sent {
  Sent(index: Int, id: String, arguments: List(String))
}

/// No calls sent yet; the first will carry `token`.
pub fn calls(token: String) -> Calls {
  Calls(token, dict.new(), 0)
}

/// Whether any call went out, so its id names the reply's saved turn.
pub fn carries(calls: Calls) -> Bool {
  calls.count > 0
}

/// The chunk for one stream event, if it shows the client anything. Text and
/// thinking stream as they arrive. A call goes out as a header with its id
/// and name once the provider names them, then its argument fragments; the
/// fragments of a call the provider never announced wait for `closing`.
pub fn delta(
  reply: Reply,
  calls: Calls,
  event: types.Event,
) -> #(Calls, Option(Json)) {
  case event {
    types.TextDelta(_, _, text) -> #(
      calls,
      Some(chunk(
        reply,
        wire.ProxyChunkChoicesItemDelta(..empty_delta, content: Some(text)),
        None,
      )),
    )
    types.ThinkingDelta(text) -> #(
      calls,
      Some(chunk(
        reply,
        wire.ProxyChunkChoicesItemDelta(
          ..empty_delta,
          reasoning_content: Some(text),
        ),
        None,
      )),
    )
    types.CallStarted(output_index, id, name) ->
      case dict.has_key(calls.sent, output_index) {
        True -> #(calls, None)
        False -> {
          let index = calls.count
          let id = sent_id(calls, id)
          #(
            Calls(
              ..calls,
              sent: dict.insert(calls.sent, output_index, Sent(index, id, [])),
              count: index + 1,
            ),
            Some(
              tool_calls(reply, [
                call_delta(index, id, name, ""),
              ]),
            ),
          )
        }
      }
    types.ArgumentsDelta(output_index, _, text) ->
      case dict.get(calls.sent, output_index) {
        Ok(Sent(index, id, arguments)) if text != "" -> #(
          Calls(
            ..calls,
            sent: dict.insert(
              calls.sent,
              output_index,
              Sent(index, id, [text, ..arguments]),
            ),
          ),
          Some(tool_calls(reply, [arguments_delta(index, text)])),
        )
        _ -> #(calls, None)
      }
    types.Started(_)
    | types.Responded(_)
    | types.RefusalHeaders(..)
    | types.Metered(..)
    | types.Served(..)
    | types.Billed(_) -> #(calls, None)
  }
}

/// The chunks that settle a streamed turn, ending with usage when asked: the
/// rest of each sent call's arguments, then every call that was never
/// announced, whole. The calls also say whether any went out.
pub fn closing(
  reply: Reply,
  calls: Calls,
  turn: types.Turn,
  include_usage: Bool,
) -> #(Calls, List(Json)) {
  let #(calls, fragments) =
    list.fold(turn.tool_calls, #(calls, []), fn(acc, call) {
      let #(calls, fragments) = acc
      let sent =
        list.key_find(turn.call_indices, call.id)
        |> result.try(dict.get(calls.sent, _))
      case sent {
        Ok(sent) -> #(calls, list.append(remainder(sent, call), fragments))
        Error(Nil) -> {
          let id = sent_id(calls, call.id)
          #(Calls(..calls, count: calls.count + 1), [
            call_delta(calls.count, id, call.name, call.arguments),
            ..fragments
          ])
        }
      }
    })
  let fragments = case fragments {
    [] -> []
    fragments -> [tool_calls(reply, list.reverse(fragments))]
  }
  let refusal = case blocked_text(turn.finish) {
    None -> []
    Some(text) -> [
      chunk(
        reply,
        wire.ProxyChunkChoicesItemDelta(..empty_delta, refusal: Some(text)),
        None,
      ),
    ]
  }
  let metering = case include_usage {
    False -> []
    True -> [
      wire.encode_proxy_chunk(wire.ProxyChunk(
        id: reply.id,
        created: reply.created,
        model: reply.model,
        choices: [],
        usage: Some(option.map(turn.usage, usage)),
      )),
    ]
  }
  #(
    calls,
    list.flatten([
      fragments,
      refusal,
      [chunk(reply, empty_delta, Some(finish(turn.finish)))],
      metering,
    ]),
  )
}

/// The first call to go out carries the reply's token.
fn sent_id(calls: Calls, id: String) -> String {
  case calls.count {
    0 -> carried_id(id, calls.token)
    _ -> id
  }
}

/// A call's id with `token` riding on it, naming its reply's saved turn.
pub fn carried_id(id: String, token: String) -> String {
  id <> marker <> token
}

fn remainder(sent: Sent, call: types.ToolCall) -> List(wire.ProxyToolDelta) {
  case unsent(sent.id, string.concat(list.reverse(sent.arguments)), call) {
    Some(rest) -> [arguments_delta(sent.index, rest)]
    None -> []
  }
}

/// What a call's settled arguments add to the `streamed` part the client
/// has, as `sent_id` was told. A provider that settled its arguments to
/// something other than what streamed (an empty input becoming `{}`) sends
/// the rest; one that rewrote them cannot take back what the client has.
pub fn unsent(
  sent_id: String,
  streamed: String,
  call: types.ToolCall,
) -> Option(String) {
  let size = string.code_unit_size(streamed)
  let rest =
    bit_array.from_string(call.arguments)
    |> bit_array.slice(size, string.code_unit_size(call.arguments) - size)
    |> result.try(bit_array.to_string)
  case string.starts_with(call.arguments, streamed), rest {
    True, Ok("") -> None
    True, Ok(rest) -> Some(rest)
    _, _ -> {
      log.warning(
        "proxy streamed arguments for call "
        <> sent_id
        <> " that its turn then replaced",
      )
      None
    }
  }
}

fn tool_calls(reply: Reply, fragments: List(wire.ProxyToolDelta)) -> Json {
  chunk(
    reply,
    wire.ProxyChunkChoicesItemDelta(..empty_delta, tool_calls: Some(fragments)),
    None,
  )
}

fn call_delta(
  index: Int,
  id: String,
  name: String,
  arguments: String,
) -> wire.ProxyToolDelta {
  wire.ProxyToolDelta(
    index:,
    id: Some(id),
    type_: Some(wire.ProxyToolDeltaTypeFunction),
    function: Some(wire.ProxyToolDeltaFunction(Some(name), arguments)),
  )
}

fn arguments_delta(index: Int, text: String) -> wire.ProxyToolDelta {
  wire.ProxyToolDelta(
    index:,
    id: None,
    type_: None,
    function: Some(wire.ProxyToolDeltaFunction(None, text)),
  )
}

/// Ok when the model takes the requested effort or none was named; otherwise
/// the message names the efforts it does take.
pub fn check_effort(
  model: String,
  effort: Option(types.Effort),
  efforts: List(types.Effort),
) -> Result(Nil, String) {
  case effort {
    None -> Ok(Nil)
    Some(effort) ->
      case list.contains(efforts, effort), efforts {
        True, _ -> Ok(Nil)
        False, [] -> Error("model " <> model <> " takes no reasoning effort")
        False, _ ->
          Error(
            "model "
            <> model
            <> " does not take reasoning effort "
            <> types.effort_name(effort)
            <> " (available: "
            <> string.join(list.map(efforts, types.effort_name), ", ")
            <> ")",
          )
      }
  }
}

pub fn error(message: String) -> Json {
  wire.encode_proxy_error(wire.ProxyError(
    type_: None,
    error: wire.ProxyErrorError(
      message: api.scalar_prefix(message, 4096),
      type_: "albedo_proxy_error",
      code: None,
      param: None,
    ),
  ))
}

fn chunk(
  reply: Reply,
  delta: wire.ProxyChunkChoicesItemDelta,
  finish: Option(wire.ProxyFinishReason),
) -> Json {
  wire.encode_proxy_chunk(wire.ProxyChunk(
    id: reply.id,
    created: reply.created,
    model: reply.model,
    choices: [wire.ProxyChunkChoicesItem(0, delta, finish)],
    usage: None,
  ))
}

fn finish(finish: types.Finish) -> wire.ProxyFinishReason {
  case finish {
    types.Complete | types.OtherFinish(_) -> wire.ProxyFinishReasonStop
    types.ToolCalls -> wire.ProxyFinishReasonToolCalls
    types.LengthLimit -> wire.ProxyFinishReasonLength
    types.ContentFiltered(..) -> wire.ProxyFinishReasonContentFilter
  }
}

/// Why a filter blocked the reply, for the OpenAI wires. Their one place for
/// it is a refusal's text, so the category goes in front of the explanation.
pub fn blocked_text(finish: types.Finish) -> Option(String) {
  case finish {
    types.ContentFiltered(Some(category), Some(explanation)) ->
      Some(category <> ": " <> explanation)
    types.ContentFiltered(category, explanation) ->
      option.or(category, explanation)
    _ -> None
  }
}

fn usage(usage: types.Usage) -> wire.ProxyUsage {
  wire.ProxyUsage(
    prompt_tokens_details: option.map(
      usage.cached_input_tokens,
      wire.ProxyUsagePromptTokensDetails,
    ),
    completion_tokens_details: option.map(
      usage.reasoning_tokens,
      wire.ProxyUsageCompletionTokensDetails,
    ),
    prompt_tokens: usage.input_tokens,
    completion_tokens: usage.output_tokens,
    total_tokens: usage.input_tokens + usage.output_tokens,
  )
}

pub fn id(seed: Int) -> String {
  "chatcmpl-" <> int.to_base36(seed)
}
