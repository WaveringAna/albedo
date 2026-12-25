//// OpenAI Chat Completions as seen from the client side of the proxy:
//// requests become albedo's request types, and turns and stream events
//// become completion objects and chunks.

import albedo_bytes
import albedo_bytes/digest
import albedo_bytes/ids
import albedo_bytes/zlib
import albedo_env/log
import albedo_model as types
import albedo_model/replay
import albedo_sdk/http_api as api
import albedo_sdk/image
import albedo_sdk/message_content as events
import albedo_sdk/transcript
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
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

pub opaque type Part {
  Text(String)
  ImageUrl(String)
  InputAudio(format: AudioFormat, data: String)
}

/// The two containers Chat Completions `input_audio` names.
type AudioFormat {
  Wav
  Mp3
}

pub opaque type Message {
  Message(
    role: String,
    parts: List(Part),
    calls: List(types.ToolCall),
    call_id: String,
    thinking: String,
  )
}

pub fn parse(body: BitArray) -> Result(Completion, String) {
  use fields <- result.try(
    json.parse_bits(body, request_decoder())
    |> result.map_error(fn(error) {
      "invalid chat completion request: " <> describe_json_error(error)
    }),
  )
  from_fields(fields)
}

fn describe_json_error(error: json.DecodeError) -> String {
  case error {
    json.UnexpectedEndOfInput -> "unexpected end of JSON"
    json.UnexpectedByte(_) -> "unexpected JSON byte"
    json.UnexpectedSequence(_) -> "unexpected JSON sequence"
    json.UnableToDecode(errors) ->
      errors
      |> list.map(fn(err) {
        let path = case err.path {
          [] -> "$"
          fields -> "$." <> string.join(fields, ".")
        }
        path <> ": expected " <> err.expected <> ", found " <> err.found
      })
      |> string.join("; ")
  }
}

pub fn from_fields(
  fields: #(
    String,
    List(Message),
    List(types.Tool),
    Bool,
    Bool,
    Option(Int),
    types.Options,
  ),
) -> Result(Completion, String) {
  let #(requested, messages, tools, stream, include_usage, limit, options) =
    fields
  use _ <- result.try(
    case
      list.length(tools) <= 200
      && option.unwrap(limit, 1) > 0
      && option.unwrap(limit, 1) <= 9_007_199_254_740_991
    {
      True -> Ok(Nil)
      False -> Error("invalid tool count or token limit")
    },
  )
  use _ <- result.try(validate_options(options))
  let #(profile, model) = case string.split_once(requested, "/") {
    Ok(#(profile, model)) -> #(profile, model)
    Error(_) -> #(requested, "")
  }
  use #(instructions, history, seed) <- result.try(inputs(messages))
  Ok(Completion(
    requested,
    profile,
    model,
    types.Request(model, instructions, [], tools, limit, options),
    history,
    stream,
    include_usage,
    profile <> "\n" <> seed,
  ))
}

fn request_fields() -> List(String) {
  [
    "model",
    "messages",
    "tools",
    "max_tokens",
    "max_completion_tokens",
    "temperature",
    "top_p",
    "stop",
    "tool_choice",
    "parallel_tool_calls",
    "reasoning_effort",
    "reasoning",
    "response_format",
    "stream",
    "stream_options",
  ]
}

pub fn request_decoder() -> decode.Decoder(
  #(
    String,
    List(Message),
    List(types.Tool),
    Bool,
    Bool,
    Option(Int),
    types.Options,
  ),
) {
  use fields <- decode.then(decode.dict(decode.string, decode.dynamic))
  let unknown =
    dict.keys(fields)
    |> list.filter(fn(name) { !list.contains(request_fields(), name) })
  log_unknown_fields(unknown)
  decode_request()
}

fn log_unknown_fields(fields: List(String)) -> Nil {
  case fields {
    [] -> Nil
    _ ->
      log.debug("proxy ignored request fields: " <> string.join(fields, ", "))
  }
}

