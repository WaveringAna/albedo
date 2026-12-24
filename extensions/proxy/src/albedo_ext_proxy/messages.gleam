//// Anthropic Messages as seen from the client side of the proxy: requests
//// become the same conversation Chat Completions reads (`chat`), and turns
//// and stream events become Messages objects and server-sent events.
////
//// An image block may name a file uploaded through the proxy. Parsing keeps
//// those ids apart (`files`); the caller resolves each to a held picture
//// before the request becomes a completion, so an id the proxy never issued
//// is refused before anything is sent upstream.

import albedo_bytes/ids
import albedo_env/log
import albedo_ext_proxy/chat
import albedo_model as types
import albedo_sdk/http_api as api
import albedo_sdk/image
import albedo_sdk/message_content as events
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

/// A Messages request as read, before its file ids are resolved.
pub opaque type Request {
  Request(
    requested: String,
    system: Option(String),
    messages: List(Message),
    tools: List(types.Tool),
    stream: Bool,
    limit: Option(Int),
    options: types.Options,
  )
}

type Message {
  User(blocks: List(UserBlock))
  Assistant(text: String, thinking: String, calls: List(types.ToolCall))
}

type UserBlock {
  Text(String)
  Picture(Picture)
  Result(call_id: String, text: String, pictures: List(Picture))
}

/// An image block's source: inline data, or a file uploaded to the proxy.
type Picture {
  Inline(types.Image)
  File(id: String)
}

const request_fields = [
  "model", "messages", "system", "max_tokens", "tools", "tool_choice", "stream",
  "temperature", "top_p", "top_k", "stop_sequences", "thinking", "output_config",
  "metadata", "service_tier",
]

/// The request in `raw`, or why it is not one the proxy takes.
pub fn parse(raw: Dynamic) -> Result(Request, String) {
  case decode.run(raw, request_decoder()) {
    Ok(request) -> validate(request)
    Error(errors) ->
      Error(
        "invalid request fields: "
        <> string.join(
          list.map(errors, fn(error) {
            string.join(error.path, ".") <> " (" <> error.expected <> ")"
          }),
          ", ",
        ),
      )
  }
}

/// The profile the request goes to: the model id up to its first slash.
pub fn profile(request: Request) -> String {
  route(request).0
}

/// The requested model id split into its profile and model, which is empty
/// when the id names only a profile.
fn route(request: Request) -> #(String, String) {
  string.split_once(request.requested, "/")
  |> result.unwrap(#(request.requested, ""))
}

/// The ids of the uploaded files the request names, each once.
pub fn files(request: Request) -> List(String) {
  list.flat_map(request.messages, fn(message) {
    case message {
      User(blocks) -> list.flat_map(blocks, block_files)
      Assistant(..) -> []
    }
  })
  |> list.unique
}

fn block_files(block: UserBlock) -> List(String) {
  case block {
    Text(_) -> []
    Picture(picture) -> picture_file(picture)
    Result(pictures:, ..) -> list.flat_map(pictures, picture_file)
  }
}

fn picture_file(picture: Picture) -> List(String) {
  case picture {
    File(id) -> [id]
    Inline(_) -> []
  }
}

/// The request as the proxy's completion, with each file id it names
/// resolved by `held`.
pub fn completion(
  request: Request,
  held: Dict(String, types.Image),
) -> Result(chat.Completion, String) {
  let #(profile, model) = route(request)
  use history <- result.try(list.try_map(request.messages, read(_, held)))
  let seed = list.find_map(history, chat.seed) |> result.unwrap("")
  Ok(chat.Completion(
    request.requested,
    profile,
    model,
    types.Request(
      model,
      request.system,
      [],
      request.tools,
      request.limit,
      request.options,
    ),
    history,
    request.stream,
    True,
    profile <> "\n" <> seed,
  ))
}

