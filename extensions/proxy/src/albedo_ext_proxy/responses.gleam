//// Open Responses (https://www.openresponses.org/specification) as seen
//// from the client side of the proxy. A request becomes the conversation
//// Chat Completions reads (`chat`): the chain its `previous_response_id`
//// names, read back from `chains`, then its new input. Turns and stream
//// events become response objects and semantic events.

import albedo_bytes/digest
import albedo_bytes/ids
import albedo_env/log
import albedo_ext_proxy/chains
import albedo_ext_proxy/chat
import albedo_model as types
import albedo_sdk/http_api as api
import albedo_sdk/message_content as events
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A Responses request as read.
pub opaque type Request {
  Request(
    requested: String,
    instructions: Option(String),
    input: List(Item),
    previous: Option(String),
    store: Bool,
    stream: Bool,
    tools: List(types.Tool),
    limit: Option(Int),
    options: types.Options,
    metadata: Json,
  )
}

/// One input item. Reasoning a client echoes back is dropped: the chain
/// replays a reply's own reasoning to the profile that wrote it.
type Item {
  Said(role: String, parts: List(Part))
  Called(types.ToolCall)
  Answered(call_id: String, text: String, images: List(types.Image))
  Reasoned
}

type Part {
  Text(String)
  Picture(types.Image)
}

const request_fields = [
  "model", "input", "instructions", "previous_response_id", "store", "stream",
  "tools", "tool_choice", "temperature", "top_p", "max_output_tokens",
  "parallel_tool_calls", "reasoning", "text", "metadata", "include",
  "truncation", "service_tier", "safety_identifier", "prompt_cache_key", "user",
  "stream_options", "background", "top_logprobs", "max_tool_calls",
  "presence_penalty", "frequency_penalty",
]

/// The request in `raw`, or why the proxy does not take it.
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

/// The response the request continues, if it names one.
pub fn previous(request: Request) -> Option(String) {
  request.previous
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
    && within(options.temperature, 2.0)
    && within(options.top_p, 1.0)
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
      log.debug(
        "proxy ignored Responses fields: " <> string.join(unknown, ", "),
      )
  }
  use requested <- decode.field("model", api.bounded_string(577, True))
  use input <- decode.optional_field(
    "input",
    [],
    decode.one_of(
      decode.string |> decode.map(fn(text) { [Said("user", [Text(text)])] }),
      [decode.list(item_decoder())],
    ),
  )
  use instructions <- decode.optional_field(
    "instructions",
    None,
    decode.optional(decode.string),
  )
  use previous <- decode.optional_field(
    "previous_response_id",
    None,
    decode.optional(api.bounded_string(256, True)),
  )
  use store <- decode.optional_field("store", True, decode.bool)
  use stream <- decode.optional_field("stream", False, decode.bool)
  use background <- decode.optional_field("background", False, decode.bool)
  use tools <- decode.optional_field("tools", [], decode.list(tool_decoder()))
  use limit <- decode.optional_field(
    "max_output_tokens",
    None,
    decode.optional(token_limit()),
  )
  use metadata <- decode.optional_field(
    "metadata",
    json.object([]),
    decode.dynamic |> decode.map(types.encode_value),
  )
  use options <- decode.then(options_decoder())
  case background {
    True ->
      decode.failure(
        Request(
          requested,
          None,
          [],
          None,
          False,
          False,
          [],
          None,
          options,
          metadata,
        ),
        "background false: the proxy answers in the foreground",
      )
    False ->
      decode.success(Request(
        requested,
        instructions,
        input,
        previous,
        store,
        stream,
        tools,
        limit,
        options,
        metadata,
      ))
  }
}

fn tool_decoder() -> decode.Decoder(types.Tool) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "function" -> {
      use name <- decode.field("name", api.bounded_string(256, True))
      use description <- decode.optional_field(
        "description",
        "",
        decode.optional(decode.string) |> decode.map(option.unwrap(_, "")),
      )
      use parameters <- decode.optional_field(
        "parameters",
        json.object([
          #("type", json.string("object")),
          #("properties", json.object([])),
        ]),
        decode.dynamic |> decode.map(types.encode_value),
      )
      use strict <- decode.optional_field(
        "strict",
        False,
        decode.optional(decode.bool) |> decode.map(option.unwrap(_, False)),
      )
      decode.success(types.Tool(name, description, parameters, strict))
    }
    other ->
      decode.failure(
        types.Tool("", "", json.null(), False),
        "function tool: the proxy runs no hosted tools, got " <> other,
      )
  }
}

