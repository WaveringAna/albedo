//// Anthropic Messages SSE into albedo events and chat-shaped portable replay.

import albedo_anthropic/content
import albedo_anthropic/refusal
import albedo_anthropic/request
import albedo_json/decoding
import albedo_json/fields
import albedo_model as types
import albedo_model/cost
import albedo_model/replay
import albedo_model_stream.{type Reducer}
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

type Signature {
  NoSignature
  InitialSignature(value: String)
  SignatureChunks(chunks: List(String))
}

type Block {
  Text(index: Int, chunks: List(String))
  Thinking(index: Int, chunks: List(String), signature: Signature)
  Redacted(index: Int, data: String)
  Tool(index: Int, id: String, name: String, chunks: List(String))
}

type State {
  State(
    model: String,
    tools: List(types.Tool),
    id: Option(String),
    blocks: List(Block),
    usage: Option(types.Usage),
    reason: Option(String),
    /// Why a filter blocked the reply, from `stop_details`.
    category: Option(String),
    explanation: Option(String),
    /// How the frames of this route name a price, when they name one.
    cost: cost.Reader,
    /// The name this route sends for a tool.
    wire_name: fn(String) -> String,
    detail_tag: String,
  )
}

/// Native blocks in stored transcripts retain their original detail tag.
pub const blocks_detail = "claude.blocks"

/// A stream for a route that sends tools under their own names.
pub fn reducer(
  model: String,
  tools: List(types.Tool),
  reader: cost.Reader,
) -> Reducer {
  reducer_with_names(model, tools, reader, fn(name) { name })
}

/// A stream for a route that renames tools on the wire.
pub fn reducer_with_names(
  model: String,
  tools: List(types.Tool),
  reader: cost.Reader,
  wire_name: fn(String) -> String,
) -> Reducer {
  reducer_with_policy(model, tools, reader, wire_name, blocks_detail)
}

/// A route can isolate its native replay details from other Messages providers.
pub fn reducer_with_details(
  model: String,
  tools: List(types.Tool),
  reader: cost.Reader,
  detail_tag: String,
) -> Reducer {
  reducer_with_policy(model, tools, reader, fn(name) { name }, detail_tag)
}

fn reducer_with_policy(
  model: String,
  tools: List(types.Tool),
  reader: cost.Reader,
  wire_name: fn(String) -> String,
  detail_tag: String,
) -> Reducer {
  albedo_model_stream.wrap(
    State(
      model,
      tools,
      None,
      [],
      None,
      None,
      None,
      None,
      reader,
      wire_name,
      detail_tag,
    ),
    step,
    fn(_) { Error(types.UnexpectedEnd) },
  )
}