fn read(
  message: Message,
  held: Dict(String, types.Image),
) -> Result(chat.Read, String) {
  case message {
    Assistant(text, thinking, calls) ->
      chat.assistant_read(text, thinking, calls)
    User(blocks) -> {
      let picture = fn(picture) {
        case picture {
          Inline(image) -> Ok(image)
          File(id) ->
            dict.get(held, id)
            |> result.replace_error("unknown file_id " <> id)
        }
      }
      use outputs <- result.try(
        list.try_map(
          list.filter_map(blocks, fn(block) {
            case block {
              Result(call_id, text, pictures) -> Ok(#(call_id, text, pictures))
              _ -> Error(Nil)
            }
          }),
          fn(output) {
            let #(call_id, text, pictures) = output
            list.try_map(pictures, picture)
            |> result.map(chat.tool_output(call_id, text, _))
          },
        ),
      )
      use images <- result.map(list.try_map(
        list.filter_map(blocks, fn(block) {
          case block {
            Picture(found) -> Ok(found)
            _ -> Error(Nil)
          }
        }),
        picture,
      ))
      let text =
        list.filter_map(blocks, fn(block) {
          case block {
            Text(text) -> Ok(text)
            _ -> Error(Nil)
          }
        })
        |> string.join("\n")
      let said = case text, images {
        "", [] -> []
        text, [] -> [types.User(text)]
        text, images -> [types.UserImage(text, images)]
      }
      chat.portable(list.append(outputs, said))
    }
  }
}

fn validate(request: Request) -> Result(Request, String) {
  let options = request.options
  let within = fn(value, high) {
    case value {
      None -> True
      Some(value) -> value >=. 0.0 && value <=. high
    }
  }
  case
    list.length(request.tools) <= 200
    && within(options.temperature, 1.0)
    && within(options.top_p, 1.0)
    && list.length(options.stop) <= 4
  {
    True -> Ok(request)
    False -> Error("invalid tool count or sampling options")
  }
}

fn request_decoder() -> decode.Decoder(Request) {
  use fields <- decode.then(decode.dict(decode.string, decode.dynamic))
  case
    dict.keys(fields)
    |> list.filter(fn(name) { !list.contains(request_fields, name) })
  {
    [] -> Nil
    unknown ->
      log.debug("proxy ignored Messages fields: " <> string.join(unknown, ", "))
  }
  use requested <- decode.field("model", api.bounded_string(577, True))
  use messages <- decode.field("messages", decode.list(message_decoder()))
  use system <- decode.optional_field("system", None, system_decoder())
  use limit <- decode.optional_field(
    "max_tokens",
    None,
    token_limit() |> decode.map(Some),
  )
  use tools <- decode.optional_field("tools", [], decode.list(tool_decoder()))
  use stream <- decode.optional_field("stream", False, decode.bool)
  use options <- decode.then(options_decoder())
  decode.success(Request(
    requested,
    system,
    messages,
    tools,
    stream,
    limit,
    options,
  ))
}

fn system_decoder() -> decode.Decoder(Option(String)) {
  let block =
    api.object(["type", "text", "cache_control", "citations"], {
      use _ <- decode.field("type", literal("text"))
      decode.field("text", decode.string, decode.success)
    })
  decode.one_of(decode.string, [
    decode.list(block) |> decode.map(string.join(_, "\n\n")),
  ])
  |> decode.map(fn(text) {
    case text {
      "" -> None
      text -> Some(text)
    }
  })
}

fn tool_decoder() -> decode.Decoder(types.Tool) {
  api.object(
    [
      "type", "name", "description", "input_schema", "cache_control", "strict",
      "eager_input_streaming",
    ],
    {
      use _ <- decode.optional_field("type", "custom", literal("custom"))
      use name <- decode.field("name", api.bounded_string(256, True))
      use description <- decode.optional_field("description", "", decode.string)
      use schema <- decode.field(
        "input_schema",
        decode.dynamic |> decode.map(types.encode_value),
      )
      use strict <- decode.optional_field("strict", False, decode.bool)
      decode.success(types.Tool(name, description, schema, strict))
    },
  )
}

fn options_decoder() -> decode.Decoder(types.Options) {
  let number =
    decode.one_of(decode.float, [decode.int |> decode.map(int.to_float)])
  let maybe = fn(name, decoder) {
    decode.optional_field(
      name,
      None,
      decoder |> decode.map(Some),
      decode.success,
    )
  }
  use temperature <- decode.then(maybe("temperature", number))
  use top_p <- decode.then(maybe("top_p", number))
  use stop <- decode.optional_field(
    "stop_sequences",
    [],
    decode.list(decode.string),
  )
  use choice <- decode.optional_field(
    "tool_choice",
    #(None, None),
    tool_choice_decoder(),
  )
  use effort <- decode.optional_field(
    "output_config",
    None,
    decode.optional_field("effort", None, effort_decoder(), decode.success),
  )
  let #(tool_choice, parallel) = choice
  decode.success(
    types.Options(
      ..types.defaults,
      temperature:,
      top_p:,
      stop:,
      tool_choice:,
      parallel_tool_calls: parallel,
      effort:,
    ),
  )
}

fn effort_decoder() -> decode.Decoder(Option(types.Effort)) {
  use name <- decode.then(api.bounded_string(100, False))
  case types.parse_effort(name) {
    Ok(effort) -> decode.success(Some(effort))
    Error(Nil) -> decode.failure(None, "reasoning effort")
  }
}

/// The choice, and `Some(False)` when the client disables parallel calls.
fn tool_choice_decoder() -> decode.Decoder(
  #(Option(types.ToolChoice), Option(Bool)),
) {
  api.object(["type", "name", "disable_parallel_tool_use"], {
    use kind <- decode.field(
      "type",
      enum_string(["auto", "any", "tool", "none"]),
    )
    use name <- decode.optional_field(
      "name",
      "",
      api.bounded_string(256, False),
    )
    use serial <- decode.optional_field(
      "disable_parallel_tool_use",
      False,
      decode.bool,
    )
    let parallel = case serial {
      True -> Some(False)
      False -> None
    }
    case kind, name {
      "auto", _ -> decode.success(#(Some(types.AutoTool), parallel))
      "any", _ -> decode.success(#(Some(types.AnyTool), parallel))
      "none", _ -> decode.success(#(Some(types.NoTool), parallel))
      _, "" -> decode.failure(#(None, None), "tool choice with a name")
      _, name -> decode.success(#(Some(types.NamedTool(name)), parallel))
    }
  })
}

fn message_decoder() -> decode.Decoder(Message) {
  api.object(["role", "content"], {
    use role <- decode.field("role", enum_string(["user", "assistant"]))
    case role {
      "user" ->
        decode.field("content", content(user_block_decoder(), Text), fn(blocks) {
          decode.success(User(blocks))
        })
      _ ->
        decode.field(
          "content",
          content(assistant_block_decoder(), Said),
          fn(blocks) { decode.success(assistant(blocks)) },
        )
    }
  })
}

/// Message content: a string is one text block.
fn content(
  block: decode.Decoder(a),
  text: fn(String) -> a,
) -> decode.Decoder(List(a)) {
  decode.one_of(decode.string |> decode.map(fn(value) { [text(value)] }), [
    decode.list(block),
  ])
}

/// What an assistant message carries back: its text, thinking and calls.
type AssistantBlock {
  Said(String)
  Thought(String)
  Called(types.ToolCall)
  /// Redacted thinking, which a carried turn replays natively and a
  /// portable one drops.
  Hidden
}

fn assistant(blocks: List(AssistantBlock)) -> Message {
  let text = fn(pick) { list.filter_map(blocks, pick) |> string.join("\n") }
  Assistant(
    text(fn(block) {
      case block {
        Said(text) -> Ok(text)
        _ -> Error(Nil)
      }
    }),
    text(fn(block) {
      case block {
        Thought(text) -> Ok(text)
        _ -> Error(Nil)
      }
    }),
    list.filter_map(blocks, fn(block) {
      case block {
        Called(call) -> Ok(call)
        _ -> Error(Nil)
      }
    }),
  )
}

fn assistant_block_decoder() -> decode.Decoder(AssistantBlock) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "text" ->
      api.object(["type", "text", "citations", "cache_control"], {
        decode.field("text", decode.string, fn(text) {
          decode.success(Said(text))
        })
      })
    "thinking" ->
      api.object(["type", "thinking", "signature", "cache_control"], {
        decode.field("thinking", decode.string, fn(text) {
          decode.success(Thought(text))
        })
      })
    "redacted_thinking" -> api.object(["type", "data"], decode.success(Hidden))
    "tool_use" ->
      api.object(["type", "id", "name", "input", "cache_control", "caller"], {
        use id <- decode.field("id", api.bounded_string(270_000, True))
        use name <- decode.field("name", api.bounded_string(256, True))
        use input <- decode.field("input", decode.dynamic)
        decode.success(
          Called(types.ToolCall(
            id,
            name,
            json.to_string(types.encode_value(input)),
          )),
        )
      })
    other ->
      decode.failure(Hidden, "text, thinking or tool_use block, got " <> other)
  }
}

fn user_block_decoder() -> decode.Decoder(UserBlock) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "text" ->
      api.object(["type", "text", "citations", "cache_control"], {
        decode.field("text", decode.string, fn(text) {
          decode.success(Text(text))
        })
      })
    "image" ->
      api.object(["type", "source", "cache_control"], {
        decode.field("source", picture_decoder(), fn(picture) {
          decode.success(Picture(picture))
        })
      })
    "tool_result" ->
      api.object(
        ["type", "tool_use_id", "content", "is_error", "cache_control"],
        {
          use call_id <- decode.field(
            "tool_use_id",
            api.bounded_string(270_000, True),
          )
          use parts <- decode.optional_field(
            "content",
            [],
            content(result_part_decoder(), Text),
          )
          use failed <- decode.optional_field("is_error", False, decode.bool)
          let text =
            list.filter_map(parts, fn(part) {
              case part {
                Text(text) -> Ok(text)
                _ -> Error(Nil)
              }
            })
            |> string.join("\n")
          let pictures =
            list.filter_map(parts, fn(part) {
              case part {
                Picture(picture) -> Ok(picture)
                _ -> Error(Nil)
              }
            })
          let text = case failed {
            True -> "[tool error] " <> text
            False -> text
          }
          decode.success(Result(call_id, text, pictures))
        },
      )
    "document" ->
      decode.failure(
        Text(""),
        "text, image or tool_result block: the proxy carries no documents",
      )
    other ->
      decode.failure(
        Text(""),
        "text, image or tool_result block, got " <> other,
      )
  }
}

/// A tool result holds text and images only.
fn result_part_decoder() -> decode.Decoder(UserBlock) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "text" | "image" -> user_block_decoder()
    other -> decode.failure(Text(""), "text or image, got " <> other)
  }
}