fn options_decoder() -> decode.Decoder(types.Options) {
  let number =
    decode.one_of(decode.float, [decode.int |> decode.map(int.to_float)])
  use temperature <- decode.then(maybe("temperature", number))
  use top_p <- decode.then(maybe("top_p", number))
  use tool_choice <- decode.then(maybe("tool_choice", tool_choice_decoder()))
  use parallel <- decode.then(maybe("parallel_tool_calls", decode.bool))
  use effort <- decode.optional_field(
    "reasoning",
    None,
    decode.optional(decode.optional_field(
      "effort",
      None,
      decode.optional(effort_decoder()),
      decode.success,
    ))
      |> decode.map(option.flatten),
  )
  use format <- decode.optional_field(
    "text",
    None,
    decode.optional(decode.optional_field(
      "format",
      None,
      decode.optional(format_decoder()) |> decode.map(option.flatten),
      decode.success,
    ))
      |> decode.map(option.flatten),
  )
  decode.success(
    types.Options(
      ..types.defaults,
      temperature:,
      top_p:,
      tool_choice:,
      parallel_tool_calls: parallel,
      effort:,
      format:,
    ),
  )
}

/// An optional field that may also be null.
fn maybe(
  name: String,
  decoder: decode.Decoder(a),
) -> decode.Decoder(Option(a)) {
  decode.optional_field(name, None, decode.optional(decoder), decode.success)
}

fn effort_decoder() -> decode.Decoder(types.Effort) {
  use name <- decode.then(api.bounded_string(100, False))
  case types.parse_effort(name) {
    Ok(effort) -> decode.success(effort)
    Error(Nil) -> decode.failure(types.Medium, "reasoning effort")
  }
}

/// `None` for plain text.
fn format_decoder() -> decode.Decoder(Option(types.Format)) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "text" -> decode.success(None)
    "json_object" -> decode.success(Some(types.JsonObject))
    "json_schema" -> {
      use name <- decode.field("name", api.bounded_string(256, False))
      use schema <- decode.field(
        "schema",
        decode.dynamic |> decode.map(types.encode_value),
      )
      use strict <- decode.optional_field(
        "strict",
        False,
        decode.optional(decode.bool) |> decode.map(option.unwrap(_, False)),
      )
      decode.success(Some(types.JsonSchema(name, schema, strict)))
    }
    _ -> decode.failure(None, "text, json_object or json_schema format")
  }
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
      {
        use _ <- decode.field("type", literal("function"))
        use name <- decode.field("name", api.bounded_string(256, True))
        decode.success(types.NamedTool(name))
      },
    ],
  )
}

fn item_decoder() -> decode.Decoder(Item) {
  use kind <- decode.optional_field("type", "message", decode.string)
  case kind {
    "message" -> {
      use role <- decode.field(
        "role",
        enum_string(["user", "assistant", "system", "developer"]),
      )
      use parts <- decode.field(
        "content",
        decode.one_of(decode.string |> decode.map(fn(text) { [Text(text)] }), [
          decode.list(part_decoder()),
        ]),
      )
      case role, list.any(parts, is_picture) {
        "user", _ | _, False -> decode.success(Said(role, parts))
        _, True -> decode.failure(Reasoned, "images only in user messages")
      }
    }
    "function_call" -> {
      use call_id <- decode.field("call_id", api.bounded_string(270_000, True))
      use name <- decode.field("name", api.bounded_string(256, True))
      use arguments <- decode.field("arguments", decode.string)
      decode.success(Called(types.ToolCall(call_id, name, arguments)))
    }
    "function_call_output" -> {
      use call_id <- decode.field("call_id", api.bounded_string(270_000, True))
      use parts <- decode.field(
        "output",
        decode.one_of(decode.string |> decode.map(fn(text) { [Text(text)] }), [
          decode.list(part_decoder()),
        ]),
      )
      decode.success(Answered(call_id, text(parts), pictures(parts)))
    }
    "reasoning" -> decode.success(Reasoned)
    other ->
      decode.failure(
        Reasoned,
        "message, function_call, function_call_output or reasoning item, got "
          <> other,
      )
  }
}

fn part_decoder() -> decode.Decoder(Part) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "input_text" | "output_text" | "text" ->
      decode.field("text", decode.string, fn(text) {
        decode.success(Text(text))
      })
    "refusal" ->
      decode.field("refusal", decode.string, fn(text) {
        decode.success(Text(text))
      })
    "input_image" -> {
      use url <- decode.optional_field(
        "image_url",
        None,
        decode.optional(decode.string),
      )
      case url {
        Some(url) ->
          case chat.data_image(url) {
            Ok(image) -> decode.success(Picture(image))
            Error(reason) -> decode.failure(Text(""), reason)
          }
        None ->
          decode.failure(
            Text(""),
            "input_image with a base64 data url in image_url: the Responses route takes no file ids",
          )
      }
    }
    other ->
      decode.failure(
        Text(""),
        "input_text, input_image, output_text or refusal part, got " <> other,
      )
  }
}

fn is_picture(part: Part) -> Bool {
  case part {
    Picture(_) -> True
    Text(_) -> False
  }
}

fn text(parts: List(Part)) -> String {
  list.filter_map(parts, fn(part) {
    case part {
      Text(text) -> Ok(text)
      Picture(_) -> Error(Nil)
    }
  })
  |> string.join("\n")
}

