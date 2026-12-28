//// Converse event envelopes reduced without publishing partial tool proposals.
//// messageStop precedes usage metadata. Only a clean EOF after both settles a
//// turn; late exceptions therefore cannot be mistaken for completed output.

import albedo_ext_bedrock/generated/common
import albedo_ext_bedrock/generated/converse as cw
import albedo_ext_bedrock/generated/stream as sw
import albedo_ext_bedrock/generated/unreferenced as sub
import albedo_model as types
import albedo_model/refusal
import albedo_model/replay
import albedo_model_stream.{type Reducer}
import albedo_wire as wire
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

type Block {
  Text(parts: List(String))
  Tool(
    id: String,
    name: String,
    parts: List(String),
    extras: Dict(String, Dynamic),
  )
  Reasoning(
    parts: List(String),
    signatures: List(String),
    unknown_fields: Dict(String, Dynamic),
  )
  Opaque(fields: Dict(String, Dynamic))
}

type Builder {
  Builder(block: Block, closed: Bool)
}

type State {
  State(
    model: String,
    started: Bool,
    blocks: Dict(Int, Builder),
    finish: Option(types.Finish),
    usage: Option(types.Usage),
  )
}

/// Production entrypoint binds opaque replay to the exact requested model id.
pub fn reducer_for_model(model: String) -> Reducer {
  albedo_model_stream.wrap(
    State(model, False, dict.new(), None, None),
    feed,
    finish,
  )
}

/// A native non-streaming Converse response, with the same durable replay
/// and argument validation as ConverseStream.
pub fn decode_response(body: String) -> Result(types.Turn, types.Error) {
  decode_response_for_model("", body)
}