fn step(
  state: State,
  data: String,
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  case fields.event(data) {
    Ok(#(kind, value)) -> apply(state, kind, value)
    Error(Nil) -> decode_step(state, data)
  }
}

/// `step` for an event the field readers did not take, with its diagnostics.
fn decode_step(
  state: State,
  data: String,
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  use value <- result.try(
    json.parse(data, decode.dynamic)
    |> result.map_error(fn(error) {
      types.InvalidEvent(
        "invalid Anthropic event JSON: " <> decoding.json_error(error),
      )
    }),
  )
  use kind <- result.try(
    decode.run(value, decode.at(["type"], decode.string))
    |> result.map_error(fn(error) {
      types.InvalidEvent(
        "Anthropic event has no type: " <> decoding.decode_errors(error),
      )
    }),
  )
  apply(state, kind, value)
}

fn apply(
  state: State,
  kind: String,
  value: Dynamic,
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  case kind {
    "error" -> Error(refusal.event(value))
    "message_start" -> {
      use id <- result.try(
        decode.run(value, decode.at(["message", "id"], decode.string))
        |> result.map_error(fn(error) {
          types.InvalidEvent(
            "invalid message_start: " <> decoding.decode_errors(error),
          )
        }),
      )
      let usage =
        decode.run(value, decode.at(["message", "usage"], usage_decoder()))
        |> option.from_result
      let served =
        decode.run(value, decode.at(["message", "model"], decode.string))
        |> option.from_result
      // Metered and served first, so whoever hears the start knows what the
      // input cost and which model answers.
      let events =
        option.values([
          option.map(usage, types.Metered(_, None)),
          option.map(served, fn(model) { types.Served(Some(model), None) }),
          Some(types.Started(id)),
        ])
      emit(State(..state, id: Some(id), usage: usage), events)
    }
    "content_block_start" -> start(state, value)
    "content_block_delta" -> delta(state, value)
    "message_delta" -> {
      let reason =
        decode.run(
          value,
          decode.at(["delta", "stop_reason"], decode.optional(decode.string)),
        )
        |> result.unwrap(None)
      let output =
        decode.run(value, decode.at(["usage", "output_tokens"], decode.int))
        |> option.from_result
      let usage = case state.usage, output {
        // Albedo's proxy learns the input count last, so it opens with zeros.
        None, Some(_) | Some(types.Usage(input_tokens: 0, ..)), Some(_) ->
          decode.run(value, decode.at(["usage"], usage_decoder()))
          |> option.from_result
        Some(old), Some(n) -> Some(types.Usage(..old, output_tokens: n))
        _, None -> state.usage
      }
      emit(
        State(
          ..state,
          usage: usage,
          reason: option.or(reason, state.reason),
          category: option.or(stop_detail(value, "category"), state.category),
          explanation: option.or(
            stop_detail(value, "explanation"),
            state.explanation,
          ),
        ),
        cost.event(state.cost, value),
      )
    }
    "message_stop" -> {
      use turn <- result.try(finish(state))
      Ok(#(state, [], Some(turn)))
    }
    _ -> emit(state, [])
  }
}

fn start(
  state: State,
  value: Dynamic,
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  use index <- result.try(
    decode.run(value, decode.at(["index"], decode.int))
    |> result.map_error(fn(error) {
      types.InvalidEvent(
        "missing block index: " <> decoding.decode_errors(error),
      )
    }),
  )
  use kind <- result.try(
    decode.run(value, decode.at(["content_block", "type"], decode.string))
    |> result.map_error(fn(error) {
      types.InvalidEvent(
        "missing block type: " <> decoding.decode_errors(error),
      )
    }),
  )
  let block = case kind {
    "text" -> Some(Text(index, [field(value, ["content_block", "text"])]))
    "thinking" -> {
      let initial = field(value, ["content_block", "signature"])
      let signature = case initial != "" {
        True -> InitialSignature(initial)
        False -> NoSignature
      }
      Some(Thinking(
        index,
        [field(value, ["content_block", "thinking"])],
        signature,
      ))
    }
    "redacted_thinking" ->
      Some(Redacted(index, field(value, ["content_block", "data"])))
    "tool_use" -> {
      let id = field(value, ["content_block", "id"])
      let name = field(value, ["content_block", "name"])
      Some(
        Tool(index, id, original_name(name, state.tools, state.wire_name), []),
      )
    }
    _ -> None
  }
  let events = case block {
    Some(Tool(index, id, name, _)) if id != "" && name != "" -> [
      types.CallStarted(index, id, name),
    ]
    _ -> []
  }
  case block {
    Some(block) -> emit(State(..state, blocks: [block, ..state.blocks]), events)
    None -> emit(state, [])
  }
}

fn delta(
  state: State,
  value: Dynamic,
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  use index <- result.try(read(
    fields.int(value, "index"),
    value,
    decode.at(["index"], decode.int),
    "missing delta index: ",
  ))
  use kind <- result.try(read(
    fields.string_at(value, ["delta", "type"]),
    value,
    decode.at(["delta", "type"], decode.string),
    "missing delta type: ",
  ))
  let text = case kind {
    "input_json_delta" -> field(value, ["delta", "partial_json"])
    "signature_delta" -> field(value, ["delta", "signature"])
    "thinking_delta" -> field(value, ["delta", "thinking"])
    _ -> field(value, ["delta", "text"])
  }
  let #(blocks, events) = update(state.blocks, index, kind, text)
  emit(State(..state, blocks: blocks), events)
}

/// `fast` when the field readers took the value, else what `decoder` makes
/// of it, its failure labelled.
fn read(
  fast: Result(a, Nil),
  value: Dynamic,
  decoder: decode.Decoder(a),
  label: String,
) -> Result(a, types.Error) {
  case fast {
    Ok(read) -> Ok(read)
    Error(Nil) ->
      decode.run(value, decoder)
      |> result.map_error(fn(error) {
        types.InvalidEvent(label <> decoding.decode_errors(error))
      })
  }
}

fn update(
  blocks: List(Block),
  index: Int,
  kind: String,
  text: String,
) -> #(List(Block), List(types.Event)) {
  case blocks {
    [] -> #([], [])
    [head, ..rest] ->
      case update_block(head, index, kind, text) {
        Some(#(updated, events)) -> #([updated, ..rest], events)
        None -> {
          let #(tail, events) = update(rest, index, kind, text)
          #([head, ..tail], events)
        }
      }
  }
}

fn update_block(
  block: Block,
  index: Int,
  kind: String,
  text: String,
) -> Option(#(Block, List(types.Event))) {
  use <- bool.guard(when: block.index != index, return: None)
  case block, kind {
    Text(block_index, chunks), "text_delta" ->
      Some(
        #(Text(block_index, [text, ..chunks]), [
          types.TextDelta(block_index, 0, text),
        ]),
      )
    Thinking(block_index, chunks, signature), "thinking_delta" ->
      Some(
        #(Thinking(block_index, [text, ..chunks], signature), [
          types.ThinkingDelta(text),
        ]),
      )
    Thinking(block_index, chunks, signature), "signature_delta" ->
      Some(
        #(Thinking(block_index, chunks, append_signature(signature, text)), []),
      )
    Tool(block_index, id, name, chunks), "input_json_delta" ->
      Some(
        #(Tool(block_index, id, name, [text, ..chunks]), [
          types.ArgumentsDelta(block_index, name, text),
        ]),
      )
    _, _ -> None
  }
}