fn pictures(parts: List(Part)) -> List(types.Image) {
  list.filter_map(parts, fn(part) {
    case part {
      Picture(image) -> Ok(image)
      Text(_) -> Error(Nil)
    }
  })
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

// ---- the conversation ------------------------------------------------------

/// A request ready to complete: the completion the proxy sends, what the
/// reply echoes, and what `chains` keeps once the reply ends.
pub type Prepared {
  Prepared(
    completion: chat.Completion,
    asked: Asked,
    kept: chains.Response,
    store: Bool,
  )
}

/// The request as the proxy's completion, continuing `chain` (oldest
/// first, empty when the request names no previous response) under the
/// response id `id`.
pub fn prepare(
  request: Request,
  chain: List(chains.Response),
  id: String,
) -> Result(Prepared, String) {
  let #(profile, model) =
    string.split_once(request.requested, "/")
    |> result.unwrap(#(request.requested, ""))
  let #(system, input, root) = case chain {
    [] -> {
      let #(system, input) = leading_system(request.input)
      #(system, input, id)
    }
    [root, ..] -> #(root.system, request.input, root.id)
  }
  use reads <- result.try(reads(input))
  let instructions =
    [request.instructions, system]
    |> list.filter_map(option.to_result(_, Nil))
    |> list.filter(fn(text) { text != "" })
    |> joined
  let base =
    types.Request(
      model,
      instructions,
      [],
      request.tools,
      request.limit,
      request.options,
    )
  let fingerprint = fingerprint(profile, base)
  let thread =
    thread(request.store, list.last(chain), profile, fingerprint, input)
  let sent =
    types.Request(..base, options: types.Options(..request.options, thread:))
  let history = [chat.restored(chains.history(chain)), ..reads]
  Ok(Prepared(
    chat.Completion(
      request.requested,
      profile,
      model,
      sent,
      history,
      request.stream,
      True,
      profile <> "\n" <> root,
    ),
    Asked(
      request.previous,
      instructions,
      request.tools,
      request.limit,
      request.options,
      request.store,
      request.metadata,
    ),
    chains.Response(
      id,
      request.previous,
      profile,
      case chain {
        [] -> system
        _ -> None
      },
      fingerprint,
      None,
      list.flat_map(reads, chat.inputs_of),
      [],
    ),
    request.store,
  ))
}

/// What `chains` keeps once `turn` answers `prepared`: its output, and the
/// provider's thread only when the provider kept one, whatever the request
/// asked for.
pub fn kept(prepared: Prepared, turn: types.Turn) -> chains.Response {
  chains.Response(..prepared.kept, thread: turn.thread, output: turn.output)
}

/// The leading system and developer messages of a chain's first input,
/// which are its instructions from then on, and the input after them.
/// Anywhere else they are notes where the client put them.
fn leading_system(input: List(Item)) -> #(Option(String), List(Item)) {
  let #(leading, rest) =
    list.split_while(input, fn(item) {
      case item {
        Said("system", _) | Said("developer", _) -> True
        _ -> False
      }
    })
  let texts =
    list.filter_map(leading, fn(item) {
      case item {
        Said(_, parts) -> Ok(text(parts))
        _ -> Error(Nil)
      }
    })
  #(joined(texts), rest)
}

fn joined(texts: List(String)) -> Option(String) {
  case texts {
    [] -> None
    texts -> Some(string.join(texts, "\n\n"))
  }
}

/// What the request asks of the provider's copy of the conversation: to
/// continue the thread the chain's last response left, when it went to the
/// same profile with the same `fingerprint` and the client adds no
/// assistant turn the thread does not hold; else to start one. A response
/// the client does not store keeps no thread.
fn thread(
  store: Bool,
  last: Result(chains.Response, Nil),
  profile: String,
  fingerprint: String,
  input: List(Item),
) -> Option(types.Thread) {
  case store, last {
    False, _ -> None
    True, Ok(chains.Response(thread: Some(previous), ..) as last)
      if last.profile == profile && last.fingerprint == fingerprint
    ->
      case list.any(input, says_assistant) {
        True -> Some(types.StartThread)
        False -> Some(types.ContinueThread(previous))
      }
    True, _ -> Some(types.StartThread)
  }
}

fn says_assistant(item: Item) -> Bool {
  case item {
    Said("assistant", _) | Called(_) -> True
    _ -> False
  }
}

/// What a provider's kept conversation was created with and must not
/// change while it is continued: the route, instructions, tools and the
/// options that shape every turn.
fn fingerprint(profile: String, request: types.Request) -> String {
  let options = request.options
  json.object([
    #("profile", json.string(profile)),
    #("model", json.string(request.model)),
    #("instructions", json.nullable(request.instructions, json.string)),
    #("tools", json.array(request.tools, tool_json)),
    #("tool_choice", json.nullable(options.tool_choice, tool_choice_json)),
    #(
      "effort",
      json.nullable(options.effort, fn(effort) {
        json.string(types.effort_name(effort))
      }),
    ),
    #("format", json.nullable(options.format, format_json)),
  ])
  |> json.to_string
  |> bit_array.from_string
  |> digest.sha256
  |> digest.hex
}