/// Inline base64 or an uploaded file. The proxy never fetches a url.
fn picture_decoder() -> decode.Decoder(Picture) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "base64" ->
      api.object(["type", "media_type", "data"], {
        use media_type <- decode.field("media_type", decode.string)
        use data <- decode.field("data", decode.string)
        case image.from_base64(data) {
          Ok(image) ->
            case types.image_meta(image).0 == media_type {
              True -> decode.success(Inline(image))
              False -> decode.failure(File(""), "image data of its media_type")
            }
          Error(reason) -> decode.failure(File(""), reason)
        }
      })
    "file" ->
      api.object(["type", "file_id"], {
        decode.field("file_id", api.bounded_string(256, True), fn(id) {
          decode.success(File(id))
        })
      })
    _ -> decode.failure(File(""), "base64 or file image source")
  }
}

fn literal(expected: String) -> decode.Decoder(String) {
  enum_string([expected])
}

fn enum_string(values: List(String)) -> decode.Decoder(String) {
  use value <- decode.then(decode.string)
  case list.contains(values, value) {
    True -> decode.success(value)
    False -> decode.failure(value, "supported value")
  }
}

fn token_limit() -> decode.Decoder(Int) {
  use value <- decode.then(decode.int)
  case value > 0 && value <= 9_007_199_254_740_991 {
    True -> decode.success(value)
    False -> decode.failure(value, "positive token limit")
  }
}