fn append_signature(signature: Signature, text: String) -> Signature {
  // The first delta replaces an initial signature. Later deltas accumulate.
  case signature {
    SignatureChunks(previous) -> SignatureChunks([text, ..previous])
    _ -> SignatureChunks([text])
  }
}

fn finish(state: State) -> Result(types.Turn, types.Error) {
  let blocks = published_blocks(state)
  use calls <- result.try(tool_calls(blocks))
  let native = list.filter_map(blocks, native_block(_, state.wire_name))
  let #(text, thinking) = block_text(blocks)
  // The transcript reads thinking back from reasoning_content; replay to
  // Claude uses the signed blocks instead.
  let details = case native {
    [] -> None
    native ->
      Some(
        json.preprocessed_array([
          json.object([
            #("type", json.string(state.detail_tag)),
            #("model", json.string(state.model)),
            #("blocks", json.preprocessed_array(native)),
          ]),
        ]),
      )
  }
  use item <- result.try(
    types.replay_from_json(
      types.ChatCompletions,
      replay.message(json.string(text), thinking, details, calls),
    )
    |> result.map_error(fn(error) {
      types.InvalidEvent(
        "invalid Claude replay: " <> decoding.json_error(error),
      )
    }),
  )
  let finish = finish_reason(state, calls)
  let call_indices =
    list.filter_map(blocks, fn(block) {
      case block {
        Tool(index, id, _, _) -> Ok(#(id, index))
        _ -> Error(Nil)
      }
    })
  Ok(types.Turn(
    state.id,
    [item],
    calls,
    state.usage,
    finish,
    None,
    call_indices,
    None,
  ))
}

fn published_blocks(state: State) -> List(Block) {
  // The loop executes any nonempty tool_calls regardless of finish. A reply
  // stopped for its token limit, a filter, or a pause never finished its
  // calls, so neither they nor their blocks are published or replayed.
  let blocks = case state.reason {
    None | Some("tool_use") | Some("end_turn") | Some("stop_sequence") ->
      state.blocks
    Some(_) ->
      list.filter(state.blocks, fn(block) {
        case block {
          Tool(..) -> False
          _ -> True
        }
      })
  }
  list.reverse(blocks)
}

fn finish_reason(state: State, calls: List(types.ToolCall)) -> types.Finish {
  case state.reason {
    Some("tool_use") -> types.ToolCalls
    Some("max_tokens") -> types.LengthLimit
    Some("refusal") -> types.content_filtered(state.category, state.explanation)
    Some("end_turn") | Some("stop_sequence") | None ->
      case calls {
        [] -> types.Complete
        _ -> types.ToolCalls
      }
    Some(other) -> types.OtherFinish(other)
  }
}

fn tool_calls(
  blocks: List(Block),
) -> Result(List(types.ToolCall), types.Error) {
  let calls =
    list.filter_map(blocks, fn(block) {
      case block {
        Tool(_, id, name, chunks) ->
          Ok(types.ToolCall(id, name, arguments(chunks)))
        _ -> Error(Nil)
      }
    })
  use _ <- result.try(
    list.try_each(calls, fn(call) {
      json.parse(call.arguments, decode.dict(decode.string, decode.dynamic))
      |> result.map(fn(_) { Nil })
      |> result.map_error(fn(error) {
        types.InvalidEvent(
          "invalid Claude tool input: " <> decoding.json_error(error),
        )
      })
    }),
  )
  Ok(calls)
}

fn block_text(blocks: List(Block)) -> #(String, String) {
  let joined = fn(pick) { blocks |> list.filter_map(pick) |> string.concat }
  let text =
    joined(fn(block) {
      case block {
        Text(_, chunks) -> Ok(flat(chunks))
        _ -> Error(Nil)
      }
    })
  let thinking =
    joined(fn(block) {
      case block {
        Thinking(_, chunks, _) -> Ok(flat(chunks))
        _ -> Error(Nil)
      }
    })
  #(text, thinking)
}