fn decode_request() -> decode.Decoder(
  #(
    String,
    List(Message),
    List(types.Tool),
    Bool,
    Bool,
    Option(Int),
    types.Options,
  ),
) {
  let tool =
    api.object(["type", "function"], {
      use _ <- decode.field("type", literal("function"))
      decode.field(
        "function",
        api.object(["name", "description", "parameters", "strict"], {
          use name <- decode.field("name", api.bounded_string(256, True))
          use description <- decode.optional_field(
            "description",
            "",
            decode.string,
          )
          use parameters <- decode.optional_field(
            "parameters",
            json.object([
              #("type", json.string("object")),
              #("properties", json.object([])),
            ]),
            decode.dynamic |> decode.map(types.encode_value),
          )
          use strict <- decode.optional_field("strict", False, decode.bool)
          decode.success(types.Tool(name, description, parameters, strict))
        }),
        decode.success,
      )
    })
  use model <- decode.field("model", api.bounded_string(577, True))
  use messages <- decode.field("messages", decode.list(message_decoder()))
  use tools <- decode.optional_field("tools", [], decode.list(tool))
  use stream <- decode.optional_field("stream", False, decode.bool)
  use include_usage <- decode.optional_field(
    "stream_options",
    False,
    api.object(
      ["include_usage"],
      decode.optional_field("include_usage", False, decode.bool, decode.success),
    ),
  )
  use completion <- decode.optional_field(
    "max_completion_tokens",
    None,
    token_limit() |> decode.map(Some),
  )
  use tokens <- decode.optional_field(
    "max_tokens",
    None,
    token_limit() |> decode.map(Some),
  )
  use options <- decode.then(options_decoder())
  decode.success(#(
    model,
    messages,
    tools,
    stream,
    include_usage,
    option.or(completion, tokens),
    options,
  ))
}

fn maybe(
  name: String,
  decoder: decode.Decoder(a),
) -> decode.Decoder(Option(a)) {
  decode.optional_field(name, None, decoder |> decode.map(Some), decode.success)
}

fn options_decoder() -> decode.Decoder(types.Options) {
  let number =
    decode.one_of(decode.float, [decode.int |> decode.map(int.to_float)])
  let choice = tool_choice_decoder()
  let format = {
    use kind <- decode.field("type", decode.string)
    case kind {
      "json_object" ->
        api.object(["type"], decode.success(Some(types.JsonObject)))
      "json_schema" -> {
        api.object(
          ["type", "json_schema"],
          decode.field(
            "json_schema",
            api.object(["name", "description", "schema", "strict"], {
              use name <- decode.field("name", api.bounded_string(256, False))
              use _ <- decode.optional_field("description", "", decode.string)
              use schema <- decode.field(
                "schema",
                decode.dynamic |> decode.map(types.encode_value),
              )
              use strict <- decode.optional_field("strict", False, decode.bool)
              decode.success(Some(types.JsonSchema(name, schema, strict)))
            }),
            decode.success,
          ),
        )
      }
      _ -> decode.failure(None, "supported response format")
    }
  }
  use temperature <- decode.then(maybe("temperature", number))
  use top_p <- decode.then(maybe("top_p", number))
  use stop <- decode.optional_field(
    "stop",
    [],
    decode.one_of(decode.list(decode.string), [
      decode.string |> decode.map(fn(stop) { [stop] }),
    ]),
  )
  use tool_choice <- decode.then(maybe("tool_choice", choice))
  use parallel <- decode.then(maybe("parallel_tool_calls", decode.bool))
  let effort_name = {
    use name <- decode.then(api.bounded_string(100, False))
    case types.parse_effort(name) {
      Ok(effort) -> decode.success(effort)
      Error(Nil) -> decode.failure(types.Medium, "reasoning effort")
    }
  }
  use effort <- decode.then(maybe("reasoning_effort", effort_name))
  use nested_effort <- decode.optional_field("reasoning", None, {
    use _ <- decode.then(decode.dict(decode.string, decode.dynamic))
    maybe("effort", effort_name)
  })
  use format <- decode.optional_field("response_format", None, format)
  decode.success(types.Options(
    temperature,
    top_p,
    stop,
    tool_choice,
    parallel,
    option.or(effort, nested_effort),
    None,
    None,
    format,
    True,
    True,
    None,
    0,
    types.GeneralRequest,
    None,
  ))
}

fn tool_choice_decoder() -> decode.Decoder(types.ToolChoice) {
  decode.one_of(
    decode.string
      |> decode.then(fn(choice) {
        case choice {
          "auto" -> decode.success(types.AutoTool)
          "none" -> decode.success(types.NoTool)
          "required" -> decode.success(types.AnyTool)
          other -> decode.failure(types.AutoTool, "tool choice, got " <> other)
        }
      }),
    [
      api.object(["type", "function"], {
        use _ <- decode.field("type", literal("function"))
        decode.field(
          "function",
          api.object(
            ["name"],
            decode.field("name", api.bounded_string(256, True), decode.success),
          ),
          decode.success,
        )
      })
      |> decode.map(types.NamedTool),
    ],
  )
}