// ---- responses -----------------------------------------------------------

/// A fresh message id.
pub fn id() -> String {
  "msg_" <> int.to_base36(ids.unique_int())
}

/// The whole message a nonstreaming request answers with.
pub fn message(reply: chat.Reply, turn: types.Turn) -> Json {
  let thinking = string.concat(list.map(turn.output, events.thinking_text))
  let text = string.concat(list.map(turn.output, events.output_text))
  let blocks =
    list.flatten([
      case thinking {
        "" -> []
        thinking -> [thinking_block(thinking)]
      },
      case text {
        "" -> []
        text -> [text_block(text)]
      },
      list.map(turn.tool_calls, fn(call) { tool_block(call, call.arguments) }),
    ])
  json.object([
    #("id", json.string(reply.id)),
    #("type", json.string("message")),
    #("role", json.string("assistant")),
    #("model", json.string(reply.model)),
    #("content", json.preprocessed_array(blocks)),
    #("stop_reason", json.string(stop_reason(turn.finish))),
    #("stop_sequence", json.null()),
    #("stop_details", stop_details(turn.finish)),
    #("usage", usage(turn.usage)),
  ])
}

fn thinking_block(text: String) -> Json {
  json.object([
    #("type", json.string("thinking")),
    #("thinking", json.string(text)),
    #("signature", json.string("")),
  ])
}

