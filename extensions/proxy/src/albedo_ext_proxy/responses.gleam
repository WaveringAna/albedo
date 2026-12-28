//// Open Responses (https://www.openresponses.org/specification) as seen
//// from the client side of the proxy. A request becomes the conversation
//// Chat Completions reads (`chat`): the chain its `previous_response_id`
//// names, read back from `chains`, then its new input. Turns and stream
//// events become response objects and semantic events.

import albedo_bytes/digest
import albedo_bytes/ids
import albedo_ext_proxy/chains
import albedo_ext_proxy/chat
import albedo_ext_proxy/request
import albedo_ext_proxy/response_input
import albedo_model as types
import albedo_sdk/http_api as api
import albedo_sdk/message_content as events
import albedo_wire/proxy.{
  ProxyOutputStatusCompleted as Completed,
  ProxyOutputStatusInProgress as InProgress,
  ProxyOutputStatusIncomplete as Incomplete,
} as wire
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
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
    input: List(response_input.Item),
    stream: Bool,
    asked: Asked,
  )
}

/// The request in `raw`, or why the proxy does not take it.
pub fn parse(raw: Dynamic) -> Result(Request, String) {
  use req <- result.try(request.responses(raw))
  let previous = option.flatten(req.previous_response_id)
  let limit = option.flatten(req.max_output_tokens)
  use _ <- result.try(request.nonblank("model", req.model))
  use _ <- result.try(request.token_limit(raw, "max_output_tokens", limit))
  use _ <- result.try(case previous {
    None -> Ok(Nil)
    Some(id) -> request.nonblank("previous_response_id", id)
  })
  use input <- result.try(response_input.items(req.input))
  request.log_unknown(
    "Responses",
    dict.drop(req.extra_properties, [
      "include", "truncation", "service_tier", "safety_identifier",
      "prompt_cache_key", "user", "stream_options", "top_logprobs",
      "max_tool_calls", "presence_penalty", "frequency_penalty",
    ]),
  )
  use tools <- result.try(request.indexed(
    option.unwrap(req.tools, []),
    "tools",
    tool,
  ))
  use options <- result.try(options(req))
  use <- bool.guard(
    req.background == Some(True),
    Error(request.invalid(
      "",
      "background false: the proxy answers in the foreground",
    )),
  )
  let metadata =
    req.metadata
    |> option.map(types.encode_value)
    |> option.unwrap(json.object([]))
  let asked =
    Asked(
      previous,
      option.flatten(req.instructions),
      tools,
      limit,
      options,
      option.unwrap(req.store, True),
      metadata,
    )
  Ok(Request(req.model, input, option.unwrap(req.stream, False), asked))
}

/// The responses whose output the request and the `chain` it continues send
/// back, for `prepare`'s `outputs`.
pub fn echoes(request: Request, chain: List(chains.Response)) -> List(String) {
  response_input.echoes(request.input, chain)
}

/// The response the request continues, if it names one.
pub fn previous(request: Request) -> Option(String) {
  request.asked.previous
}

fn tool(tool: wire.ProxyInputTool, path: String) -> Result(types.Tool, String) {
  use _ <- result.try(request.nonblank(path <> ".name", tool.name))
  Ok(request.tool(
    tool.name,
    option.flatten(tool.description),
    tool.parameters,
    option.flatten(tool.strict),
  ))
}

fn options(req: wire.ProxyResponsesRequest) -> Result(types.Options, String) {
  use choice <- result.try(tool_choice(option.flatten(req.tool_choice)))
  use effort <- result.try(request.effort(
    req.reasoning
      |> option.flatten
      |> option.then(fn(reasoning) { option.flatten(reasoning.effort) }),
    "reasoning.effort (reasoning effort)",
  ))
  let format =
    req.text
    |> option.flatten
    |> option.then(fn(text) { option.flatten(text.format) })
  Ok(
    types.Options(
      ..types.defaults,
      temperature: option.flatten(req.temperature),
      top_p: option.flatten(req.top_p),
      tool_choice: choice,
      parallel_tool_calls: option.flatten(req.parallel_tool_calls),
      effort:,
      format: option.then(format, read_format),
    ),
  )
}

