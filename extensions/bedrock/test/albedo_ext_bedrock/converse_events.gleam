//// A test-side Converse encoder and its generators, shared by the reducer and
//// HTTP properties. A `Reply` is what the model said; `events` writes it the
//// way ConverseStream does (messageStart, blocks by contentBlockIndex,
//// messageStop, then metadata), and the `expected_*` functions say, from the
//// Reply alone, what the reducer must hand back.

import albedo_model as types
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

/// The model the generated replies came from, and replay goes back to.
pub const model = "deepseek.r1-v1:0"

pub type Block {
  Text(chunks: List(String))
  /// Reasoning text, then signature fragments, with an optional vendor field
  /// repeated unchanged on each delta.
  Reasoning(text: List(String), signature: List(String), vendor: Bool)
  /// Redacted reasoning, each fragment its own base64 delta.
  Redacted(chunks: List(BitArray))
  /// A client tool. `typed` adds Claude's `type: tool_use` marker and `extra`
  /// an unknown field, both of which replay must keep.
  Tool(name: String, input: List(String), typed: Bool, extra: Bool)
  /// A complete start of a block type this reducer does not know.
  Opaque
}

pub type Reply {
  Reply(
    blocks: List(Block),
    stop: String,
    input: Int,
    output: Int,
    cache_read: Option(Int),
    cache_write: Option(Int),
  )
}

// ---- the encoder ------------------------------------------------------------

/// Each event as its ConverseStream frame carries it: the `:event-type`
/// header and the JSON payload.
pub fn frames(reply: Reply) -> List(#(String, String)) {
  list.flatten([
    [#("messageStart", obj([#("role", json.string("assistant"))]))],
    list.flatten(list.index_map(reply.blocks, block)),
    [stop(reply.stop), metadata(reply)],
  ])
}

/// The frames as the reducer reads them: one envelope key per event.
pub fn events(reply: Reply) -> List(String) {
  list.map(frames(reply), envelope)
}

pub fn envelope(frame: #(String, String)) -> String {
  "{" <> json.to_string(json.string(frame.0)) <> ":" <> frame.1 <> "}"
}

pub fn stop(reason: String) -> #(String, String) {
  #("messageStop", obj([#("stopReason", json.string(reason))]))
}

pub fn metadata(reply: Reply) -> #(String, String) {
  let optional = fn(name, value) {
    case value {
      Some(value) -> [#(name, json.int(value))]
      None -> []
    }
  }
  #(
    "metadata",
    obj([
      #(
        "usage",
        json.object(
          list.flatten([
            [
              #("inputTokens", json.int(reply.input)),
              #("outputTokens", json.int(reply.output)),
              #("totalTokens", json.int(total(reply))),
            ],
            optional("cacheReadInputTokens", reply.cache_read),
            optional("cacheWriteInputTokens", reply.cache_write),
          ]),
        ),
      ),
    ]),
  )
}