fn text_block(text: String) -> Json {
  json.object([#("type", json.string("text")), #("text", json.string(text))])
}

/// A tool_use block with `arguments` as its input, or an empty input when
/// they are not a JSON object.
fn tool_block(call: types.ToolCall, arguments: String) -> Json {
  json.object([
    #("type", json.string("tool_use")),
    #("id", json.string(call.id)),
    #("name", json.string(call.name)),
    #("input", input(arguments)),
  ])
}

fn input(arguments: String) -> Json {
  case json.parse(arguments, decode.dict(decode.string, decode.dynamic)) {
    Ok(_) ->
      json.parse(arguments, decode.dynamic)
      |> result.map(types.encode_value)
      |> result.unwrap(json.object([]))
    Error(_) -> json.object([])
  }
}

fn stop_reason(finish: types.Finish) -> String {
  case finish {
    types.Complete | types.OtherFinish(_) -> "end_turn"
    types.ToolCalls -> "tool_use"
    types.LengthLimit -> "max_tokens"
    types.ContentFiltered(..) -> "refusal"
  }
}

/// Why a filter blocked the reply; null for every other stop reason.
fn stop_details(finish: types.Finish) -> Json {
  case finish {
    types.ContentFiltered(category, explanation) ->
      json.object([
        #("type", json.string("refusal")),
        #("category", json.nullable(category, json.string)),
        #("explanation", json.nullable(explanation, json.string)),
      ])
    _ -> json.null()
  }
}

/// Anthropic counts cache reads and writes apart from `input_tokens`;
/// albedo's input count includes them.
fn usage(usage: Option(types.Usage)) -> Json {
  let types.Usage(
    input_tokens: input,
    output_tokens: output,
    cached_input_tokens: cached,
    cache_creation_tokens: created,
    ..,
  ) = option.unwrap(usage, empty_usage)
  let cached = option.unwrap(cached, 0)
  let created = option.unwrap(created, 0)
  json.object([
    #("input_tokens", json.int(int.max(0, input - cached - created))),
    #("output_tokens", json.int(output)),
    #("cache_read_input_tokens", json.int(cached)),
    #("cache_creation_input_tokens", json.int(created)),
  ])
}

const empty_usage = types.Usage(0, 0, None, None, None, None, None)

/// An error body in Anthropic's shape, typed by its HTTP status.
pub fn error(status: Int, message: String) -> Json {
  let kind = case status {
    401 -> "authentication_error"
    403 -> "permission_error"
    404 -> "not_found_error"
    413 -> "request_too_large"
    429 -> "rate_limit_error"
    529 -> "overloaded_error"
    status if status >= 500 -> "api_error"
    _ -> "invalid_request_error"
  }
  json.object([
    #("type", json.string("error")),
    #(
      "error",
      json.object([
        #("type", json.string(kind)),
        #("message", json.string(api.scalar_prefix(message, 4096))),
      ]),
    ),
  ])
}

// ---- streaming -------------------------------------------------------------

/// One server-sent event: its name and data.
pub type Event {
  Event(name: String, data: Json)
}

/// What a streamed reply has sent: whether it opened, the next block index,
/// the open text or thinking block, and its tool_use blocks by the provider's
/// output index. Tool blocks stay open until the turn settles, so a call's
/// arguments can still be completed then. `metered` is the usage the upstream
/// has reported so far and `served` the model it said is answering, both of
/// which `message_start` carries.
pub opaque type Stream {
  Stream(
    token: String,
    started: Bool,
    metered: Option(types.Usage),
    served: Option(String),
    next: Int,
    open: Open,
    calls: Dict(Int, Call),
  )
}

type Open {
  Closed
  OpenText(index: Int)
  OpenThinking(index: Int)
}

/// A tool_use block: its index, its id as sent, and the argument text
/// streamed for it so far, newest first.
type Call {
  Call(index: Int, id: String, arguments: List(String))
}

/// Nothing sent yet; the first call will carry `token`.
pub fn stream(token: String) -> Stream {
  Stream(token, False, None, None, 0, Closed, dict.new())
}

/// Whether any call went out, so its id names the reply's saved turn.
pub fn carries(stream: Stream) -> Bool {
  dict.size(stream.calls) > 0
}

/// `message_start`, unless it was sent. Clients take the size of their
/// conversation from its usage, so it waits for the upstream to answer.
fn opening(stream: Stream, reply: chat.Reply) -> #(Stream, List(Event)) {
  use <- bool.guard(stream.started, #(stream, []))
  let reply =
    chat.Reply(..reply, model: option.unwrap(stream.served, reply.model))
  #(Stream(..stream, started: True), [message_start(reply, stream.metered)])
}

fn message_start(reply: chat.Reply, metered: Option(types.Usage)) -> Event {
  Event(
    "message_start",
    json.object([
      #("type", json.string("message_start")),
      #(
        "message",
        json.object([
          #("id", json.string(reply.id)),
          #("type", json.string("message")),
          #("role", json.string("assistant")),
          #("model", json.string(reply.model)),
          #("content", json.preprocessed_array([])),
          #("stop_reason", json.null()),
          #("stop_sequence", json.null()),
          #("usage", usage(metered)),
        ]),
      ),
    ]),
  )
}