/// The new input as the conversation's messages: an assistant message and
/// the function calls after it are one turn.
fn reads(items: List(Item)) -> Result(List(chat.Read), String) {
  read_items(items, [])
}

fn read_items(
  items: List(Item),
  acc: List(chat.Read),
) -> Result(List(chat.Read), String) {
  case items {
    [] -> Ok(list.reverse(acc))
    [Reasoned, ..rest] -> read_items(rest, acc)
    [Said("user", parts), ..rest] -> {
      let said = case pictures(parts) {
        [] -> types.User(text(parts))
        images -> types.UserImage(text(parts), images)
      }
      read_items(rest, [chat.portable([said]), ..acc])
    }
    [Said("assistant", parts), ..rest] -> {
      let #(calls, rest) = calls(rest, [])
      use read <- result.try(chat.assistant_read(text(parts), "", calls))
      read_items(rest, [read, ..acc])
    }
    [Said(_, parts), ..rest] ->
      read_items(rest, [chat.system_note(text(parts)), ..acc])
    [Called(_), ..] -> {
      let #(calls, rest) = calls(items, [])
      use read <- result.try(chat.assistant_read("", "", calls))
      read_items(rest, [read, ..acc])
    }
    [Answered(call_id, output, images), ..rest] ->
      read_items(rest, [
        chat.portable([chat.tool_output(call_id, output, images)]),
        ..acc
      ])
  }
}

/// The function calls at the head of `items`, and the items after them.
fn calls(
  items: List(Item),
  acc: List(types.ToolCall),
) -> #(List(types.ToolCall), List(Item)) {
  case items {
    [Called(call), ..rest] -> calls(rest, [call, ..acc])
    [Reasoned, ..rest] -> calls(rest, acc)
    rest -> #(list.reverse(acc), rest)
  }
}

// ---- responses -------------------------------------------------------------

/// What a response object repeats of its request.
pub opaque type Asked {
  Asked(
    previous: Option(String),
    instructions: Option(String),
    tools: List(types.Tool),
    limit: Option(Int),
    options: types.Options,
    store: Bool,
    metadata: Json,
  )
}

/// A fresh response id: also the key its chain is kept under, so it is
/// random rather than counted.
pub fn id() -> String {
  "resp_" <> ids.random_hex(16)
}

fn item_id(prefix: String) -> String {
  prefix <> "_" <> int.to_base36(ids.unique_int())
}

/// The whole response a nonstreaming request answers with.
pub fn response(reply: chat.Reply, asked: Asked, turn: types.Turn) -> Json {
  let thinking = string.concat(list.map(turn.output, events.thinking_text))
  let text = string.concat(list.map(turn.output, events.output_text))
  let status = item_status(turn.finish)
  let refusal = case chat.blocked_text(turn.finish) {
    Some(text) -> [refusal_part(text)]
    None -> []
  }
  let output =
    list.flatten([
      case thinking {
        "" -> []
        thinking -> [reasoning_item(item_id("rs"), thinking, status)]
      },
      case list.append(text_parts(text), refusal) {
        [] -> []
        parts -> [message_item(item_id("msg"), parts, status)]
      },
      list.map(turn.tool_calls, fn(call) {
        call_item(item_id("fc"), call, call.arguments, "completed")
      }),
    ])
  resource(reply, asked, Settled(turn), output)
}

/// Where a response object stands.
type Stage {
  Running
  Settled(types.Turn)
  Broke(message: String)
}

fn resource(
  reply: chat.Reply,
  asked: Asked,
  stage: Stage,
  output: List(Json),
) -> Json {
  let options = asked.options
  let #(status, incomplete, usage, error) = case stage {
    Running -> #("in_progress", None, None, None)
    Broke(message) -> #("failed", None, None, Some(message))
    Settled(turn) ->
      case incomplete_reason(turn.finish) {
        Some(reason) -> #("incomplete", Some(reason), turn.usage, None)
        None -> #("completed", None, turn.usage, None)
      }
  }
  let completed_at = case stage {
    Settled(_) -> json.int(reply.created)
    _ -> json.null()
  }
  json.object([
    #("id", json.string(reply.id)),
    #("object", json.string("response")),
    #("created_at", json.int(reply.created)),
    #("completed_at", completed_at),
    #("status", json.string(status)),
    #(
      "incomplete_details",
      json.nullable(incomplete, fn(reason) {
        json.object([#("reason", json.string(reason))])
      }),
    ),
    #("model", json.string(reply.model)),
    #("previous_response_id", json.nullable(asked.previous, json.string)),
    #("instructions", json.nullable(asked.instructions, json.string)),
    #("output", json.preprocessed_array(output)),
    #(
      "error",
      json.nullable(error, fn(message) {
        json.object([
          #("code", json.string("server_error")),
          #("message", json.string(api.scalar_prefix(message, 4096))),
        ])
      }),
    ),
    #("tools", json.array(asked.tools, tool_json)),
    #(
      "tool_choice",
      tool_choice_json(option.unwrap(options.tool_choice, types.AutoTool)),
    ),
    #("truncation", json.string("disabled")),
    #(
      "parallel_tool_calls",
      json.bool(option.unwrap(options.parallel_tool_calls, True)),
    ),
    #(
      "text",
      json.object([
        #(
          "format",
          json.nullable(options.format, format_json)
            |> fn(format) {
              case options.format {
                None -> json.object([#("type", json.string("text"))])
                Some(_) -> format
              }
            },
        ),
      ]),
    ),
    #("top_p", json.float(option.unwrap(options.top_p, 1.0))),
    #("presence_penalty", json.float(0.0)),
    #("frequency_penalty", json.float(0.0)),
    #("top_logprobs", json.int(0)),
    #("temperature", json.float(option.unwrap(options.temperature, 1.0))),
    #(
      "reasoning",
      json.object([
        #(
          "effort",
          json.nullable(options.effort, fn(effort) {
            json.string(types.effort_name(effort))
          }),
        ),
        #("summary", json.null()),
      ]),
    ),
    #("usage", json.nullable(usage, usage_json)),
    #("max_output_tokens", json.nullable(asked.limit, json.int)),
    #("max_tool_calls", json.null()),
    #("store", json.bool(asked.store)),
    #("background", json.bool(False)),
    #("service_tier", json.string("default")),
    #("metadata", asked.metadata),
    #("safety_identifier", json.null()),
    #("prompt_cache_key", json.null()),
  ])
}