fn read_format(format: wire.ProxyInputFormat) -> Option(types.Format) {
  case format {
    wire.ProxyInputFormatText(..) -> None
    wire.ProxyInputFormatJsonObject(..) -> Some(types.JsonObject)
    wire.ProxyInputFormatJsonSchema(name:, schema:, strict:, ..) ->
      Some(types.JsonSchema(
        name,
        types.encode_value(schema),
        option.unwrap(option.flatten(strict), False),
      ))
  }
}

fn tool_choice(
  choice: Option(wire.ProxyInputToolChoice),
) -> Result(Option(types.ToolChoice), String) {
  case choice {
    None -> Ok(None)
    Some(wire.ProxyInputToolChoiceString(value)) ->
      Ok(
        Some(case value {
          wire.ProxyInputToolChoiceStringValueAuto -> types.AutoTool
          wire.ProxyInputToolChoiceStringValueNone -> types.NoTool
          wire.ProxyInputToolChoiceStringValueRequired -> types.AnyTool
        }),
      )
    Some(wire.ProxyInputToolChoiceFunction(name:, ..)) ->
      case string.trim(name) {
        "" -> Error(request.invalid("tool_choice", "String"))
        _ -> Ok(Some(types.NamedTool(name)))
      }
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
/// response id `id`. `outputs` holds the replies the client and the chain
/// sent back (`echoes`).
pub fn prepare(
  request: Request,
  chain: List(chains.Response),
  outputs: chains.Outputs,
  id: String,
) -> Result(Prepared, String) {
  let asked = request.asked
  let #(profile, model) = request.route(request.requested)
  let #(system, input, root) = case chain {
    [] -> {
      let #(system, input) = response_input.leading_system(request.input)
      #(system, input, id)
    }
    [root, ..] -> #(root.system, request.input, root.id)
  }
  use reads <- result.try(response_input.reads(input))
  let instructions =
    [asked.instructions, system]
    |> list.filter_map(option.to_result(_, Nil))
    |> list.filter(fn(text) { text != "" })
    |> response_input.joined
  let base =
    types.Request(
      model,
      instructions,
      [],
      asked.tools,
      asked.limit,
      asked.options,
    )
  let fingerprint = fingerprint(profile, base)
  let sent =
    types.for_conversation(base, asked.store, fn() {
      previous_thread(list.last(chain), profile, fingerprint, input)
    })
  let history = [
    chat.restored(chains.history(chain, outputs)),
    ..list.map(reads, response_input.replayed(_, outputs))
  ]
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
    Asked(..asked, instructions:),
    chains.Response(
      id,
      asked.previous,
      profile,
      case chain {
        [] -> system
        _ -> None
      },
      fingerprint,
      None,
      list.flat_map(reads, response_input.added),
      [],
    ),
    asked.store,
  ))
}

/// What `chains` keeps once `turn` answers `prepared`: its output, and the
/// provider's thread only when the provider kept one, whatever the request
/// asked for.
pub fn kept(prepared: Prepared, turn: types.Turn) -> chains.Response {
  chains.Response(..prepared.kept, thread: turn.thread, output: turn.output)
}

/// Continue only on the same profile with the same fingerprint, and only
/// when the client adds no assistant turn the thread does not hold.
fn previous_thread(
  last: Result(chains.Response, Nil),
  profile: String,
  fingerprint: String,
  input: List(response_input.Item),
) -> Option(String) {
  case last {
    Ok(chains.Response(thread: Some(previous), ..) as last)
      if last.profile == profile && last.fingerprint == fingerprint
    ->
      case list.any(input, response_input.says_assistant) {
        True -> None
        False -> Some(previous)
      }
    _ -> None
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
    #(
      "tools",
      json.array(request.tools, fn(tool) {
        wire.encode_proxy_response_tools_item(wire_tool(tool))
      }),
    ),
    #(
      "tool_choice",
      json.nullable(
        option.map(options.tool_choice, wire_choice),
        wire.encode_proxy_response_tool_choice,
      ),
    ),
    #(
      "effort",
      json.nullable(options.effort, fn(effort) {
        json.string(types.effort_name(effort))
      }),
    ),
    #(
      "format",
      json.nullable(
        option.map(options.format, wire_format),
        wire.encode_proxy_response_text_format,
      ),
    ),
  ])
  |> json.to_string
  |> bit_array.from_string
  |> digest.sha256
  |> digest.hex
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
    Some(text) -> [wire.ProxyMessagePartRefusal(text)]
    None -> []
  }
  let output =
    list.flatten([
      case thinking, carried(reply, asked) {
        "", None -> []
        thinking, carried -> [
          reasoning_item(item_id("rs"), thinking, status, carried),
        ]
      },
      case list.append(text_parts(text), refusal) {
        [] -> []
        parts -> [message_item(item_id("msg"), parts, status)]
      },
      list.map(turn.tool_calls, fn(call) {
        call_item(item_id("fc"), call, call.arguments, Completed)
      }),
    ])
  resource(reply, asked, Settled(turn), output)
}