/// The events one upstream event shows the client.
pub fn delta(
  stream: Stream,
  reply: chat.Reply,
  event: types.Event,
) -> #(Stream, List(Event)) {
  case event {
    types.Metered(usage, _) -> #(Stream(..stream, metered: Some(usage)), [])
    types.Served(Some(model), _) -> #(Stream(..stream, served: Some(model)), [])
    types.Responded(_)
    | types.RefusalHeaders(..)
    | types.Served(None, _)
    | types.Billed(_) -> #(stream, [])
    _ -> {
      let #(stream, opened) = opening(stream, reply)
      let #(stream, events) = blocks(stream, event)
      #(stream, list.append(opened, events))
    }
  }
}

/// The block events for one upstream event of an opened reply.
fn blocks(stream: Stream, event: types.Event) -> #(Stream, List(Event)) {
  case event {
    types.TextDelta(_, _, text) ->
      case stream.open {
        OpenText(index) -> #(stream, [text_delta(index, text)])
        _ -> {
          let #(stream, stopped) = close(stream)
          let index = stream.next
          #(
            Stream(..stream, next: index + 1, open: OpenText(index)),
            [
              stopped,
              [start(index, text_block(""))],
              [text_delta(index, text)],
            ]
              |> list.flatten,
          )
        }
      }
    types.ThinkingDelta(text) ->
      case stream.open {
        OpenThinking(index) -> #(stream, [thinking_delta(index, text)])
        _ -> {
          let #(stream, stopped) = close(stream)
          let index = stream.next
          #(
            Stream(..stream, next: index + 1, open: OpenThinking(index)),
            list.flatten([
              stopped,
              [start(index, thinking_block(""))],
              [thinking_delta(index, text)],
            ]),
          )
        }
      }
    types.CallStarted(output_index, id, name) ->
      case dict.has_key(stream.calls, output_index) {
        True -> #(stream, [])
        False -> {
          let #(stream, stopped) = close(stream)
          let index = stream.next
          let id = sent_id(stream, id)
          #(
            Stream(
              ..stream,
              next: index + 1,
              calls: dict.insert(
                stream.calls,
                output_index,
                Call(index, id, []),
              ),
            ),
            list.append(stopped, [
              start(index, tool_block(types.ToolCall(id, name, ""), "{}")),
            ]),
          )
        }
      }
    types.ArgumentsDelta(output_index, _, text) ->
      case dict.get(stream.calls, output_index) {
        Ok(Call(index, id, arguments)) if text != "" -> #(
          Stream(
            ..stream,
            calls: dict.insert(
              stream.calls,
              output_index,
              Call(index, id, [text, ..arguments]),
            ),
          ),
          [arguments_delta(index, text)],
        )
        _ -> #(stream, [])
      }
    types.Started(_)
    | types.Responded(_)
    | types.RefusalHeaders(..)
    | types.Metered(..)
    | types.Served(..)
    | types.Billed(_) -> #(stream, [])
  }
}