fn message_decoder() -> decode.Decoder(Message) {
  let part = part_decoder()
  let content =
    decode.one_of(decode.string |> decode.map(fn(text) { [Text(text)] }), [
      decode.list(part),
      decode.optional(decode.string) |> decode.map(fn(_) { [] }),
    ])
  let call =
    api.object(["id", "type", "function"], {
      use id <- decode.field("id", api.bounded_string(270_000, True))
      use _ <- decode.field("type", literal("function"))
      use fields <- decode.field(
        "function",
        api.object(["name", "arguments"], {
          use name <- decode.field("name", api.bounded_string(256, True))
          use arguments <- decode.field("arguments", decode.string)
          decode.success(#(name, arguments))
        }),
      )
      decode.success(types.ToolCall(id, fields.0, fields.1))
    })
  api.object(
    [
      "role",
      "content",
      "name",
      "tool_call_id",
      "tool_calls",
      "reasoning_content",
      "reasoning",
      "refusal",
    ],
    {
      use role <- decode.field(
        "role",
        enum_string(["system", "developer", "user", "assistant", "tool"]),
      )
      use parts <- decode.optional_field("content", [], content)
      use _ <- decode.optional_field("name", "", api.bounded_string(256, False))
      use calls <- decode.optional_field("tool_calls", [], decode.list(call))
      use call_id <- decode.optional_field(
        "tool_call_id",
        "",
        api.bounded_string(270_000, True),
      )
      use thinking <- decode.optional_field(
        "reasoning_content",
        None,
        decode.optional(decode.string),
      )
      use reasoning <- decode.optional_field(
        "reasoning",
        None,
        decode.optional(decode.string),
      )
      use _ <- decode.optional_field(
        "refusal",
        None,
        decode.optional(decode.string),
      )
      let message =
        Message(
          role,
          parts,
          calls,
          call_id,
          option.unwrap(option.or(thinking, reasoning), ""),
        )
      validate_message(message)
    },
  )
}

fn part_decoder() -> decode.Decoder(Part) {
  api.object(["type", "text", "image_url", "input_audio"], {
    use kind <- decode.field("type", decode.string)
    case kind {
      "text" ->
        api.object(
          ["type", "text"],
          decode.at(["text"], decode.string) |> decode.map(Text),
        )
      "image_url" -> {
        api.object(
          ["type", "image_url"],
          decode.field(
            "image_url",
            api.object(["url", "detail"], {
              use url <- decode.field("url", decode.string)
              use _ <- decode.optional_field(
                "detail",
                "auto",
                enum_string(["auto", "low", "high"]),
              )
              decode.success(ImageUrl(url))
            }),
            decode.success,
          ),
        )
      }
      "input_audio" ->
        api.object(
          ["type", "input_audio"],
          decode.field(
            "input_audio",
            api.object(["data", "format"], {
              use data <- decode.field("data", decode.string)
              use format <- decode.field("format", audio_format())
              decode.success(InputAudio(format, data))
            }),
            decode.success,
          ),
        )
      other ->
        decode.failure(
          Text(""),
          "text, image_url or input_audio part, got " <> other,
        )
    }
  })
}

fn validate_message(message: Message) -> decode.Decoder(Message) {
  let Message(role:, parts:, calls:, call_id:, ..) = message
  let has_media =
    list.any(parts, fn(part) {
      case part {
        ImageUrl(_) | InputAudio(..) -> True
        Text(_) -> False
      }
    })
  case
    list.length(calls) <= 200
    && { !has_media || role == "user" }
    && { calls == [] || role == "assistant" }
    && { role != "tool" || call_id != "" }
  {
    True -> decode.success(message)
    False -> decode.failure(message, "message fields appropriate for role")
  }
}

fn literal(expected: String) -> decode.Decoder(String) {
  enum_string([expected])
}

fn token_limit() -> decode.Decoder(Int) {
  use value <- decode.then(decode.int)
  case value > 0 && value <= 9_007_199_254_740_991 {
    True -> decode.success(value)
    False -> decode.failure(value, "positive token limit")
  }
}

fn enum_string(values: List(String)) -> decode.Decoder(String) {
  use value <- decode.then(decode.string)
  case list.contains(values, value) {
    True -> decode.success(value)
    False -> decode.failure(value, "supported value")
  }
}

fn validate_options(options: types.Options) -> Result(Nil, String) {
  let valid_temperature = case options.temperature {
    None -> True
    Some(value) -> value >=. 0.0 && value <=. 2.0
  }
  let valid_top_p = case options.top_p {
    None -> True
    Some(value) -> value >=. 0.0 && value <=. 1.0
  }
  case valid_temperature && valid_top_p && list.length(options.stop) <= 4 {
    True -> Ok(Nil)
    False -> Error("invalid sampling options")
  }
}

/// Leading system and developer messages are the instructions. A later one
/// stays where the client put it, as a note the model reads in order.
fn inputs(
  messages: List(Message),
) -> Result(#(Option(String), List(Read), String), String) {
  let #(leading, rest) =
    list.split_while(messages, fn(message) { system(message.role) })
  let instructions = case list.map(leading, fn(m) { text(m.parts) }) {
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
        #("user", read) -> seed(read)
        _ -> Error(Nil)
      }
    })
    |> result.unwrap("")
  #(instructions, list.map(groups, fn(group) { group.1 }), seed)
}