pub fn decode_response_for_model(
  model: String,
  body: String,
) -> Result(types.Turn, types.Error) {
  use response <- result.try(
    json.parse(body, cw.converse_response_decoder())
    |> result.map_error(fn(error) {
      invalid("invalid response JSON " <> describe_json_error(error))
    }),
  )
  use <- bool.guard(
    response.output.message.role != "assistant",
    Error(invalid("non-assistant response")),
  )
  use blocks <- result.try(
    response.output.message.content
    |> list.index_map(fn(block, index) { #(index, block) })
    |> list.try_map(fn(pair) {
      use block <- result.map(complete_block(pair.1))
      #(pair.0, Builder(block, True))
    }),
  )
  let #(usage, _) = to_usage(response.usage)
  finish(State(
    model,
    True,
    dict.from_list(blocks),
    Some(finish_reason(response.stop_reason)),
    Some(usage),
  ))
}

fn complete_block(value: Dynamic) -> Result(Block, types.Error) {
  use fields <- result.try(object(value))
  case dict.to_list(fields) {
    [#("text", text)] ->
      read(text, decode.string) |> result.map(fn(t) { Text([t]) })
    [#("toolUse", tool)] -> {
      use tool_fields <- result.try(object(tool))
      use _ <- result.try(client_tool(tool_fields))
      use parsed <- result.try(read(tool, cw.tool_use_content_decoder()))
      let arguments =
        wire.encode_dict(parsed.input, wire.encode_dynamic) |> json.to_string
      Ok(Tool(
        parsed.tool_use_id,
        parsed.name,
        [arguments],
        parsed.extra_properties,
      ))
    }
    [#("reasoningContent", reasoning)] -> parse_reasoning_content(reasoning)
    [_] -> Ok(Opaque(fields))
    _ -> Error(invalid("invalid response content union"))
  }
}

fn parse_reasoning_content(reasoning: Dynamic) -> Result(Block, types.Error) {
  use fields <- result.try(object(reasoning))
  use <- bool.guard(
    dict.has_key(fields, "reasoningText")
      && dict.has_key(fields, "redactedContent"),
    Error(invalid("mixed reasoningContent union")),
  )
  use _ <- result.try(validate_redacted(fields))
  use #(text, signature) <- result.try(case dict.get(fields, "reasoningText") {
    Error(_) -> Ok(#([], []))
    Ok(value) -> parse_reasoning_text(value)
  })
  // Preserve the complete original reasoning object, including any
  // unknown fields inside reasoningText, in the unknown_fields projection.
  Ok(Reasoning(text, signature, fields))
}

fn parse_reasoning_text(
  value: Dynamic,
) -> Result(#(List(String), List(String)), types.Error) {
  use parsed <- result.map(read(value, sub.reasoning_text_block_decoder()))
  let signature = case parsed.signature {
    Some(sig) -> [sig]
    None -> []
  }
  #([parsed.text], signature)
}

// An absent type or Claude's exact client marker denotes a client tool.
// Server-managed, unknown and malformed types must never become local proposals.
fn client_tool(fields: Dict(String, Dynamic)) -> Result(Nil, types.Error) {
  case dict.get(fields, "type") {
    Error(_) -> Ok(Nil)
    Ok(value) -> check_tool_type(value)
  }
}

fn check_tool_type(value: Dynamic) -> Result(Nil, types.Error) {
  // Fixed labels only: never expose arbitrary provider values here.
  case decode.run(value, decode.string) {
    Ok("tool_use") -> Ok(Nil)
    Ok("server_tool_use") ->
      Error(types.Unsupported(
        "Converse toolUse.type is not supported: server_tool_use",
      ))
    Ok(_) ->
      Error(types.Unsupported(
        "Converse toolUse.type is not supported: unknown string (redacted)",
      ))
    Error(_) ->
      Error(types.Unsupported(
        "Converse toolUse.type is not supported: malformed value (redacted)",
      ))
  }
}

fn invalid(message: String) -> types.Error {
  types.InvalidEvent("Converse: " <> message)
}

fn read(value: Dynamic, decoder: decode.Decoder(a)) -> Result(a, types.Error) {
  decode.run(value, decoder)
  |> result.map_error(fn(error) { invalid(describe_decode_errors(error)) })
}

fn describe_json_error(error: json.DecodeError) -> String {
  case error {
    json.UnexpectedEndOfInput -> "unexpected end of JSON"
    json.UnexpectedByte(_) -> "unexpected JSON byte"
    json.UnexpectedSequence(_) -> "unexpected JSON sequence"
    json.UnableToDecode(errors) -> describe_decode_errors(errors)
  }
}

fn describe_decode_errors(errors: List(decode.DecodeError)) -> String {
  errors
  |> list.map(fn(error) {
    let path = case error.path {
      [] -> "$"
      fields -> "$." <> string.join(fields, ".")
    }
    path <> ": expected " <> error.expected <> ", found " <> error.found
  })
  |> string.join("; ")
}

fn object(value: Dynamic) -> Result(Dict(String, Dynamic), types.Error) {
  read(value, decode.dict(decode.string, decode.dynamic))
}

fn feed(
  state: State,
  data: String,
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  use value <- result.try(
    json.parse(data, decode.dynamic)
    |> result.map_error(fn(error) {
      invalid("invalid JSON " <> describe_json_error(error))
    }),
  )
  use envelope <- result.try(object(value))
  use #(kind, payload) <- result.try(case dict.to_list(envelope) {
    [entry] -> Ok(entry)
    _ -> Error(invalid("expected one event envelope key"))
  })
  use #(next, events) <- result.map(event(state, kind, payload))
  #(next, events, None)
}

/// What an AWS exception name says. A model stream error names the status the
/// model itself answered with.
pub fn exception(name: String, original: Option(Int)) -> types.Refusal {
  case string.lowercase(name), original {
    "throttlingexception", _
    | "throttling", _
    | "toomanyrequestsexception", _
    -> types.RateLimited(types.RateLimit(None, None, None))
    "serviceunavailableexception", _
    | "serviceunavailable", _
    | "modeltimeoutexception", _
    -> types.Unavailable
    // AWS SDKs retry a model that is still loading.
    "modelnotreadyexception", _ -> types.Unavailable
    "internalserverexception", _
    | "internalfailure", _
    | "internalservererror", _
    -> types.Failed
    "modelstreamerrorexception", Some(status) -> refusal.by_status(status)
    "validationexception", _ -> types.Rejected
    "accessdeniedexception", _ -> types.AccountBlocked(types.NotEntitled)
    "resourcenotfoundexception", _ -> types.ModelUnavailable
    _, _ -> types.Failed
  }
}

/// The `originalStatusCode` a model stream error carries, when it is HTTP's.
pub fn payload_status(payload: Dynamic) -> Option(Int) {
  decode.run(payload, sub.original_status_payload_decoder())
  |> result.map(fn(parsed) { parsed.original_status_code })
  |> option.from_result
}

fn event(
  state: State,
  kind: String,
  payload: Dynamic,
) -> Result(#(State, List(types.Event)), types.Error) {
  case kind {
    "internalServerException"
    | "modelStreamErrorException"
    | "validationException"
    | "throttlingException"
    | "serviceUnavailableException"
    | "modelTimeoutException"
    | "accessDeniedException"
    | "resourceNotFoundException" -> {
      use err <- result.try(read(payload, sw.stream_exception_payload_decoder()))
      Error(types.Refused(
        exception(kind, payload_status(payload)),
        None,
        kind <> ": " <> err.message,
      ))
    }
    "messageStart" -> {
      use start <- result.try(read(payload, sw.message_start_event_decoder()))
      use <- bool.guard(
        state.started || start.role != "assistant",
        Error(invalid("duplicate start or non-assistant role")),
      )
      Ok(#(State(..state, started: True), []))
    }
    _ -> {
      use <- bool.guard(
        !state.started,
        Error(invalid("event before messageStart")),
      )
      started_event(state, kind, payload)
    }
  }
}

fn started_event(
  state: State,
  kind: String,
  payload: Dynamic,
) -> Result(#(State, List(types.Event)), types.Error) {
  case kind {
    "contentBlockStart" | "contentBlockDelta" | "contentBlockStop" -> {
      use <- bool.lazy_guard(when: state.finish != None, return: fn() {
        Error(invalid("content after messageStop"))
      })
      block_event(state, kind, payload)
    }
    "messageStop" -> {
      use stop <- result.try(read(payload, sw.message_stop_event_decoder()))
      use <- bool.guard(
        state.finish != None
          || list.any(dict.values(state.blocks), fn(builder) { !builder.closed }),
        Error(invalid("duplicate messageStop or open blocks")),
      )
      Ok(#(State(..state, finish: Some(finish_reason(stop.stop_reason))), []))
    }
    "metadata" -> {
      use <- bool.guard(
        state.finish == None || state.usage != None,
        Error(invalid("metadata before messageStop or duplicate metadata")),
      )
      use meta <- result.try(read(payload, sw.metadata_event_decoder()))
      let #(usage, total) = to_usage(meta.usage)
      Ok(#(State(..state, usage: Some(usage)), [types.Metered(usage, total)]))
    }
    _ -> Error(types.Unsupported("unknown Converse event " <> kind))
  }
}

fn block_event(
  state: State,
  kind: String,
  payload: Dynamic,
) -> Result(#(State, List(types.Event)), types.Error) {
  case kind {
    "contentBlockStart" -> {
      use event <- result.try(read(
        payload,
        sw.content_block_start_event_decoder(),
      ))
      let index = event.content_block_index
      use <- bool.guard(
        dict.has_key(state.blocks, index),
        Error(invalid("duplicate content block start")),
      )
      use block <- result.try(case dict.to_list(event.start) {
        [#("toolUse", value)] -> {
          use fields <- result.try(object(value))
          use _ <- result.try(client_tool(fields))
          use <- bool.guard(
            dict.has_key(fields, "input"),
            Error(invalid("tool start must not contain input")),
          )
          use parsed <- result.try(read(
            value,
            sub.tool_use_start_payload_decoder(),
          ))
          Ok(Tool(parsed.tool_use_id, parsed.name, [], parsed.extra_properties))
        }
        // Unknown complete start unions remain unknown_fields for future replay. A
        // later delta for an unknown union must be refused, not dropped.
        [_] -> Ok(Opaque(event.start))
        _ -> Error(invalid("invalid content block start union"))
      })
      let events = case block {
        Tool(id, name, ..) -> [types.CallStarted(index, id, name)]
        _ -> []
      }
      Ok(#(
        State(
          ..state,
          blocks: dict.insert(state.blocks, index, Builder(block, False)),
        ),
        events,
      ))
    }
    "contentBlockStop" -> {
      use event <- result.try(read(
        payload,
        sw.content_block_stop_event_decoder(),
      ))
      let index = event.content_block_index
      use builder <- result.try(
        dict.get(state.blocks, index)
        |> result.replace_error(invalid("stop for missing block")),
      )
      use <- bool.guard(builder.closed, Error(invalid("duplicate block stop")))
      Ok(
        #(
          State(
            ..state,
            blocks: dict.insert(
              state.blocks,
              index,
              Builder(..builder, closed: True),
            ),
          ),
          [],
        ),
      )
    }
    _ -> {
      use event <- result.try(read(
        payload,
        sw.content_block_delta_event_decoder(),
      ))
      let index = event.content_block_index
      use #(delta_kind, value) <- result.try(case dict.to_list(event.delta) {
        [entry] -> Ok(entry)
        _ -> Error(invalid("invalid content block delta union"))
      })
      let current = dict.get(state.blocks, index) |> option.from_result
      use <- bool.guard(
        case current {
          Some(b) -> b.closed
          None -> False
        },
        Error(invalid("delta after block stop")),
      )
      use #(block, events) <- result.try(delta_block(
        current,
        delta_kind,
        value,
        index,
      ))
      Ok(#(
        State(
          ..state,
          blocks: dict.insert(state.blocks, index, Builder(block, False)),
        ),
        events,
      ))
    }
  }
}