/// The events that settle a streamed turn: the open block's stop, the rest
/// of each sent call's arguments and its stop, the stop of each sent call the
/// turn did not keep, every call that was never announced whole, then the stop
/// reason and usage. A reply that showed nothing before opens here.
pub fn closing(
  stream: Stream,
  reply: chat.Reply,
  turn: types.Turn,
) -> #(Stream, List(Event)) {
  let metered = option.or(stream.metered, turn.usage)
  let #(stream, opened) = opening(Stream(..stream, metered:), reply)
  let #(stream, stopped) = close(stream)
  let sent =
    list.filter_map(turn.tool_calls, fn(call) {
      list.key_find(turn.call_indices, call.id)
      |> result.try(dict.get(stream.calls, _))
      |> result.map(fn(sent) { #(sent, call) })
    })
  let settled =
    list.flat_map(sent, fn(pair) {
      let #(sent, call) = pair
      let streamed = string.concat(list.reverse(sent.arguments))
      case chat.unsent(sent.id, streamed, call) {
        Some(rest) -> [arguments_delta(sent.index, rest), stop(sent.index)]
        None -> [stop(sent.index)]
      }
    })
  let kept = list.map(sent, fn(pair) { { pair.0 }.index })
  let cut =
    dict.values(stream.calls)
    |> list.map(fn(call) { call.index })
    |> list.filter(fn(index) { !list.contains(kept, index) })
    |> list.sort(int.compare)
    |> list.map(stop)
  let announced = list.map(sent, fn(pair) { { pair.1 }.id })
  let #(stream, whole) =
    turn.tool_calls
    |> list.filter(fn(call) { !list.contains(announced, call.id) })
    |> list.map_fold(stream, fn(stream, call) {
      let index = stream.next
      let id = sent_id(stream, call.id)
      #(
        Stream(
          ..stream,
          next: index + 1,
          calls: dict.insert(stream.calls, -1 - index, Call(index, id, [])),
        ),
        [
          start(index, tool_block(types.ToolCall(..call, id:), "{}")),
          arguments_delta(index, call.arguments),
          stop(index),
        ],
      )
    })
  #(
    stream,
    list.flatten([
      opened,
      stopped,
      settled,
      cut,
      list.flatten(whole),
      [
        Event(
          "message_delta",
          json.object([
            #("type", json.string("message_delta")),
            #(
              "delta",
              json.object([
                #("stop_reason", json.string(stop_reason(turn.finish))),
                #("stop_sequence", json.null()),
                #("stop_details", stop_details(turn.finish)),
              ]),
            ),
            #("usage", usage(turn.usage)),
          ]),
        ),
        Event(
          "message_stop",
          json.object([#("type", json.string("message_stop"))]),
        ),
      ],
    ]),
  )
}

/// The events that end a stream whose upstream failed.
pub fn failed(
  stream: Stream,
  reply: chat.Reply,
  message: String,
) -> List(Event) {
  list.append(opening(stream, reply).1, [Event("error", error(502, message))])
}

/// The first call to go out carries the reply's token.
fn sent_id(stream: Stream, id: String) -> String {
  case dict.size(stream.calls) {
    0 -> chat.carried_id(id, stream.token)
    _ -> id
  }
}

/// Stops the open text or thinking block.
fn close(stream: Stream) -> #(Stream, List(Event)) {
  case stream.open {
    Closed -> #(stream, [])
    OpenText(index) | OpenThinking(index) -> #(Stream(..stream, open: Closed), [
      stop(index),
    ])
  }
}

fn start(index: Int, block: Json) -> Event {
  Event(
    "content_block_start",
    json.object([
      #("type", json.string("content_block_start")),
      #("index", json.int(index)),
      #("content_block", block),
    ]),
  )
}

fn stop(index: Int) -> Event {
  Event(
    "content_block_stop",
    json.object([
      #("type", json.string("content_block_stop")),
      #("index", json.int(index)),
    ]),
  )
}

fn block_delta(index: Int, delta: List(#(String, Json))) -> Event {
  Event(
    "content_block_delta",
    json.object([
      #("type", json.string("content_block_delta")),
      #("index", json.int(index)),
      #("delta", json.object(delta)),
    ]),
  )
}

fn text_delta(index: Int, text: String) -> Event {
  block_delta(index, [
    #("type", json.string("text_delta")),
    #("text", json.string(text)),
  ])
}

fn thinking_delta(index: Int, text: String) -> Event {
  block_delta(index, [
    #("type", json.string("thinking_delta")),
    #("thinking", json.string(text)),
  ])
}

fn arguments_delta(index: Int, text: String) -> Event {
  block_delta(index, [
    #("type", json.string("input_json_delta")),
    #("partial_json", json.string(text)),
  ])
}