fn system(role: String) -> Bool {
  role == "system" || role == "developer"
}

fn input(message: Message) -> Result(Read, String) {
  let Message(role, parts, calls, call_id, thinking) = message
  case role {
    "user" -> user(parts) |> result.map(portable)
    "system" | "developer" -> Ok(system_note(text(parts)))
    "tool" ->
      Ok(portable([types.ToolOutput(original(call_id), text(parts), [])]))
    "assistant" -> assistant_read(text(parts), thinking, calls)
    other -> Error("unsupported message role " <> other)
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
        ImageUrl(url) -> Ok(data_image(url))
        InputAudio(format, data) -> Ok(audio_clip(format, data))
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
  format: AudioFormat,
  data: String,
) -> Result(types.Image, String) {
  let #(name, mime) = case format {
    Wav -> #("wav", "audio/wav")
    Mp3 -> #("mp3", "audio/mpeg")
  }
  clip_of(name, mime, data)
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

fn audio_format() -> decode.Decoder(AudioFormat) {
  use name <- decode.then(enum_string(["wav", "mp3"]))
  case name {
    "wav" -> decode.success(Wav)
    _ -> decode.success(Mp3)
  }
}

/// OpenAI writes empty assistant content as JSON null, not "".
fn content_json(content: String) -> Json {
  case content {
    "" -> json.null()
    _ -> json.string(content)
  }
}

fn assistant(
  content: String,
  thinking: String,
  calls: List(types.ToolCall),
) -> Result(types.Input, String) {
  replay.message(content_json(content), thinking, None, calls)
  |> types.replay_from_json(types.ChatCompletions, _)
  |> result.map(types.Replay)
  |> result.replace_error("invalid assistant tool calls")
}

fn text(parts: List(Part)) -> String {
  parts
  |> list.filter_map(fn(part) {
    case part {
      Text(text) -> Ok(text)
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
    [
      #("role", json.string("assistant")),
      #("content", content_json(content)),
    ]
    |> when(thinking != "", #("reasoning_content", json.string(thinking)))
    |> when(turn.tool_calls != [], #(
      "tool_calls",
      json.array(turn.tool_calls, call_json(None, _)),
    ))
    |> list.append(refusal(turn.finish))
  envelope(reply, "chat.completion", [
    #(
      "choices",
      json.preprocessed_array([
        json.object([
          #("index", json.int(0)),
          #("message", json.object(message)),
          #("finish_reason", json.string(finish(turn.finish))),
        ]),
      ]),
    ),
    #("usage", json.nullable(turn.usage, usage)),
  ])
}

/// The chunk announcing the assistant's turn.
pub fn opening(reply: Reply) -> Json {
  chunk(
    reply,
    [#("role", json.string("assistant")), #("content", json.string(""))],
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
      Some(chunk(reply, [#("content", json.string(text))], None)),
    )
    types.ThinkingDelta(text) -> #(
      calls,
      Some(chunk(reply, [#("reasoning_content", json.string(text))], None)),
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
                call_json(Some(index), types.ToolCall(id, name, "")),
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
          Some(tool_calls(reply, [arguments_json(index, text)])),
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
            call_json(Some(calls.count), types.ToolCall(..call, id: id)),
            ..fragments
          ])
        }
      }
    })
  let fragments = case fragments {
    [] -> []
    fragments -> [tool_calls(reply, list.reverse(fragments))]
  }
  let usage = case include_usage {
    False -> []
    True -> [
      envelope(reply, "chat.completion.chunk", [
        #("choices", json.preprocessed_array([])),
        #("usage", json.nullable(turn.usage, usage)),
      ]),
    ]
  }
  #(
    calls,
    list.flatten([
      fragments,
      case refusal(turn.finish) {
        [] -> []
        refusal -> [chunk(reply, refusal, None)]
      },
      [chunk(reply, [], Some(finish(turn.finish)))],
      usage,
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

fn remainder(sent: Sent, call: types.ToolCall) -> List(Json) {
  case unsent(sent.id, string.concat(list.reverse(sent.arguments)), call) {
    Some(rest) -> [arguments_json(sent.index, rest)]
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

fn tool_calls(reply: Reply, fragments: List(Json)) -> Json {
  chunk(reply, [#("tool_calls", json.preprocessed_array(fragments))], None)
}

fn arguments_json(index: Int, text: String) -> Json {
  json.object([
    #("index", json.int(index)),
    #("function", json.object([#("arguments", json.string(text))])),
  ])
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
  json.object([
    #(
      "error",
      json.object([
        #("message", json.string(api.scalar_prefix(message, 4096))),
        #("type", json.string("albedo_proxy_error")),
        #("code", json.null()),
        #("param", json.null()),
      ]),
    ),
  ])
}

fn envelope(
  reply: Reply,
  object: String,
  fields: List(#(String, Json)),
) -> Json {
  json.object([
    #("id", json.string(reply.id)),
    #("object", json.string(object)),
    #("created", json.int(reply.created)),
    #("model", json.string(reply.model)),
    ..fields
  ])
}

fn chunk(
  reply: Reply,
  delta: List(#(String, Json)),
  finish: Option(String),
) -> Json {
  envelope(reply, "chat.completion.chunk", [
    #(
      "choices",
      json.preprocessed_array([
        json.object([
          #("index", json.int(0)),
          #("delta", json.object(delta)),
          #("finish_reason", json.nullable(finish, json.string)),
        ]),
      ]),
    ),
  ])
}

fn call_json(index: Option(Int), call: types.ToolCall) -> Json {
  case index {
    Some(index) ->
      json.object([#("index", json.int(index)), ..replay.tool_call_fields(call)])
    None -> replay.tool_call(call)
  }
}

fn finish(finish: types.Finish) -> String {
  case finish {
    types.Complete | types.OtherFinish(_) -> "stop"
    types.ToolCalls -> "tool_calls"
    types.LengthLimit -> "length"
    types.ContentFiltered(..) -> "content_filter"
  }
}

/// The `refusal` field of a blocked reply, when its provider said why.
fn refusal(finish: types.Finish) -> List(#(String, Json)) {
  case blocked_text(finish) {
    Some(text) -> [#("refusal", json.string(text))]
    None -> []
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

fn usage(usage: types.Usage) -> Json {
  let types.Usage(
    input_tokens: input,
    output_tokens: output,
    cached_input_tokens: cached,
    reasoning_tokens: reasoning,
    ..,
  ) = usage
  let fields = [
    #("prompt_tokens", json.int(input)),
    #("completion_tokens", json.int(output)),
    #("total_tokens", json.int(input + output)),
  ]
  let fields = case cached {
    None -> fields
    Some(value) -> [
      #(
        "prompt_tokens_details",
        json.object([#("cached_tokens", json.int(value))]),
      ),
      ..fields
    ]
  }
  json.object(case reasoning {
    None -> fields
    Some(value) -> [
      #(
        "completion_tokens_details",
        json.object([#("reasoning_tokens", json.int(value))]),
      ),
      ..fields
    ]
  })
}

fn when(
  fields: List(#(String, Json)),
  condition: Bool,
  field: #(String, Json),
) -> List(#(String, Json)) {
  use <- bool.guard(when: !condition, return: fields)
  list.append(fields, [field])
}

pub fn id(seed: Int) -> String {
  "chatcmpl-" <> int.to_base36(seed)
}