/// What a reply's reasoning carries for the client to send back: its own
/// response id, when that is stored. A client that starts a chain over from
/// its copy of the history then still replays the reply's native output, with
/// the signed or encrypted reasoning no portable form holds.
fn carried(reply: chat.Reply, asked: Asked) -> Option(String) {
  use <- bool.guard(!asked.store, None)
  Some(reply.id)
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
    Running -> #(wire.ProxyResponseStatusInProgress, None, None, None)
    Broke(message) -> #(
      wire.ProxyResponseStatusFailed,
      None,
      None,
      Some(wire.ProxyResponseError(
        "server_error",
        api.scalar_prefix(message, 4096),
      )),
    )
    Settled(turn) ->
      case incomplete_reason(turn.finish) {
        Some(reason) -> #(
          wire.ProxyResponseStatusIncomplete,
          Some(wire.ProxyResponseIncompleteDetails(reason)),
          turn.usage,
          None,
        )
        None -> #(wire.ProxyResponseStatusCompleted, None, turn.usage, None)
      }
  }
  let completed_at = case stage {
    Settled(_) -> Some(reply.created)
    _ -> None
  }
  let format = case options.format {
    None -> wire.ProxyResponseTextFormatText
    Some(format) -> wire_format(format)
  }
  // Clients expect a full snapshot, including explicit nulls for fields that
  // do not yet have a value, even when the schema allows their omission.
  wire.encode_proxy_response(wire.ProxyResponse(
    id: reply.id,
    created_at: reply.created,
    completed_at: Some(completed_at),
    status:,
    incomplete_details: Some(incomplete),
    model: reply.model,
    previous_response_id: asked.previous,
    instructions: Some(asked.instructions),
    output:,
    error: Some(error),
    tools: Some(list.map(asked.tools, wire_tool)),
    tool_choice: Some(
      wire_choice(option.unwrap(options.tool_choice, types.AutoTool)),
    ),
    truncation: Some("disabled"),
    parallel_tool_calls: Some(option.unwrap(options.parallel_tool_calls, True)),
    text: Some(wire.ProxyResponseText(format)),
    top_p: Some(option.unwrap(options.top_p, 1.0)),
    presence_penalty: Some(0.0),
    frequency_penalty: Some(0.0),
    top_logprobs: Some(0),
    temperature: Some(option.unwrap(options.temperature, 1.0)),
    reasoning: Some(wire.ProxyResponseReasoning(
      effort: option.map(options.effort, types.effort_name),
      summary: None,
    )),
    usage: Some(option.map(usage, wire_usage)),
    max_output_tokens: Some(asked.limit),
    max_tool_calls: Some(None),
    store: asked.store,
    background: Some(False),
    service_tier: Some("default"),
    metadata: Some(asked.metadata),
    safety_identifier: Some(None),
    prompt_cache_key: Some(None),
    extra_properties: dict.new(),
  ))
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

fn item_status(finish: types.Finish) -> wire.ProxyOutputStatus {
  case incomplete_reason(finish) {
    Some(_) -> Incomplete
    None -> Completed
  }
}

fn message_item(
  id: String,
  parts: List(wire.ProxyMessagePart),
  status: wire.ProxyOutputStatus,
) -> Json {
  wire.encode_proxy_output_item(wire.ProxyOutputItemMessage(id, status, parts))
}

fn text_parts(text: String) -> List(wire.ProxyMessagePart) {
  case text {
    "" -> []
    text -> [wire.ProxyMessagePartOutputText(text, [], [])]
  }
}