/// Why a reply stopped before it finished. The specification leaves `reason`
/// open, so a stop albedo has no name for goes out under its provider's.
fn incomplete_reason(finish: types.Finish) -> Option(String) {
  case finish {
    types.Complete | types.ToolCalls -> None
    types.LengthLimit -> Some("max_output_tokens")
    types.ContentFiltered(..) -> Some("content_filter")
    types.OtherFinish(reason) -> Some(reason)
  }
}

fn item_status(finish: types.Finish) -> String {
  case incomplete_reason(finish) {
    Some(_) -> "incomplete"
    None -> "completed"
  }
}

fn message_item(id: String, parts: List(Json), status: String) -> Json {
  json.object([
    #("type", json.string("message")),
    #("id", json.string(id)),
    #("status", json.string(status)),
    #("role", json.string("assistant")),
    #("content", json.preprocessed_array(parts)),
  ])
}

fn text_parts(text: String) -> List(Json) {
  case text {
    "" -> []
    text -> [output_text(text)]
  }
}

fn refusal_part(text: String) -> Json {
  json.object([
    #("type", json.string("refusal")),
    #("refusal", json.string(text)),
  ])
}

fn output_text(text: String) -> Json {
  json.object([
    #("type", json.string("output_text")),
    #("text", json.string(text)),
    #("annotations", json.preprocessed_array([])),
    #("logprobs", json.preprocessed_array([])),
  ])
}

fn reasoning_item(id: String, text: String, status: String) -> Json {
  json.object([
    #("type", json.string("reasoning")),
    #("id", json.string(id)),
    #("status", json.string(status)),
    #("summary", json.preprocessed_array([])),
    #(
      "content",
      json.preprocessed_array(case text {
        "" -> []
        text -> [reasoning_text(text)]
      }),
    ),
  ])
}

fn reasoning_text(text: String) -> Json {
  json.object([
    #("type", json.string("reasoning_text")),
    #("text", json.string(text)),
  ])
}

fn call_item(
  id: String,
  call: types.ToolCall,
  arguments: String,
  status: String,
) -> Json {
  json.object([
    #("type", json.string("function_call")),
    #("id", json.string(id)),
    #("call_id", json.string(call.id)),
    #("name", json.string(call.name)),
    #("arguments", json.string(arguments)),
    #("status", json.string(status)),
  ])
}

fn tool_json(tool: types.Tool) -> Json {
  json.object([
    #("type", json.string("function")),
    #("name", json.string(tool.name)),
    #("description", json.string(tool.description)),
    #("parameters", tool.parameters),
    #("strict", json.bool(tool.strict)),
  ])
}

fn tool_choice_json(choice: types.ToolChoice) -> Json {
  case choice {
    types.AutoTool -> json.string("auto")
    types.NoTool -> json.string("none")
    types.AnyTool -> json.string("required")
    types.NamedTool(name) ->
      json.object([
        #("type", json.string("function")),
        #("name", json.string(name)),
      ])
  }
}