fn delta_block(
  current: Option(Builder),
  kind: String,
  value: Dynamic,
  index: Int,
) -> Result(#(Block, List(types.Event)), types.Error) {
  case kind {
    "text" -> {
      use text <- result.try(read(value, decode.string))
      use parts <- result.try(case current {
        None -> Ok([])
        Some(Builder(Text(parts), _)) -> Ok(parts)
        _ -> Error(invalid("text delta changed block kind"))
      })
      Ok(#(Text([text, ..parts]), [types.TextDelta(0, index, text)]))
    }
    "toolUse" -> tool_delta(current, value, index)
    "reasoningContent" -> reasoning_delta(current, value)
    _ -> Error(types.Unsupported("unknown Converse content delta " <> kind))
  }
}

fn tool_delta(
  current: Option(Builder),
  value: Dynamic,
  index: Int,
) -> Result(#(Block, List(types.Event)), types.Error) {
  use incoming <- result.try(object(value))
  use <- bool.guard(
    dict.keys(incoming) != ["input"],
    Error(types.Unsupported("unknown Converse tool argument delta field")),
  )
  use parsed <- result.try(read(value, sub.tool_use_delta_payload_decoder()))
  case current {
    Some(Builder(Tool(id, name, parts, extras), _)) ->
      Ok(
        #(Tool(id, name, [parsed.input, ..parts], extras), [
          types.ArgumentsDelta(index, name, parsed.input),
        ]),
      )
    _ -> Error(invalid("tool delta without tool start"))
  }
}