fn native_block(
  block: Block,
  wire_name: fn(String) -> String,
) -> Result(Json, Nil) {
  case block {
    Text(_, chunks) ->
      Ok(
        json.object([
          #("type", json.string("text")),
          #("text", json.string(flat(chunks))),
        ]),
      )
    Thinking(_, _, NoSignature) -> Error(Nil)
    Thinking(_, chunks, signature) ->
      Ok(
        json.object([
          #("type", json.string("thinking")),
          #("thinking", json.string(flat(chunks))),
          #(
            "signature",
            json.string(case signature {
              InitialSignature(value) -> value
              SignatureChunks(chunks) -> flat(chunks)
              NoSignature -> ""
            }),
          ),
        ]),
      )
    Redacted(_, data) ->
      Ok(
        json.object([
          #("type", json.string("redacted_thinking")),
          #("data", json.string(data)),
        ]),
      )
    Tool(_, id, name, chunks) ->
      Ok(
        request.tool_use_block(id, wire_name(name), arguments(chunks))
        |> content.to_json,
      )
  }
}

fn usage_decoder() -> decode.Decoder(types.Usage) {
  use input <- decode.optional_field("input_tokens", 0, decode.int)
  use output <- decode.optional_field("output_tokens", 0, decode.int)
  use cache <- decode.optional_field(
    "cache_read_input_tokens",
    None,
    decode.optional(decode.int),
  )
  use creation <- decode.optional_field(
    "cache_creation_input_tokens",
    None,
    decode.optional(decode.int),
  )
  // The same writes split by how long the entry lives.
  use writes <- decode.optional_field(
    "cache_creation",
    None,
    decode.optional(cache_creation_decoder()),
  )
  // Anthropic reports input_tokens without cached reads or writes; the
  // harness counts the whole input context so cached is a subset of input.
  decode.success(types.Usage(
    input + option.unwrap(cache, 0) + option.unwrap(creation, 0),
    output,
    cache,
    creation,
    option.then(writes, fn(split) { split.write_5m }),
    option.then(writes, fn(split) { split.write_1h }),
    None,
  ))
}

type CacheWrites {
  CacheWrites(write_5m: Option(Int), write_1h: Option(Int))
}

fn cache_creation_decoder() -> decode.Decoder(CacheWrites) {
  use write_5m <- decode.optional_field(
    "ephemeral_5m_input_tokens",
    None,
    decode.optional(decode.int),
  )
  use write_1h <- decode.optional_field(
    "ephemeral_1h_input_tokens",
    None,
    decode.optional(decode.int),
  )
  decode.success(CacheWrites(write_5m, write_1h))
}

fn original_name(
  name: String,
  tools: List(types.Tool),
  wire_name: fn(String) -> String,
) -> String {
  tools
  |> list.find(fn(tool) {
    string.lowercase(wire_name(tool.name)) == string.lowercase(name)
  })
  |> result.map(fn(tool) { tool.name })
  |> result.unwrap(name)
}

fn arguments(chunks: List(String)) -> String {
  case flat(chunks) {
    "" -> "{}"
    value -> value
  }
}

fn flat(chunks: List(String)) -> String {
  chunks |> list.reverse |> string.concat
}

fn stop_detail(value: Dynamic, name: String) -> Option(String) {
  fields.string_at(value, ["delta", "stop_details", name])
  |> option.from_result
}

fn field(value: Dynamic, path: List(String)) -> String {
  fields.string_at(value, path) |> result.unwrap("")
}

fn emit(
  state: State,
  events: List(types.Event),
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  Ok(#(state, events, None))
}