/// One block's events at `index`.
pub fn block(block: Block, index: Int) -> List(#(String, String)) {
  let at = #("contentBlockIndex", json.int(index))
  let delta = fn(value) {
    #("contentBlockDelta", obj([at, #("delta", json.object(value))]))
  }
  let close = #("contentBlockStop", obj([at]))
  case block {
    Text(chunks) ->
      list.append(
        list.map(chunks, fn(text) { delta([#("text", json.string(text))]) }),
        [close],
      )
    Reasoning(text, signature, vendor) -> {
      let extra = case vendor {
        True -> [#("vendor", json.object([#("v", json.int(3))]))]
        False -> []
      }
      let member = fn(name, value) {
        delta([
          #(
            "reasoningContent",
            json.object([#(name, json.string(value)), ..extra]),
          ),
        ])
      }
      list.flatten([
        list.map(text, member("text", _)),
        list.map(signature, member("signature", _)),
        [close],
      ])
    }
    Redacted(chunks) ->
      list.append(
        list.map(chunks, fn(bytes) {
          delta([
            #(
              "reasoningContent",
              json.object([
                #(
                  "redactedContent",
                  json.string(bit_array.base64_encode(bytes, True)),
                ),
              ]),
            ),
          ])
        }),
        [close],
      )
    Tool(name, input, typed, extra) -> {
      let start = #(
        "contentBlockStart",
        obj([
          at,
          #(
            "start",
            json.object([
              #("toolUse", json.object(tool_fields(index, name, typed, extra))),
            ]),
          ),
        ]),
      )
      list.flatten([
        [start],
        list.map(input, fn(part) {
          delta([#("toolUse", json.object([#("input", json.string(part))]))])
        }),
        [close],
      ])
    }
    Opaque -> [
      #("contentBlockStart", obj([at, #("start", unknown_start())])),
      close,
    ]
  }
}

fn tool_fields(
  index: Int,
  name: String,
  typed: Bool,
  extra: Bool,
) -> List(#(String, Json)) {
  list.flatten([
    [#("toolUseId", json.string(tool_id(index))), #("name", json.string(name))],
    case typed {
      True -> [#("type", json.string("tool_use"))]
      False -> []
    },
    case extra {
      True -> [#("future", json.object([#("binding", json.string("keep"))]))]
      False -> []
    },
  ])
}

fn unknown_start() -> Json {
  json.object([
    #(
      "futureOpaque",
      json.object([
        #("bytes", json.string("unchanged")),
        #("flags", json.array([1, 2], json.int)),
      ]),
    ),
  ])
}

fn obj(fields: List(#(String, Json))) -> String {
  json.to_string(json.object(fields))
}

pub fn tool_id(index: Int) -> String {
  "tool-" <> int.to_string(index)
}

fn total(reply: Reply) -> Int {
  reply.input + reply.output
}

// ---- what the reducer must return --------------------------------------------

/// A tool's arguments: its input fragments joined, `{}` when it sent none.
pub fn arguments(input: List(String)) -> String {
  case string.concat(input) {
    "" -> "{}"
    text -> text
  }
}

/// Each tool call as id, name and arguments, in block order.
pub fn expected_calls(reply: Reply) -> List(#(String, String, String, Int)) {
  list.index_map(reply.blocks, fn(block, index) { #(index, block) })
  |> list.filter_map(fn(entry) {
    case entry.1 {
      Tool(name, input, ..) ->
        Ok(#(tool_id(entry.0), name, arguments(input), entry.0))
      _ -> Error(Nil)
    }
  })
}

/// The stop reasons Converse documents, and what each finishes a turn as.
pub fn finish_of(stop: String) -> types.Finish {
  case stop {
    "end_turn" | "stop_sequence" -> types.Complete
    "tool_use" -> types.ToolCalls
    "max_tokens" -> types.LengthLimit
    "guardrail_intervened" | "content_filtered" ->
      types.ContentFiltered(Some(stop), None)
    other -> types.OtherFinish(other)
  }
}

/// Bedrock counts cached prompt tokens apart from `inputTokens`; the turn's
/// input is all three.
pub fn expected_usage(reply: Reply) -> types.Usage {
  types.Usage(
    reply.input
      + option.unwrap(reply.cache_read, 0)
      + option.unwrap(reply.cache_write, 0),
    reply.output,
    reply.cache_read,
    reply.cache_write,
    None,
    None,
    None,
  )
}

/// The callbacks a complete stream makes, in order.
pub fn expected_events(reply: Reply) -> List(types.Event) {
  list.flatten([
    list.flatten(
      list.index_map(reply.blocks, fn(block, index) {
        case block {
          Text(chunks) -> list.map(chunks, types.TextDelta(0, index, _))
          Reasoning(text, ..) ->
            list.filter_map(text, fn(text) {
              case text {
                "" -> Error(Nil)
                _ -> Ok(types.ThinkingDelta(text))
              }
            })
          Tool(name, input, ..) -> [
            types.CallStarted(index, tool_id(index), name),
            ..list.map(input, types.ArgumentsDelta(index, name, _))
          ]
          Redacted(_) | Opaque -> []
        }
      }),
    ),
    [types.Metered(expected_usage(reply), Some(total(reply)))],
  ])
}

pub fn expected_text(reply: Reply) -> String {
  list.filter_map(reply.blocks, fn(block) {
    case block {
      Text(chunks) -> Ok(string.concat(chunks))
      _ -> Error(Nil)
    }
  })
  |> string.concat
}

/// The native Converse blocks, as a same-model replay must send them back and
/// a non-streaming Converse response carries them.
pub fn native_blocks(reply: Reply) -> List(Json) {
  list.index_map(reply.blocks, fn(block, index) {
    case block {
      Text(chunks) ->
        json.object([#("text", json.string(string.concat(chunks)))])
      Reasoning(text, signature, vendor) -> {
        let signed = case signature {
          [] -> []
          _ -> [#("signature", json.string(string.concat(signature)))]
        }
        json.object([
          #(
            "reasoningContent",
            json.object([
              #(
                "reasoningText",
                json.object([
                  #("text", json.string(string.concat(text))),
                  ..signed
                ]),
              ),
              ..case vendor {
                True -> [#("vendor", json.object([#("v", json.int(3))]))]
                False -> []
              }
            ]),
          ),
        ])
      }
      Redacted(chunks) ->
        json.object([
          #(
            "reasoningContent",
            json.object([
              #(
                "redactedContent",
                json.string(bit_array.base64_encode(
                  bit_array.concat(chunks),
                  True,
                )),
              ),
            ]),
          ),
        ])
      Tool(name, input, typed, extra) ->
        json.object([
          #(
            "toolUse",
            json.object([
              #("input", json_value(arguments(input))),
              ..tool_fields(index, name, typed, extra)
            ]),
          ),
        ])
      Opaque -> unknown_start()
    }
  })
}

/// A non-streaming Converse response with the same content.
pub fn response(reply: Reply) -> String {
  let #(_, metadata) = metadata(reply)
  let assert Ok(usage) =
    json.parse(metadata, decode.at(["usage"], decode.dynamic))
  obj([
    #(
      "output",
      json.object([
        #(
          "message",
          json.object([
            #("role", json.string("assistant")),
            #("content", json.preprocessed_array(native_blocks(reply))),
          ]),
        ),
      ]),
    ),
    #("stopReason", json.string(reply.stop)),
    #("usage", types.encode_value(usage)),
    #("metrics", json.object([#("latencyMs", json.int(5))])),
  ])
}

fn json_value(text: String) -> Json {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  types.encode_value(value)
}

// ---- generators -------------------------------------------------------------

pub fn reply() -> Generator(Reply) {
  use blocks <- qcheck.bind(qcheck.generic_list(
    block_generator(),
    qcheck.bounded_int(0, 4),
  ))
  let tools =
    list.any(blocks, fn(block) {
      case block {
        Tool(..) -> True
        _ -> False
      }
    })
  let stops = case tools {
    True -> ["tool_use"]
    False -> [
      "end_turn", "stop_sequence", "max_tokens", "guardrail_intervened",
      "content_filtered", "model_context_window_exceeded",
    ]
  }
  use stop <- qcheck.bind(one_of(stops))
  use #(input, output) <- qcheck.bind(qcheck.tuple2(
    qcheck.bounded_int(0, 500),
    qcheck.bounded_int(0, 500),
  ))
  use #(cache_read, cache_write) <- qcheck.map(qcheck.tuple2(
    qcheck.option_from(qcheck.bounded_int(0, 50)),
    qcheck.option_from(qcheck.bounded_int(0, 50)),
  ))
  Reply(blocks, stop, input, output, cache_read, cache_write)
}

fn block_generator() -> Generator(Block) {
  qcheck.from_weighted_generators(#(3, qcheck.map(chunks(), Text)), [
    #(
      3,
      qcheck.map4(
        one_of(["lookup", "python"]),
        input(),
        qcheck.bool(),
        qcheck.bool(),
        Tool,
      ),
    ),
    #(
      2,
      qcheck.map3(
        chunks(),
        qcheck.generic_list(
          one_of(["sig/", "a+b=", "c"]),
          qcheck.bounded_int(0, 2),
        ),
        qcheck.bool(),
        Reasoning,
      ),
    ),
    #(
      1,
      qcheck.map(
        qcheck.generic_list(
          qcheck.from_generators(qcheck.return(<<1, 2>>), [
            qcheck.return(<<3>>),
            qcheck.return(<<0, 255, 4>>),
          ]),
          qcheck.bounded_int(1, 3),
        ),
        Redacted,
      ),
    ),
    #(1, qcheck.return(Opaque)),
  ])
}

fn chunks() -> Generator(List(String)) {
  qcheck.generic_list(
    one_of(["a", " ", "é", "日本", "🚀x", "\"q\"\n"]),
    qcheck.bounded_int(1, 3),
  )
}

/// Tool input as fragments cut anywhere, or none at all.
fn input() -> Generator(List(String)) {
  use value <- qcheck.bind(
    one_of([
      "",
      "{}",
      "{\"id\":\"a\"}",
      "{\"code\":\"print('é')\"}",
      "{\"a\":[1,2]}",
    ]),
  )
  use cuts <- qcheck.map(qcheck.generic_list(
    qcheck.bounded_int(1, 5),
    qcheck.bounded_int(0, 3),
  ))
  split(value, cuts)
}

fn split(text: String, cuts: List(Int)) -> List(String) {
  case cuts, text {
    _, "" -> []
    [], _ -> [text]
    [size, ..rest], _ -> [
      string.slice(text, 0, size),
      ..split(string.drop_start(text, size), rest)
    ]
  }
}

pub fn one_of(values: List(a)) -> Generator(a) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}
