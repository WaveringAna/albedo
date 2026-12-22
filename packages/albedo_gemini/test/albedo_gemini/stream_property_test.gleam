//// Gemini `streamGenerateContent` streams, generated from a list of parts cut
//// into chunks anywhere, read back through the reducer. The defects: text or
//// thinking lost, doubled or merged across chunks and alternations; a call's
//// arguments, name or id changed; usage from the last chunk dropped; a
//// stream without a finish reason, or with a blocked prompt or an error,
//// yielding a turn; and a limited or filtered reply publishing calls. The
//// encoder writes Gemini's documented chunk shape, independently of the
//// reducer.

import albedo_gemini/request
import albedo_gemini/stream
import albedo_model as types
import albedo_property
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}

type Part {
  Thought(String)
  Text(String)
  Call(id: String, name: String, arguments: String)
}

type Reply {
  Reply(parts: List(Part), cuts: List(Int), finish: String, usage: #(Int, Int))
}

/// What every finished stream gives as its `finishMessage`.
const why = "stopped for a reason"

pub fn a_gemini_stream_reads_back_the_parts_it_encodes_test_() -> albedo_property.Timed {
  use <- albedo_property.within(3600)
  use reply <- albedo_property.run(300, reply())
  let #(result, text, thinking) = read(encode(reply, True))
  let assert Ok(turn) = result as "a finished stream failed"
  let texts =
    list.filter_map(reply.parts, fn(part) {
      case part {
        Text(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  let thoughts =
    list.filter_map(reply.parts, fn(part) {
      case part {
        Thought(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  let calls =
    list.filter_map(reply.parts, fn(part) {
      case part {
        Call(id, name, arguments) -> Ok(#(id, name, arguments))
        _ -> Error(Nil)
      }
    })
  assert text == string.concat(texts)
  assert thinking == string.concat(thoughts)
  let expected_finish = expected_finish(reply.finish, calls)
  assert turn.finish == expected_finish
  let published = case expected_finish {
    types.ToolCalls -> calls
    _ -> []
  }
  assert list.map(turn.tool_calls, fn(call) {
      #(call.id, call.name, normal(call.arguments))
    })
    == list.map(published, fn(call) { #(call.0, call.1, normal(call.2)) })
  assert option.map(turn.usage, fn(usage) {
      #(usage.input_tokens, usage.output_tokens)
    })
    == Some(reply.usage)
  assert_replay(turn, string.concat(texts), string.concat(thoughts))
}

fn assert_replay(turn: types.Turn, text: String, thinking: String) -> Nil {
  let assert [item] = turn.output
  let replay = types.replay_value(item)
  assert decode.run(
      replay,
      decode.at(["content"], decode.optional(decode.string)),
    )
    == Ok(case text {
      "" -> None
      text -> Some(text)
    })
  assert decode.run(replay, decode.at(["reasoning_content"], decode.string))
    |> option.from_result
    == case thinking {
      "" -> None
      thought -> Some(thought)
    }
}

fn expected_finish(
  reason: String,
  calls: List(#(String, String, String)),
) -> types.Finish {
  case reason, calls {
    "STOP", [] -> types.Complete
    "STOP", _ -> types.ToolCalls
    "MAX_TOKENS", _ -> types.LengthLimit
    _, _ -> types.ContentFiltered(Some(reason), Some(why))
  }
}

/// A stream that ends without a finish reason, or that reports a blocked
/// prompt or an error at any point, yields no turn.
pub fn a_cut_blocked_or_failed_gemini_stream_yields_no_turn_test_() -> albedo_property.Timed {
  use <- albedo_property.within(3600)
  use #(reply, how, at) <- albedo_property.run(
    300,
    qcheck.tuple3(
      reply(),
      qcheck.bounded_int(0, 2),
      qcheck.small_non_negative_int(),
    ),
  )
  let frames = encode(reply, False)
  let kept = list.take(frames, at % { list.length(frames) + 1 })
  let frames = case how {
    0 -> kept
    1 ->
      list.append(kept, [
        "{\"promptFeedback\":{\"blockReason\":\"SAFETY\"}}",
      ])
    _ ->
      list.append(kept, [
        "{\"error\":{\"code\":503,\"message\":\"overloaded\",\"status\":\"UNAVAILABLE\"}}",
      ])
  }
  let #(result, _, _) = read(frames)
  let assert Error(_) = result as "a cut or failed stream settled as a turn"
  Nil
}

// ---- the reference encoder --------------------------------------------------

/// The reply's chunks. `finished` puts the finish reason and usage on the
/// last chunk; without it no chunk carries them.
fn encode(reply: Reply, finished: Bool) -> List(String) {
  let groups = split(reply.parts, reply.cuts)
  let count = list.length(groups)
  list.index_map(groups, fn(parts, index) {
    let last = finished && index == count - 1
    let candidate =
      json.object([
        #(
          "content",
          json.object([
            #("role", json.string("model")),
            #("parts", json.preprocessed_array(list.map(parts, part))),
          ]),
        ),
        ..case last {
          True -> [
            #("finishReason", json.string(reply.finish)),
            #("finishMessage", json.string(why)),
          ]
          False -> []
        }
      ])
    json.object([
      #("candidates", json.preprocessed_array([candidate])),
      ..case last {
        True -> [
          #(
            "usageMetadata",
            json.object([
              #("promptTokenCount", json.int(reply.usage.0)),
              #("candidatesTokenCount", json.int(reply.usage.1)),
            ]),
          ),
        ]
        False -> []
      }
    ])
    |> json.to_string
  })
}

fn part(part: Part) -> Json {
  case part {
    Thought(text) ->
      json.object([#("text", json.string(text)), #("thought", json.bool(True))])
    Text(text) -> json.object([#("text", json.string(text))])
    Call(id, name, arguments) -> {
      let assert Ok(args) = json.parse(arguments, decode.dynamic)
      json.object([
        #(
          "functionCall",
          json.object([
            #("id", json.string(id)),
            #("name", json.string(name)),
            #("args", types.encode_value(args)),
          ]),
        ),
      ])
    }
  }
}

/// The parts in groups cut after each size; always at least one group.
fn split(parts: List(Part), cuts: List(Int)) -> List(List(Part)) {
  case cuts, parts {
    [], _ | _, [] -> [parts]
    [size, ..rest], _ ->
      case list.split(parts, size) {
        #(head, []) -> [head]
        #(head, tail) -> [head, ..split(tail, rest)]
      }
  }
}

fn normal(arguments: String) -> String {
  let assert Ok(value) = json.parse(arguments, decode.dynamic)
  json.to_string(types.encode_value(value))
}

// ---- reading ----------------------------------------------------------------

fn read(
  frames: List(String),
) -> #(Result(types.Turn, types.Error), String, String) {
  let start = #(stream.reducer(), Ok(Nil), "", "")
  let #(reducer, failed, text, thinking) =
    list.fold(frames, start, fn(state, data) {
      let #(reducer, failed, text, thinking) = state
      case failed {
        Error(_) -> state
        Ok(Nil) ->
          case reducer.feed(data) {
            Error(error) -> #(reducer, Error(error), text, thinking)
            Ok(#(next, events, _)) -> {
              let #(text, thinking) =
                list.fold(events, #(text, thinking), fn(seen, event) {
                  case event {
                    types.TextDelta(_, _, delta) -> #(seen.0 <> delta, seen.1)
                    types.ThinkingDelta(delta) -> #(seen.0, seen.1 <> delta)
                    _ -> seen
                  }
                })
              #(next, Ok(Nil), text, thinking)
            }
          }
      }
    })
  let result = case failed {
    Error(error) -> Error(error)
    Ok(Nil) -> reducer.finish()
  }
  #(result, text, thinking)
}

// ---- generators -------------------------------------------------------------

fn reply() -> Generator(Reply) {
  use parts <- qcheck.bind(qcheck.generic_list(
    qcheck.from_generators(qcheck.map(text(), Text), [
      qcheck.map(text(), Thought),
      qcheck.map2(one_of(["python", "read_file"]), arguments(), fn(name, args) {
        Call("", name, args)
      }),
    ]),
    qcheck.bounded_int(0, 6),
  ))
  use cuts <- qcheck.bind(qcheck.generic_list(
    qcheck.bounded_int(1, 3),
    qcheck.bounded_int(0, 4),
  ))
  use finish <- qcheck.bind(one_of(["STOP", "STOP", "MAX_TOKENS", "SAFETY"]))
  use usage <- qcheck.map(qcheck.tuple2(
    qcheck.bounded_int(0, 500),
    qcheck.bounded_int(0, 500),
  ))
  // Ids follow the call's place, so they are unique, as Gemini's are.
  let parts =
    list.index_map(parts, fn(part, index) {
      case part {
        Call(_, name, args) -> Call("call-" <> int.to_string(index), name, args)
        other -> other
      }
    })
  Reply(parts, cuts, finish, usage)
}

fn arguments() -> Generator(String) {
  one_of(["{}", "{\"code\":\"print('é')\"}", "{\"a\":[1,2],\"b\":{\"c\":null}}"])
}

fn text() -> Generator(String) {
  one_of(["a", " ", "é", "e\u{301}", "日本", "🚀x", "\n"])
}

fn one_of(values: List(String)) -> Generator(String) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

pub fn replay_wraps_non_object_gemini_arguments_test_() -> albedo_property.Timed {
  use <- albedo_property.within(3600)
  use values <- albedo_property.run(
    200,
    qcheck.list_from(qcheck.bounded_int(-1000, 1000)),
  )
  let encoded = json.to_string(json.array(values, json.int))
  let actual = request.arguments(encoded) |> json.to_string
  assert json.parse(actual, decode.at(["value"], decode.list(decode.int)))
    == Ok(values)
}