fn format_json(format: types.Format) -> Json {
  case format {
    types.JsonObject -> json.object([#("type", json.string("json_object"))])
    types.JsonSchema(name, schema, strict) ->
      json.object([
        #("type", json.string("json_schema")),
        #("name", json.string(name)),
        #("schema", schema),
        #("strict", json.bool(strict)),
      ])
  }
}

/// albedo's input count includes cache reads, as Responses' does.
fn usage_json(usage: types.Usage) -> Json {
  let types.Usage(
    input_tokens: input,
    output_tokens: output,
    cached_input_tokens: cached,
    reasoning_tokens: reasoning,
    ..,
  ) = usage
  json.object([
    #("input_tokens", json.int(input)),
    #("output_tokens", json.int(output)),
    #("total_tokens", json.int(input + output)),
    #(
      "input_tokens_details",
      json.object([#("cached_tokens", json.int(option.unwrap(cached, 0)))]),
    ),
    #(
      "output_tokens_details",
      json.object([
        #("reasoning_tokens", json.int(option.unwrap(reasoning, 0))),
      ]),
    ),
  ])
}

/// An error body: Open Responses' error object, which OpenAI's clients
/// read too. `code` and `param` name what the client can act on.
pub fn error(
  status: Int,
  message: String,
  code: Option(#(String, String)),
) -> Json {
  let kind = case status {
    404 -> "not_found"
    429 -> "too_many_requests"
    status if status >= 500 -> "server_error"
    _ -> "invalid_request"
  }
  json.object([
    #(
      "error",
      json.object([
        #("message", json.string(api.scalar_prefix(message, 4096))),
        #("type", json.string(kind)),
        #(
          "code",
          json.nullable(option.map(code, fn(pair) { pair.0 }), json.string),
        ),
        #(
          "param",
          json.nullable(option.map(code, fn(pair) { pair.1 }), json.string),
        ),
      ]),
    ),
  ])
}

/// The error for a `previous_response_id` the proxy cannot continue: the
/// client starts over with the whole conversation.
pub fn previous_missing(missing: chains.Missing) -> #(Int, Json) {
  case missing {
    chains.Unavailable(_) -> #(503, error(503, chains.describe(missing), None))
    chains.NotFound(_) | chains.Damaged(_) -> #(
      400,
      error(
        400,
        chains.describe(missing),
        Some(#("previous_response_not_found", "previous_response_id")),
      ),
    )
  }
}

// ---- streaming -------------------------------------------------------------

/// One server-sent event: its name, which is its `type`, and data.
pub type Event {
  Event(name: String, data: Json)
}

/// What a streamed reply has sent: the next sequence number and output
/// index, the items already closed (newest first, by output index), the open
/// message or reasoning item, and the function calls by the provider's output
/// index. Calls stay open until the turn settles, so their arguments can still
/// be completed then.
pub opaque type Stream {
  Stream(
    asked: Asked,
    sequence: Int,
    next: Int,
    closed: List(#(Int, Json)),
    open: Open,
    calls: Dict(Int, Call),
  )
}

type Open {
  Closed
  Writing(index: Int, id: String, text: List(String))
  Thinking(index: Int, id: String, text: List(String))
}

type Call {
  Call(index: Int, id: String, call: types.ToolCall, arguments: List(String))
}

pub fn stream(asked: Asked) -> Stream {
  Stream(asked, 0, 0, [], Closed, dict.new())
}

/// The events that open the reply.
pub fn opening(stream: Stream, reply: chat.Reply) -> #(Stream, List(Event)) {
  let snapshot = resource(reply, stream.asked, Running, [])
  emit(stream, [
    #("response.created", [#("response", snapshot)]),
    #("response.in_progress", [#("response", snapshot)]),
  ])
}

/// The events one upstream event shows the client.
pub fn delta(stream: Stream, event: types.Event) -> #(Stream, List(Event)) {
  case event {
    types.TextDelta(_, _, text) ->
      case stream.open {
        Writing(index, id, sent) -> {
          let stream =
            Stream(..stream, open: Writing(index, id, [text, ..sent]))
          emit(stream, [
            #("response.output_text.delta", text_delta(index, id, text)),
          ])
        }
        _ -> {
          let #(stream, closed) = close(stream)
          let index = stream.next
          let id = item_id("msg")
          let stream =
            Stream(..stream, next: index + 1, open: Writing(index, id, [text]))
          let #(stream, opened) =
            emit(stream, [
              #("response.output_item.added", [
                #("output_index", json.int(index)),
                #("item", message_item(id, [], "in_progress")),
              ]),
              #("response.content_part.added", [
                #("item_id", json.string(id)),
                #("output_index", json.int(index)),
                #("content_index", json.int(0)),
                #("part", output_text("")),
              ]),
              #("response.output_text.delta", text_delta(index, id, text)),
            ])
          #(stream, list.append(closed, opened))
        }
      }
    types.ThinkingDelta(text) ->
      case stream.open {
        Thinking(index, id, sent) -> {
          let stream =
            Stream(..stream, open: Thinking(index, id, [text, ..sent]))
          emit(stream, [
            #("response.reasoning.delta", text_delta(index, id, text)),
          ])
        }
        _ -> {
          let #(stream, closed) = close(stream)
          let index = stream.next
          let id = item_id("rs")
          let stream =
            Stream(..stream, next: index + 1, open: Thinking(index, id, [text]))
          let #(stream, opened) =
            emit(stream, [
              #("response.output_item.added", [
                #("output_index", json.int(index)),
                #("item", reasoning_item(id, "", "in_progress")),
              ]),
              #("response.content_part.added", [
                #("item_id", json.string(id)),
                #("output_index", json.int(index)),
                #("content_index", json.int(0)),
                #("part", reasoning_text("")),
              ]),
              #("response.reasoning.delta", text_delta(index, id, text)),
            ])
          #(stream, list.append(closed, opened))
        }
      }
    types.CallStarted(output_index, call_id, name) ->
      case dict.has_key(stream.calls, output_index) {
        True -> #(stream, [])
        False -> {
          let #(stream, closed) = close(stream)
          let #(stream, added) =
            add_call(stream, output_index, types.ToolCall(call_id, name, ""))
          #(stream, list.append(closed, added))
        }
      }
    types.ArgumentsDelta(output_index, _, text) ->
      case dict.get(stream.calls, output_index) {
        Ok(Call(index, id, call, sent)) if text != "" -> {
          let stream =
            Stream(
              ..stream,
              calls: dict.insert(
                stream.calls,
                output_index,
                Call(index, id, call, [text, ..sent]),
              ),
            )
          emit(stream, [
            #("response.function_call_arguments.delta", [
              #("item_id", json.string(id)),
              #("output_index", json.int(index)),
              #("delta", json.string(text)),
            ]),
          ])
        }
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

