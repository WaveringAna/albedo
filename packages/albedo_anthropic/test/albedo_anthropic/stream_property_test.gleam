//// Anthropic Messages streams, generated from a list of content blocks and
//// read back through the reducer. The defects: text, thinking, a signature,
//// or tool input lost, doubled, or misordered across deltas and interleaved
//// block indices; a signed thinking block replayed without its signature or
//// out of place; usage from `message_start` or `message_delta` dropped; and a
//// stream that broke off, or failed, yielding a turn; and a call announced
//// with an id other than the one its turn publishes, or after its first
//// argument fragment, which a client relaying the stream would then see
//// under the wrong id. The encoder writes the
//// event shapes of Anthropic's streaming reference, independently of the
//// reducer.

import albedo_anthropic/stream
import albedo_model as types
import albedo_model/cost
import albedo_property
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}

type Block {
  Text(chunks: List(String))
  Thinking(chunks: List(String), signature: List(String))
  Redacted(data: String)
  Tool(id: String, name: String, input: List(String))
}

type Message {
  Message(
    blocks: List(Block),
    stop: String,
    input_tokens: Int,
    output_tokens: Int,
    /// Whether the input count comes in `message_delta`, after a zero.
    counted_last: Bool,
  )
}

pub fn a_messages_stream_reads_back_the_blocks_it_encodes_test_() -> albedo_property.Timed {
  use <- albedo_property.within(3600)
  use #(message, interleave) <- albedo_property.run(
    300,
    qcheck.tuple2(message(), qcheck.bool()),
  )
  let #(result, text, thinking, calls) = read(encode(message, interleave), True)
  let assert Ok(turn) = result as "a complete stream failed"
  let texts =
    list.filter_map(message.blocks, fn(block) {
      case block {
        Text(chunks) -> Ok(string.concat(chunks))
        _ -> Error(Nil)
      }
    })
  let thoughts =
    list.filter_map(message.blocks, fn(block) {
      case block {
        Thinking(chunks, _) -> Ok(string.concat(chunks))
        _ -> Error(Nil)
      }
    })
  let tools = expected_tool_calls(message.blocks)
  // Streamed deltas arrive in wire order; the settled text in block order.
  assert string.length(text) == string.length(string.concat(texts))
  assert string.length(thinking) == string.length(string.concat(thoughts))
  assert turn.tool_calls == tools
  assert announced_before_arguments(calls)
  assert list.map(turn.call_indices, fn(binding) {
      list.key_find(announcements(calls), binding.1)
    })
    == list.map(tools, fn(call) { Ok(#(call.id, call.name)) })
  assert turn.finish
    == case message.stop, tools {
      "max_tokens", _ -> types.LengthLimit
      _, [] -> types.Complete
      _, _ -> types.ToolCalls
    }
  assert option.map(turn.usage, fn(usage) {
      #(usage.input_tokens, usage.output_tokens)
    })
    == Some(#(message.input_tokens, message.output_tokens))
  let assert [item] = turn.output
  let replay = types.replay_value(item)
  assert decode.run(replay, decode.at(["content"], decode.string))
    == Ok(string.concat(texts))
  // Native blocks replay in order with their signatures; an unsigned
  // thinking block cannot be replayed to Claude and is left out.
  assert native(replay)
    == list.filter_map(message.blocks, expected_native_block)
}

fn expected_native_block(block: Block) -> Result(#(String, String), Nil) {
  case block {
    Text(chunks) -> Ok(#("text", string.concat(chunks)))
    Thinking(_, []) -> Error(Nil)
    Thinking(chunks, signature) ->
      Ok(#("thinking", string.concat(chunks) <> "|" <> string.concat(signature)))
    Redacted(data) -> Ok(#("redacted_thinking", data))
    Tool(id, _, _) -> Ok(#("tool_use", id))
  }
}

fn expected_tool_calls(blocks: List(Block)) -> List(types.ToolCall) {
  list.filter_map(blocks, fn(block) {
    case block {
      Tool(id, name, input) -> Ok(types.ToolCall(id, name, arguments(input)))
      _ -> Error(Nil)
    }
  })
}

/// Every strict prefix of a stream that ends before `message_stop` settles as
/// an unexpected end, and an error event fails the stream.
pub fn a_cut_or_failed_messages_stream_yields_no_turn_test_() -> albedo_property.Timed {
  albedo_property.within(3600, fn() {
    use #(message, cut, fail) <- albedo_property.run(
      300,
      qcheck.tuple3(message(), qcheck.small_non_negative_int(), qcheck.bool()),
    )
    let events = encode(message, False)
    let kept = list.take(events, cut % list.length(events))
    let kept = case fail {
      True ->
        list.append(kept, [
          "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}",
        ])
      False -> kept
    }
    let #(result, _, _, _) = read(kept, True)
    let assert Error(_) = result as "a cut stream settled as a turn"
    Nil
  })
}

// ---- the reference encoder --------------------------------------------------

fn encode(message: Message, interleave: Bool) -> List(String) {
  let indexed =
    list.index_map(message.blocks, fn(block, index) { #(index, block) })
  let starts = list.map(indexed, fn(entry) { start(entry.0, entry.1) })
  let deltas = list.map(indexed, fn(entry) { deltas(entry.0, entry.1) })
  let stops = list.map(indexed, fn(entry) { stop(entry.0) })
  // Sequential blocks, or every block open at once with deltas alternating.
  let body = case interleave {
    False ->
      list.index_map(starts, fn(start, index) {
        let assert Ok(own) = list.drop(deltas, index) |> list.first
        let assert Ok(stop) = list.drop(stops, index) |> list.first
        [start, ..list.append(own, [stop])]
      })
      |> list.flatten
    True -> list.flatten([starts, alternate(deltas), stops])
  }
  let #(opening_count, closing_count) = case message.counted_last {
    False -> #(message.input_tokens, [])
    True -> #(0, [#("input_tokens", json.int(message.input_tokens))])
  }
  list.flatten([
    [
      event("message_start", [
        #(
          "message",
          json.object([
            #("id", json.string("msg_1")),
            #(
              "usage",
              json.object([
                #("input_tokens", json.int(opening_count)),
                #("output_tokens", json.int(1)),
              ]),
            ),
          ]),
        ),
      ]),
    ],
    body,
    [
      event("message_delta", [
        #("delta", json.object([#("stop_reason", json.string(message.stop))])),
        #(
          "usage",
          json.object([
            #("output_tokens", json.int(message.output_tokens)),
            ..closing_count
          ]),
        ),
      ]),
      event("message_stop", []),
    ],
  ])
}

fn alternate(lists: List(List(String))) -> List(String) {
  case list.filter(lists, fn(items) { items != [] }) {
    [] -> []
    lists -> {
      let heads = list.filter_map(lists, list.first)
      let tails = list.map(lists, fn(items) { list.drop(items, 1) })
      list.append(heads, alternate(tails))
    }
  }
}

fn start(index: Int, block: Block) -> String {
  let content = case block {
    Text(_) -> [#("type", json.string("text")), #("text", json.string(""))]
    Thinking(_, _) -> [
      #("type", json.string("thinking")),
      #("thinking", json.string("")),
    ]
    Redacted(data) -> [
      #("type", json.string("redacted_thinking")),
      #("data", json.string(data)),
    ]
    Tool(id, name, _) -> [
      #("type", json.string("tool_use")),
      #("id", json.string(id)),
      #("name", json.string(name)),
      #("input", json.object([])),
    ]
  }
  event("content_block_start", [
    #("index", json.int(index)),
    #("content_block", json.object(content)),
  ])
}

fn deltas(index: Int, block: Block) -> List(String) {
  let delta = fn(kind, field, text) {
    event("content_block_delta", [
      #("index", json.int(index)),
      #(
        "delta",
        json.object([#("type", json.string(kind)), #(field, json.string(text))]),
      ),
    ])
  }
  case block {
    Text(chunks) -> list.map(chunks, delta("text_delta", "text", _))
    Thinking(chunks, signature) ->
      list.append(
        list.map(chunks, delta("thinking_delta", "thinking", _)),
        list.map(signature, delta("signature_delta", "signature", _)),
      )
    Redacted(_) -> []
    Tool(_, _, input) ->
      list.map(input, delta("input_json_delta", "partial_json", _))
  }
}

fn stop(index: Int) -> String {
  event("content_block_stop", [#("index", json.int(index))])
}

fn event(kind: String, fields: List(#(String, Json))) -> String {
  json.object([#("type", json.string(kind)), ..fields]) |> json.to_string
}

fn arguments(input: List(String)) -> String {
  case string.concat(input) {
    "" -> "{}"
    text -> text
  }
}

// ---- reading ----------------------------------------------------------------

/// The settled turn, or the error, with the streamed text and thinking and
/// the call events in the order they came. `settle` ends the body after the
/// last event.
fn read(
  events: List(String),
  settle: Bool,
) -> #(Result(types.Turn, types.Error), String, String, List(types.Event)) {
  let reducer = stream.reducer("claude-fixture", [], cost.none)
  let #(reducer, outcome, text, thinking, calls) =
    list.fold(events, #(reducer, None, "", "", []), fn(state, data) {
      let #(reducer, outcome, text, thinking, calls) = state
      case outcome {
        Some(_) -> state
        None ->
          case reducer.feed(data) {
            Error(error) -> #(
              reducer,
              Some(Error(error)),
              text,
              thinking,
              calls,
            )
            Ok(#(next, events, turn)) -> {
              let #(text, thinking, calls) =
                list.fold(events, #(text, thinking, calls), fn(seen, event) {
                  case event {
                    types.TextDelta(_, _, delta) -> #(
                      seen.0 <> delta,
                      seen.1,
                      seen.2,
                    )
                    types.ThinkingDelta(delta) -> #(
                      seen.0,
                      seen.1 <> delta,
                      seen.2,
                    )
                    types.CallStarted(..) | types.ArgumentsDelta(..) -> #(
                      seen.0,
                      seen.1,
                      [event, ..seen.2],
                    )
                    _ -> seen
                  }
                })
              #(next, option.map(turn, Ok), text, thinking, calls)
            }
          }
      }
    })
  let outcome = case outcome, settle {
    Some(outcome), _ -> outcome
    None, True -> reducer.finish()
    None, False -> Error(types.UnexpectedEnd)
  }
  #(outcome, text, thinking, list.reverse(calls))
}

/// Each announced call's id and name, by output index.
fn announcements(calls: List(types.Event)) -> List(#(Int, #(String, String))) {
  list.filter_map(calls, fn(event) {
    case event {
      types.CallStarted(index, id, name) -> Ok(#(index, #(id, name)))
      _ -> Error(Nil)
    }
  })
}

/// No argument fragment comes before its call's announcement.
fn announced_before_arguments(calls: List(types.Event)) -> Bool {
  list.fold_until(calls, #(True, []), fn(seen, event) {
    case event {
      types.CallStarted(index, ..) -> list.Continue(#(True, [index, ..seen.1]))
      types.ArgumentsDelta(index, ..) ->
        case list.contains(seen.1, index) {
          True -> list.Continue(seen)
          False -> list.Stop(#(False, seen.1))
        }
      _ -> list.Continue(seen)
    }
  }).0
}

/// The replayed native blocks as (type, what identifies its content).
fn native(replay: Dynamic) -> List(#(String, String)) {
  let block = {
    use kind <- decode.field("type", decode.string)
    let text = fn(name) {
      decode.optional_field(name, "", decode.string, decode.success)
    }
    use body <- decode.then(case kind {
      "text" -> text("text")
      "thinking" -> {
        use thinking <- decode.field("thinking", decode.string)
        use signature <- decode.field("signature", decode.string)
        decode.success(thinking <> "|" <> signature)
      }
      "redacted_thinking" -> text("data")
      _ -> text("id")
    })
    decode.success(#(kind, body))
  }
  decode.run(
    replay,
    decode.at(
      ["reasoning_details"],
      decode.list(decode.at(["blocks"], decode.list(block))),
    ),
  )
  |> option.from_result
  |> option.map(list.flatten)
  |> option.unwrap([])
}

// ---- generators -------------------------------------------------------------

fn message() -> Generator(Message) {
  use blocks <- qcheck.bind(qcheck.generic_list(
    block(),
    qcheck.bounded_int(0, 5),
  ))
  let calls =
    list.any(blocks, fn(block) {
      case block {
        Tool(..) -> True
        _ -> False
      }
    })
  // `tool_use` names a reply with tool blocks; Claude may also end a turn
  // that has them.
  use stop <- qcheck.bind(case calls {
    True -> one_of(["tool_use", "end_turn"])
    False -> one_of(["end_turn", "stop_sequence"])
  })
  use input_tokens <- qcheck.bind(qcheck.bounded_int(0, 1000))
  use output_tokens <- qcheck.bind(qcheck.bounded_int(0, 1000))
  use counted_last <- qcheck.map(qcheck.bool())
  // Tool ids are unique, as Anthropic's are.
  let blocks =
    list.index_map(blocks, fn(block, index) {
      case block {
        Tool(_, name, input) ->
          Tool("toolu_" <> int.to_string(index), name, input)
        other -> other
      }
    })
  Message(blocks, stop, input_tokens, output_tokens, counted_last)
}

fn block() -> Generator(Block) {
  qcheck.from_generators(qcheck.map(fragments(text()), Text), [
    qcheck.map2(
      fragments(text()),
      fragments(one_of(["c2ln", "bmF0", "=="])),
      Thinking,
    ),
    qcheck.map(one_of(["EqQBCgIYAh", "b3BhcXVl"]), Redacted),
    qcheck.map2(one_of(["python", "read_file"]), input(), fn(name, input) {
      Tool("", name, input)
    }),
  ])
}

/// Valid JSON objects, cut into fragments anywhere, multibyte included.
fn input() -> Generator(List(String)) {
  use value <- qcheck.bind(
    one_of([
      "{}",
      "{\"code\":\"print('é')\"}",
      "{\"a\":[1,2],\"b\":{\"c\":null}}",
    ]),
  )
  use cuts <- qcheck.map(qcheck.generic_list(
    qcheck.bounded_int(1, 6),
    qcheck.bounded_int(0, 4),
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

fn text() -> Generator(String) {
  one_of(["a", " ", "é", "e\u{301}", "日本", "🚀x", "\n"])
}

fn fragments(fragment: Generator(String)) -> Generator(List(String)) {
  qcheck.generic_list(fragment, qcheck.bounded_int(0, 3))
}

fn one_of(values: List(String)) -> Generator(String) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}