fn reasoning_delta(
  current: Option(Builder),
  value: Dynamic,
) -> Result(#(Block, List(types.Event)), types.Error) {
  use incoming <- result.try(object(value))
  use #(parts, signatures, old) <- result.try(reasoning_parts(current))
  use _ <- result.try(validate_reasoning_delta(parts, signatures, old, incoming))
  use text <- result.try(optional_string_field(incoming, "text"))
  use signature <- result.try(optional_string_field(incoming, "signature"))
  let unknown_fields =
    incoming |> dict.delete("text") |> dict.delete("signature")
  use _ <- result.try(validate_redacted(unknown_fields))
  use merged <- result.try(merge_opaque(old, unknown_fields))
  let parts = case text {
    Some(fragment) -> [fragment, ..parts]
    None -> parts
  }
  let signatures = case signature {
    Some(sig) -> [sig, ..signatures]
    None -> signatures
  }
  let events = case text {
    Some(fragment) if fragment != "" -> [types.ThinkingDelta(fragment)]
    _ -> []
  }
  Ok(#(Reasoning(parts, signatures, merged), events))
}

fn reasoning_parts(
  current: Option(Builder),
) -> Result(#(List(String), List(String), Dict(String, Dynamic)), types.Error) {
  case current {
    None -> Ok(#([], [], dict.new()))
    Some(Builder(Reasoning(parts, signatures, unknown_fields), _)) ->
      Ok(#(parts, signatures, unknown_fields))
    _ -> Error(invalid("reasoning delta changed block kind"))
  }
}

fn validate_reasoning_delta(
  parts: List(String),
  signatures: List(String),
  old: Dict(String, Dynamic),
  incoming: Dict(String, Dynamic),
) -> Result(Nil, types.Error) {
  // reasoningText belongs to complete responses, not to this delta
  // union. It must not silently override text/signature assembled here.
  use <- bool.guard(
    dict.has_key(incoming, "reasoningText"),
    Error(types.Unsupported("reasoningText is not a Converse reasoning delta")),
  )
  // Each delta selects at most one known union member. Text followed by
  // signature is valid; redacted bytes cannot share a reasoning block.
  use <- bool.guard(
    list.length(
      list.filter(["text", "signature", "redactedContent"], fn(key) {
        dict.has_key(incoming, key)
      }),
    )
      > 1,
    Error(invalid("mixed reasoningContent delta union")),
  )
  let has_text_or_signature =
    parts != []
    || signatures != []
    || dict.has_key(incoming, "text")
    || dict.has_key(incoming, "signature")
  let has_redacted =
    dict.has_key(old, "redactedContent")
    || dict.has_key(incoming, "redactedContent")
  use <- bool.guard(
    has_redacted && has_text_or_signature,
    Error(invalid("mixed redacted and text reasoning")),
  )
  Ok(Nil)
}

fn optional_string_field(
  fields: Dict(String, Dynamic),
  key: String,
) -> Result(Option(String), types.Error) {
  case dict.get(fields, key) {
    Error(_) -> Ok(None)
    Ok(value) -> read(value, decode.string) |> result.map(Some)
  }
}

/// Preserve opaque reasoning fields. Concatenate redactedContent as binary,
/// not base64 text. Refuse conflicting fragments of unknown field types.
fn validate_redacted(
  fields: Dict(String, Dynamic),
) -> Result(Nil, types.Error) {
  case dict.get(fields, "redactedContent") {
    Error(_) -> Ok(Nil)
    Ok(value) -> {
      use encoded <- result.try(read(value, decode.string))
      bit_array.base64_decode(encoded)
      |> result.map(fn(_) { Nil })
      |> result.replace_error(invalid("invalid redactedContent base64"))
    }
  }
}

fn merge_opaque(
  old: Dict(String, Dynamic),
  incoming: Dict(String, Dynamic),
) -> Result(Dict(String, Dynamic), types.Error) {
  list.try_fold(dict.to_list(incoming), old, fn(acc, field) {
    case dict.get(acc, field.0) {
      Error(_) -> Ok(dict.insert(acc, field.0, field.1))
      Ok(value) ->
        case field.0 {
          "redactedContent" -> {
            use previous <- result.try(read(value, decode.string))
            use fragment <- result.try(read(field.1, decode.string))
            use first <- result.try(
              bit_array.base64_decode(previous)
              |> result.replace_error(invalid("invalid redactedContent base64")),
            )
            use second <- result.try(
              bit_array.base64_decode(fragment)
              |> result.replace_error(invalid("invalid redactedContent base64")),
            )
            let encoded =
              bit_array.base64_encode(bit_array.concat([first, second]), True)
            Ok(dict.insert(acc, field.0, dynamic.string(encoded)))
          }
          _ ->
            case
              json.to_string(types.encode_value(value))
              == json.to_string(types.encode_value(field.1))
            {
              True -> Ok(acc)
              False ->
                Error(types.Unsupported(
                  "fragmented unknown_fields Converse reasoning field "
                  <> field.0,
                ))
            }
        }
    }
  })
}

fn to_usage(raw: common.TokenUsage) -> #(types.Usage, Option(Int)) {
  let total = option.flatten(raw.total_tokens)
  let cached = option.flatten(raw.cache_read_input_tokens)
  let written = option.flatten(raw.cache_write_input_tokens)
  let usage =
    types.Usage(
      raw.input_tokens + option.unwrap(cached, 0) + option.unwrap(written, 0),
      raw.output_tokens,
      cached,
      written,
      None,
      None,
      None,
    )
  #(usage, total)
}

fn finish_reason(reason: String) -> types.Finish {
  case reason {
    "end_turn" | "stop_sequence" -> types.Complete
    "tool_use" -> types.ToolCalls
    "max_tokens" -> types.LengthLimit
    "guardrail_intervened" | "content_filtered" ->
      types.content_filtered(Some(reason), None)
    other -> types.OtherFinish(other)
  }
}

fn flatten(parts: List(String)) -> String {
  parts |> list.reverse |> string.concat
}

fn block_json(
  block: Block,
) -> Result(#(Json, String, String, Option(types.ToolCall)), types.Error) {
  case block {
    Text(parts) -> {
      let text = flatten(parts)
      Ok(#(cw.encode_text_block(cw.TextBlock(text)), text, "", None))
    }
    Tool(id, name, parts, extras) -> {
      // A tool without parameters may stream no input at all.
      let arguments = case flatten(parts) {
        "" -> "{}"
        arguments -> arguments
      }
      use input <- result.try(
        json.parse(arguments, decode.dict(decode.string, decode.dynamic))
        |> result.replace_error(invalid(
          "tool arguments must be a valid JSON object",
        )),
      )
      Ok(#(
        cw.encode_tool_use_block(
          cw.ToolUseBlock(cw.ToolUseContent(
            tool_use_id: id,
            name:,
            input:,
            extra_properties: extras,
          )),
        ),
        "",
        "",
        Some(types.ToolCall(id, name, arguments)),
      ))
    }
    Reasoning(parts, signatures, unknown_fields) -> {
      let text = flatten(parts)
      Ok(#(
        encode_reasoning_block(text, parts, signatures, unknown_fields),
        "",
        text,
        None,
      ))
    }
    Opaque(fields) ->
      Ok(#(wire.encode_dict(fields, wire.encode_dynamic), "", "", None))
  }
}

fn encode_reasoning_block(
  text: String,
  parts: List(String),
  signatures: List(String),
  unknown_fields: Dict(String, Dynamic),
) -> Json {
  case dict.has_key(unknown_fields, "reasoningText"), parts, signatures {
    True, _, _ | False, [], [] ->
      sub.encode_reasoning_content_raw_block(sub.ReasoningContentRawBlock(
        reasoning_content: unknown_fields,
      ))
    False, _, _ -> {
      let signature = case signatures {
        [] -> None
        _ -> Some(flatten(signatures))
      }
      let reasoning_text =
        sub.ReasoningTextBlock(text:, signature:, extra_properties: dict.new())
      sub.encode_reasoning_content_block(
        sub.ReasoningContentBlock(reasoning_content: sub.ReasoningContentObject(
          reasoning_text: Some(reasoning_text),
          extra_properties: unknown_fields,
        )),
      )
    }
  }
}

fn finish(state: State) -> Result(types.Turn, types.Error) {
  use reason <- result.try(option.to_result(state.finish, types.UnexpectedEnd))
  use usage <- result.try(option.to_result(state.usage, types.UnexpectedEnd))
  use <- bool.guard(
    !state.started || list.any(dict.values(state.blocks), fn(b) { !b.closed }),
    Error(types.UnexpectedEnd),
  )
  let blocks =
    state.blocks
    |> dict.to_list
    |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
  use completed <- result.try(
    list.try_map(blocks, fn(pair) {
      use block <- result.map(block_json(pair.1.block))
      #(pair.0, block)
    }),
  )
  let calls =
    completed |> list.filter_map(fn(pair) { option.to_result(pair.1.3, Nil) })
  let ids = list.map(calls, fn(call) { call.id })
  use <- bool.guard(
    list.length(ids) != list.length(list.unique(ids)),
    Error(invalid("duplicate model tool id")),
  )
  use <- bool.guard(
    reason == types.ToolCalls && calls == [],
    Error(invalid("tool_use finish without tool calls")),
  )
  use <- bool.guard(
    reason != types.ToolCalls && calls != [],
    Error(invalid("tool calls with non-tool finish")),
  )
  let details =
    json.preprocessed_array([
      sw.encode_encoded_replay_detail(sw.EncodedReplayDetail(
        model: state.model,
        blocks: list.map(completed, fn(pair) { pair.1.0 }),
      )),
    ])
  let message =
    replay.message(
      json.string(string.concat(list.map(completed, fn(pair) { pair.1.1 }))),
      string.concat(list.map(completed, fn(pair) { pair.1.2 })),
      Some(details),
      calls,
    )
  use item <- result.try(
    types.replay_from_json(types.ChatCompletions, message)
    |> result.replace_error(invalid("invalid accumulated replay")),
  )
  let call_indices =
    completed
    |> list.filter_map(fn(pair) {
      case pair.1.3 {
        Some(call) -> Ok(#(call.id, pair.0))
        None -> Error(Nil)
      }
    })
  Ok(types.Turn(
    None,
    [item],
    calls,
    Some(usage),
    reason,
    None,
    call_indices,
    None,
  ))
}