fn add_call(
  stream: Stream,
  key: Int,
  call: types.ToolCall,
) -> #(Stream, List(Event)) {
  let index = stream.next
  let id = item_id("fc")
  let stream =
    Stream(
      ..stream,
      next: index + 1,
      calls: dict.insert(stream.calls, key, Call(index, id, call, [])),
    )
  emit(stream, [
    #("response.output_item.added", [
      #("output_index", json.int(index)),
      #("item", call_item(id, call, "", "in_progress")),
    ]),
  ])
}

/// The events that settle a streamed turn: the open item's end, the rest of
/// each sent call's arguments and its end, every call that was never
/// announced whole, then the terminal event with the whole response.
pub fn closing(
  stream: Stream,
  reply: chat.Reply,
  turn: types.Turn,
) -> #(Stream, List(Event)) {
  let #(stream, closed) = case chat.blocked_text(turn.finish) {
    Some(text) -> close_blocked(stream, text)
    None -> close(stream)
  }
  let announced =
    list.filter_map(turn.tool_calls, fn(call) {
      list.key_find(turn.call_indices, call.id)
      |> result.try(fn(key) {
        dict.get(stream.calls, key)
        |> result.map(fn(sent) { #(key, call, sent) })
      })
    })
  let keys = list.map(announced, fn(found) { found.0 })
  let #(stream, whole) =
    turn.tool_calls
    |> list.filter(fn(call) {
      !list.any(announced, fn(found) { { found.1 }.id == call.id })
    })
    |> list.index_fold(#(stream, []), fn(acc, call, position) {
      let #(stream, events) = acc
      // Calls the provider never announced take keys no announced one has.
      let key = -1 - position
      let #(stream, added) = add_call(stream, key, call)
      #(stream, list.append(events, added))
    })
  let unannounced = dict.keys(stream.calls) |> list.filter(fn(key) { key < 0 })
  let settled_keys =
    list.append(keys, list.sort(unannounced, fn(a, b) { int.compare(b, a) }))
  let #(stream, settled) =
    list.fold(settled_keys, #(stream, []), fn(acc, key) {
      let #(stream, events) = acc
      case dict.get(stream.calls, key) {
        Error(Nil) -> acc
        Ok(Call(index, id, sent_call, sent)) -> {
          let call =
            list.find(turn.tool_calls, fn(call) { call.id == sent_call.id })
            |> result.unwrap(sent_call)
          let streamed = string.concat(list.reverse(sent))
          let rest = case streamed {
            "" -> Some(call.arguments)
            _ -> chat.unsent(id, streamed, call)
          }
          let arguments = streamed <> option.unwrap(rest, "")
          let item = call_item(id, call, arguments, "completed")
          let deltas = case rest {
            Some(rest) if rest != "" -> [
              #("response.function_call_arguments.delta", [
                #("item_id", json.string(id)),
                #("output_index", json.int(index)),
                #("delta", json.string(rest)),
              ]),
            ]
            _ -> []
          }
          let #(stream, sent_events) =
            emit(
              Stream(..stream, closed: [#(index, item), ..stream.closed]),
              list.append(deltas, [
                #("response.function_call_arguments.done", [
                  #("item_id", json.string(id)),
                  #("output_index", json.int(index)),
                  #("arguments", json.string(arguments)),
                ]),
                item_done(index, item),
              ]),
            )
          #(stream, list.append(events, sent_events))
        }
      }
    })
  let output =
    stream.closed
    |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
    |> list.map(fn(pair) { pair.1 })
  let snapshot = resource(reply, stream.asked, Settled(turn), output)
  let terminal = case item_status(turn.finish) {
    "incomplete" -> "response.incomplete"
    _ -> "response.completed"
  }
  let #(stream, ended) = emit(stream, [#(terminal, [#("response", snapshot)])])
  #(stream, list.flatten([closed, whole, settled, ended]))
}