fn output_text(text: String) -> wire.ProxyOutputPart {
  wire.ProxyOutputPartProxyMessagePart(
    wire.ProxyMessagePartOutputText(text, [], []),
  )
}

fn reasoning_item(
  id: String,
  text: String,
  status: wire.ProxyOutputStatus,
  carried: Option(String),
) -> Json {
  let content = case text {
    "" -> []
    text -> [wire.ProxyReasoningPart(text)]
  }
  wire.encode_proxy_output_item(wire.ProxyOutputItemReasoning(
    id,
    status,
    [],
    content,
    carried,
  ))
}

fn reasoning_text(text: String) -> wire.ProxyOutputPart {
  wire.ProxyOutputPartProxyReasoningPart(wire.ProxyReasoningPart(text))
}

fn call_item(
  id: String,
  call: types.ToolCall,
  arguments: String,
  status: wire.ProxyOutputStatus,
) -> Json {
  wire.encode_proxy_output_item(wire.ProxyOutputItemFunctionCall(
    id,
    call.id,
    call.name,
    arguments,
    status,
  ))
}

fn wire_tool(tool: types.Tool) -> wire.ProxyResponseToolsItem {
  wire.ProxyResponseToolsItem(
    name: tool.name,
    description: tool.description,
    parameters: tool.parameters,
    strict: tool.strict,
  )
}

fn wire_choice(choice: types.ToolChoice) -> wire.ProxyResponseToolChoice {
  case choice {
    types.AutoTool ->
      wire.ProxyResponseToolChoiceString(
        wire.ProxyResponseToolChoiceStringValueAuto,
      )
    types.NoTool ->
      wire.ProxyResponseToolChoiceString(
        wire.ProxyResponseToolChoiceStringValueNone,
      )
    types.AnyTool ->
      wire.ProxyResponseToolChoiceString(
        wire.ProxyResponseToolChoiceStringValueRequired,
      )
    types.NamedTool(name) -> wire.ProxyResponseToolChoiceFunction(name)
  }
}

fn wire_format(format: types.Format) -> wire.ProxyResponseTextFormat {
  case format {
    types.JsonObject -> wire.ProxyResponseTextFormatJsonObject
    types.JsonSchema(name, schema, strict) ->
      wire.ProxyResponseTextFormatJsonSchema(name, schema, strict)
  }
}

/// albedo's input count includes cache reads, as Responses' does.
fn wire_usage(usage: types.Usage) -> wire.ProxyResponseUsage {
  wire.ProxyResponseUsage(
    input_tokens: Some(usage.input_tokens),
    output_tokens: Some(usage.output_tokens),
    total_tokens: Some(usage.input_tokens + usage.output_tokens),
    input_tokens_details: Some(wire.ProxyResponseUsageInputTokensDetails(
      cached_tokens: Some(option.unwrap(usage.cached_input_tokens, 0)),
      extra_properties: dict.new(),
    )),
    output_tokens_details: Some(wire.ProxyResponseUsageOutputTokensDetails(
      reasoning_tokens: Some(option.unwrap(usage.reasoning_tokens, 0)),
      extra_properties: dict.new(),
    )),
    extra_properties: dict.new(),
  )
}

/// An error body: Open Responses' error object, which OpenAI's clients
/// read too. `code` and `param` name what the client can act on.
pub fn error(
  status: Int,
  message: String,
  code: Option(#(String, String)),
) -> Json {
  let kind = case status {
    404 -> wire.ProxyResponsesErrorErrorTypeNotFound
    429 -> wire.ProxyResponsesErrorErrorTypeTooManyRequests
    status if status >= 500 -> wire.ProxyResponsesErrorErrorTypeServerError
    _ -> wire.ProxyResponsesErrorErrorTypeInvalidRequest
  }
  wire.encode_proxy_responses_error(
    wire.ProxyResponsesError(error: wire.ProxyResponsesErrorError(
      message: api.scalar_prefix(message, 4096),
      type_: kind,
      code: option.map(code, fn(pair) { pair.0 }),
      param: option.map(code, fn(pair) { pair.1 }),
    )),
  )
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

pub type Event =
  wire.ProxyEvent

// Assign the sequence only after the event order is settled.
type Pending =
  fn(Int) -> wire.ProxyEvent

/// What a streamed reply has sent: the next sequence number and output
/// index, the items already closed (newest first, by output index), the open
/// message or reasoning item, and the function calls by the provider's output
/// index. Calls stay open until the turn settles, so their arguments can still
/// be completed then. `carried` goes out on the first reasoning item to end,
/// and is None from then on.
pub opaque type Stream {
  Stream(
    asked: Asked,
    carried: Option(String),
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
  Stream(asked, None, 0, 0, [], Closed, dict.new())
}

/// The events that open the reply.
pub fn opening(stream: Stream, reply: chat.Reply) -> #(Stream, List(Event)) {
  let snapshot = resource(reply, stream.asked, Running, [])
  let stream = Stream(..stream, carried: carried(reply, stream.asked))
  emit(stream, [
    wire.ProxyEventResponseCreated(_, snapshot),
    wire.ProxyEventResponseInProgress(_, snapshot),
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
            wire.ProxyEventResponseOutputTextDelta(_, id, index, 0, text),
          ])
        }
        _ -> {
          let #(stream, closed) = close(stream)
          let #(stream, carrier) = carry(stream)
          let index = stream.next
          let id = item_id("msg")
          let stream =
            Stream(..stream, next: index + 1, open: Writing(index, id, [text]))
          let #(stream, opened) =
            emit(stream, [
              wire.ProxyEventResponseOutputItemAdded(
                _,
                index,
                message_item(id, [], InProgress),
              ),
              wire.ProxyEventResponseContentPartAdded(
                _,
                id,
                index,
                0,
                output_text(""),
              ),
              wire.ProxyEventResponseOutputTextDelta(_, id, index, 0, text),
            ])
          #(stream, list.flatten([closed, carrier, opened]))
        }
      }
    types.ThinkingDelta(text) ->
      case stream.open {
        Thinking(index, id, sent) -> {
          let stream =
            Stream(..stream, open: Thinking(index, id, [text, ..sent]))
          emit(stream, [
            wire.ProxyEventResponseReasoningDelta(_, id, index, 0, text),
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
              wire.ProxyEventResponseOutputItemAdded(
                _,
                index,
                reasoning_item(id, "", InProgress, None),
              ),
              wire.ProxyEventResponseContentPartAdded(
                _,
                id,
                index,
                0,
                reasoning_text(""),
              ),
              wire.ProxyEventResponseReasoningDelta(_, id, index, 0, text),
            ])
          #(stream, list.append(closed, opened))
        }
      }
    types.CallStarted(output_index, call_id, name) ->
      case dict.has_key(stream.calls, output_index) {
        True -> #(stream, [])
        False -> {
          let #(stream, closed) = close(stream)
          let #(stream, carrier) = carry(stream)
          let #(stream, added) =
            add_call(stream, output_index, types.ToolCall(call_id, name, ""))
          #(stream, list.flatten([closed, carrier, added]))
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
            wire.ProxyEventResponseFunctionCallArgumentsDelta(
              _,
              id,
              index,
              text,
            ),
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
    wire.ProxyEventResponseOutputItemAdded(
      _,
      index,
      call_item(id, call, "", InProgress),
    ),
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
  // An open item already followed or carries it.
  let #(stream, carrier) = case stream.open {
    Closed -> carry(stream)
    Writing(..) | Thinking(..) -> #(stream, [])
  }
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
          let item = call_item(id, call, arguments, Completed)
          let deltas = case rest {
            Some(rest) if rest != "" -> [
              wire.ProxyEventResponseFunctionCallArgumentsDelta(
                _,
                id,
                index,
                rest,
              ),
            ]
            _ -> []
          }
          let #(stream, sent_events) =
            emit(
              Stream(..stream, closed: [#(index, item), ..stream.closed]),
              list.append(deltas, [
                wire.ProxyEventResponseFunctionCallArgumentsDone(
                  _,
                  id,
                  index,
                  arguments,
                ),
                wire.ProxyEventResponseOutputItemDone(_, index, item),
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
  let terminal = case incomplete_reason(turn.finish) {
    Some(_) -> wire.ProxyEventResponseIncomplete(_, snapshot)
    None -> wire.ProxyEventResponseCompleted(_, snapshot)
  }
  let #(stream, ended) = emit(stream, [terminal])
  #(stream, list.flatten([carrier, closed, whole, settled, ended]))
}

/// An empty reasoning item that carries the response id, ahead of what a reply
/// says when the provider showed no reasoning before it.
fn carry(stream: Stream) -> #(Stream, List(Event)) {
  use <- bool.guard(stream.carried == None, #(stream, []))
  let index = stream.next
  let id = item_id("rs")
  let item = reasoning_item(id, "", Completed, stream.carried)
  let stream =
    Stream(..stream, carried: None, next: index + 1, closed: [
      #(index, item),
      ..stream.closed
    ])
  emit(stream, [
    wire.ProxyEventResponseOutputItemAdded(
      _,
      index,
      reasoning_item(id, "", InProgress, None),
    ),
    wire.ProxyEventResponseOutputItemDone(_, index, item),
  ])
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
    wire.ProxyEventError(
      _,
      wire.ProxyStreamError(code, api.scalar_prefix(message, 4096)),
    ),
    wire.ProxyEventResponseFailed(_, snapshot),
  ]).1
}

/// Ends the open message or reasoning item.
fn close(stream: Stream) -> #(Stream, List(Event)) {
  case stream.open {
    Closed -> #(stream, [])
    Writing(index, id, sent) -> {
      let text = string.concat(list.reverse(sent))
      let item = message_item(id, text_parts(text), Completed)
      let stream =
        Stream(..stream, open: Closed, closed: [#(index, item), ..stream.closed])
      emit(
        stream,
        list.append(text_done(index, id, text), [
          wire.ProxyEventResponseOutputItemDone(_, index, item),
        ]),
      )
    }
    Thinking(index, id, sent) -> {
      let text = string.concat(list.reverse(sent))
      let item = reasoning_item(id, text, Completed, stream.carried)
      let stream =
        Stream(..stream, carried: None, open: Closed, closed: [
          #(index, item),
          ..stream.closed
        ])
      emit(stream, [
        wire.ProxyEventResponseReasoningDone(_, id, index, 0, text),
        wire.ProxyEventResponseContentPartDone(
          _,
          id,
          index,
          0,
          reasoning_text(text),
        ),
        wire.ProxyEventResponseOutputItemDone(_, index, item),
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
          wire.ProxyEventResponseOutputItemAdded(
            _,
            index,
            message_item(id, [], InProgress),
          ),
        ])
      #(stream, list.append(closed, added), index, id, "")
    }
  }
  let #(position, ended) = case said {
    "" -> #(0, [])
    said -> #(1, text_done(index, id, said))
  }
  let part = wire.ProxyMessagePartRefusal(explanation)
  let item = message_item(id, list.append(text_parts(said), [part]), Incomplete)
  let #(stream, events) =
    emit(
      Stream(..stream, open: Closed, closed: [#(index, item), ..stream.closed]),
      list.append(ended, [
        wire.ProxyEventResponseContentPartAdded(
          _,
          id,
          index,
          position,
          wire.ProxyOutputPartProxyMessagePart(wire.ProxyMessagePartRefusal("")),
        ),
        wire.ProxyEventResponseRefusalDelta(_, explanation, id, index, position),
        wire.ProxyEventResponseRefusalDone(_, explanation, id, index, position),
        wire.ProxyEventResponseContentPartDone(
          _,
          id,
          index,
          position,
          wire.ProxyOutputPartProxyMessagePart(part),
        ),
        wire.ProxyEventResponseOutputItemDone(_, index, item),
      ]),
    )
  #(stream, list.append(closed, events))
}

fn text_done(index: Int, id: String, text: String) -> List(Pending) {
  [
    wire.ProxyEventResponseOutputTextDone(_, id, index, 0, text, []),
    wire.ProxyEventResponseContentPartDone(_, id, index, 0, output_text(text)),
  ]
}

fn emit(stream: Stream, events: List(Pending)) -> #(Stream, List(Event)) {
  list.map_fold(events, stream, fn(stream, event) {
    #(Stream(..stream, sequence: stream.sequence + 1), event(stream.sequence))
  })
}