/// The events that end a stream that failed: an error with `code` when one
/// names the cause, then the failed response.
pub fn failed(
  stream: Stream,
  reply: chat.Reply,
  code: Option(String),
  message: String,
) -> List(Event) {
  let snapshot = resource(reply, stream.asked, Broke(message), [])
  emit(stream, [
    #("error", [
      #(
        "error",
        json.object([
          #("type", json.string("server_error")),
          #("code", json.nullable(code, json.string)),
          #("message", json.string(api.scalar_prefix(message, 4096))),
          #("param", json.null()),
        ]),
      ),
    ]),
    #("response.failed", [#("response", snapshot)]),
  ]).1
}

/// Ends the open message or reasoning item.
fn close(stream: Stream) -> #(Stream, List(Event)) {
  case stream.open {
    Closed -> #(stream, [])
    Writing(index, id, sent) -> {
      let text = string.concat(list.reverse(sent))
      let item = message_item(id, text_parts(text), "completed")
      let stream =
        Stream(..stream, open: Closed, closed: [#(index, item), ..stream.closed])
      emit(
        stream,
        list.append(text_done(index, id, text), [item_done(index, item)]),
      )
    }
    Thinking(index, id, sent) -> {
      let text = string.concat(list.reverse(sent))
      let item = reasoning_item(id, text, "completed")
      let stream =
        Stream(..stream, open: Closed, closed: [#(index, item), ..stream.closed])
      emit(stream, [
        #("response.reasoning.done", [
          #("item_id", json.string(id)),
          #("output_index", json.int(index)),
          #("content_index", json.int(0)),
          #("text", json.string(text)),
        ]),
        #("response.content_part.done", [
          #("item_id", json.string(id)),
          #("output_index", json.int(index)),
          #("content_index", json.int(0)),
          #("part", reasoning_text(text)),
        ]),
        item_done(index, item),
      ])
    }
  }
}

/// Ends the open item of a reply a filter blocked, with `explanation` as the
/// last part of its message.
fn close_blocked(
  stream: Stream,
  explanation: String,
) -> #(Stream, List(Event)) {
  let #(stream, closed, index, id, said) = case stream.open {
    Writing(index, id, sent) -> #(
      stream,
      [],
      index,
      id,
      string.concat(list.reverse(sent)),
    )
    _ -> {
      let #(stream, closed) = close(stream)
      let index = stream.next
      let id = item_id("msg")
      let #(stream, added) =
        emit(Stream(..stream, next: index + 1), [
          #("response.output_item.added", [
            #("output_index", json.int(index)),
            #("item", message_item(id, [], "in_progress")),
          ]),
        ])
      #(stream, list.append(closed, added), index, id, "")
    }
  }
  let #(position, ended) = case said {
    "" -> #(0, [])
    said -> #(1, text_done(index, id, said))
  }
  let at = [
    #("item_id", json.string(id)),
    #("output_index", json.int(index)),
    #("content_index", json.int(position)),
  ]
  let part = refusal_part(explanation)
  let item =
    message_item(id, list.append(text_parts(said), [part]), "incomplete")
  let #(stream, events) =
    emit(
      Stream(..stream, open: Closed, closed: [#(index, item), ..stream.closed]),
      list.append(ended, [
        #("response.content_part.added", [#("part", refusal_part("")), ..at]),
        #("response.refusal.delta", [#("delta", json.string(explanation)), ..at]),
        #("response.refusal.done", [
          #("refusal", json.string(explanation)),
          ..at
        ]),
        #("response.content_part.done", [#("part", part), ..at]),
        item_done(index, item),
      ]),
    )
  #(stream, list.append(closed, events))
}

fn text_done(
  index: Int,
  id: String,
  text: String,
) -> List(#(String, List(#(String, Json)))) {
  [
    #("response.output_text.done", [
      #("item_id", json.string(id)),
      #("output_index", json.int(index)),
      #("content_index", json.int(0)),
      #("text", json.string(text)),
      #("logprobs", json.preprocessed_array([])),
    ]),
    #("response.content_part.done", [
      #("item_id", json.string(id)),
      #("output_index", json.int(index)),
      #("content_index", json.int(0)),
      #("part", output_text(text)),
    ]),
  ]
}

fn item_done(index: Int, item: Json) -> #(String, List(#(String, Json))) {
  #("response.output_item.done", [
    #("output_index", json.int(index)),
    #("item", item),
  ])
}

fn text_delta(index: Int, id: String, text: String) -> List(#(String, Json)) {
  [
    #("item_id", json.string(id)),
    #("output_index", json.int(index)),
    #("content_index", json.int(0)),
    #("delta", json.string(text)),
  ]
}

/// The events named, each with its type and the next sequence number.
fn emit(
  stream: Stream,
  events: List(#(String, List(#(String, Json)))),
) -> #(Stream, List(Event)) {
  list.map_fold(events, stream, fn(stream, event) {
    let #(name, fields) = event
    #(
      Stream(..stream, sequence: stream.sequence + 1),
      Event(
        name,
        json.object([
          #("type", json.string(name)),
          #("sequence_number", json.int(stream.sequence)),
          ..fields
        ]),
      ),
    )
  })
}
