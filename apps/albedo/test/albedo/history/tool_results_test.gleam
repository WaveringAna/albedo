//// A request pairs every tool_use with its tool_result: a late result moves
//// back beside its call, a call no result answers gets `unpaired_result`,
//// and a result whose call the fold dropped stays out of the request. Turn
//// starts recover pending calls before any request is built, so no e2e
//// request reaches the builder with the inputs that broke pairing here; the
//// fold damage this repairs is only visible at the request boundary.
////
//// The property replays generated transcripts over a three-id domain, so
//// call ids repeat across turns, results arrive late, twice, or for a call
//// nothing made, against a model built from the contract in
//// `tool_results.pair`'s doc comment.

import albedo/history/tool_results
import albedo_model as types
import albedo_model/replay
import albedo_property
import albedo_sdk/message_content
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/order
import gleam/string
import gleeunit/should
import qcheck

fn calls(ids: List(String)) -> types.Input {
  labelled_calls("", ids)
}

/// A provider item making `ids`; `label` keeps otherwise equal items apart.
fn labelled_calls(label: String, ids: List(String)) -> types.Input {
  let assert Ok(item) =
    json.parse(
      json.to_string(replay.message(
        json.string(label),
        "",
        None,
        list.map(ids, fn(id) { types.ToolCall(id, "python", "{}") }),
      )),
      types.replay_decoder(types.ChatCompletions),
    )
  types.Replay(item)
}

fn note(text: String) -> types.Input {
  types.User(text)
}

/// Each input as what a request sees it as: the calls a provider item makes,
/// a tool result's id, or a plain row.
fn shape(inputs: List(types.Input)) -> List(#(String, String)) {
  list.map(inputs, fn(input) {
    case input {
      types.ToolOutput(id, _, _) -> #("result", id)
      types.Replay(_) -> {
        let ids =
          message_content.calls(input)
          |> list.map(fn(call) { call.id })
          |> string.join(",")
        #("calls", ids)
      }
      types.User(text) -> #("user", text)
      types.UserImage(text, _) -> #("user", text)
      types.Assistant(text) -> #("assistant", text)
    }
  })
}

pub fn a_call_nothing_answers_gets_a_result_test() -> Nil {
  let inputs = [calls(["toolu_a"]), note("a note saved while the call ran")]
  let assert [_, types.ToolOutput(_, text, []), _] = tool_results.pair(inputs)
  text |> should.equal(tool_results.unpaired_result)
}

pub fn a_result_whose_call_the_fold_dropped_stays_out_test() -> Nil {
  let inputs = [
    note("the call was replaced by a summary"),
    types.ToolOutput("toolu_gone", "ran", []),
  ]
  shape(tool_results.pair(inputs))
  |> should.equal([#("user", "the call was replaced by a summary")])
}

pub fn repeated_call_ids_across_turns_keep_each_turns_result_test() -> Nil {
  let inputs = [
    calls(["call_0"]),
    types.ToolOutput("call_0", "first", []),
    note("second prompt"),
    calls(["call_0"]),
    types.ToolOutput("call_0", "second", []),
  ]
  tool_results.pair(inputs) |> should.equal(inputs)
  tool_results.unanswered(inputs) |> should.equal([])

  let pending_tail = [
    calls(["call_0"]),
    types.ToolOutput("call_0", "first", []),
    note("second prompt"),
    calls(["call_0"]),
  ]
  tool_results.unanswered(pending_tail)
  |> should.equal([types.ToolCall("call_0", "python", "{}")])
  tool_results.pair(pending_tail)
  |> should.equal(
    list.append(pending_tail, [
      types.ToolOutput("call_0", tool_results.unpaired_result, []),
    ]),
  )
}

/// Two provider responses with a row between them are two blocks even when
/// that row is a late result that moves back to an earlier call: the first
/// response's unanswered call gets its placeholder before the second one, so
/// Chat Completions sees each assistant message's tool messages right after
/// it.
pub fn a_moved_result_does_not_join_the_responses_around_it_test() -> Nil {
  let reply = {
    let assert Ok(item) =
      json.parse(
        json.to_string(replay.message(json.string("reply"), "", None, [])),
        types.replay_decoder(types.ChatCompletions),
      )
    types.Replay(item)
  }
  let inputs = [
    calls(["toolu_a"]),
    types.ToolOutput("toolu_a", "ran", []),
    calls(["toolu_c"]),
    types.ToolOutput("toolu_a", "ran twice", []),
    reply,
  ]
  shape(tool_results.pair(inputs))
  |> should.equal([
    #("calls", "toolu_a"),
    #("result", "toolu_a"),
    #("calls", "toolu_c"),
    #("result", "toolu_c"),
    #("calls", ""),
  ])
}

/// A commit settles only the rows from the call it answers. A Responses reply
/// saves each call as its own row, so the second call's slice holds the first
/// result without its call.
pub fn a_result_stays_behind_one_whose_call_is_out_of_sight_test() -> Nil {
  let inputs = [
    calls(["b"]),
    types.ToolOutput("a", "ran", []),
    types.ToolOutput("b", "ran", []),
  ]
  tool_results.settle(inputs, fn(input) { input }) |> should.equal(inputs)

  let noted = [
    calls(["b"]),
    types.ToolOutput("a", "ran", []),
    note("saved while b ran"),
    types.ToolOutput("b", "ran", []),
  ]
  shape(tool_results.settle(noted, fn(input) { input }))
  |> should.equal([
    #("calls", "b"),
    #("result", "a"),
    #("result", "b"),
    #("user", "saved while b ran"),
  ])
}

// The generated transcript ---------------------------------------------------

/// One generated row: a user note, a provider item making some calls, or a
/// tool result. Each row's index labels it so equal rows stay distinct.
type Row {
  Note
  Calls(List(String))
  Result(String)
}

fn row_generator() -> qcheck.Generator(Row) {
  let id =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return("b"),
      qcheck.return("c"),
    ])
  qcheck.from_weighted_generators(#(2, qcheck.return(Note)), [
    #(
      3,
      qcheck.generic_list(id, qcheck.bounded_int(0, 3))
        |> qcheck.map(Calls),
    ),
    // `z` is a call no row makes.
    #(
      4,
      qcheck.from_weighted_generators(#(6, id), [#(1, qcheck.return("z"))])
        |> qcheck.map(Result),
    ),
  ])
}

fn transcript_generator() -> qcheck.Generator(List(types.Input)) {
  qcheck.generic_list(row_generator(), qcheck.bounded_int(0, 14))
  |> qcheck.map(fn(rows) {
    list.index_map(rows, fn(row, index) {
      let label = int.to_string(index)
      case row {
        Note -> note(label)
        Calls(ids) -> labelled_calls(label, ids)
        Result(id) -> types.ToolOutput(id, label, [])
      }
    })
  })
}

// The model ------------------------------------------------------------------

/// A transcript cut into what pairing treats as a unit: a run of provider
/// items with the results that answer its calls, a plain row, or a result no
/// earlier call made.
type Segment {
  Block(
    items: List(types.Input),
    calls: List(String),
    answers: List(#(String, types.Input)),
    joinable: Bool,
  )
  Plain(types.Input)
  Orphan
}

/// Segments, newest first. A result answers the newest block that made its
/// call. Right after that block it stays in place and ends the block; later
/// it moves back to the block, and still ends the block before it: provider
/// items on either side of it came from different responses.
fn segments(inputs: List(types.Input)) -> List(Segment) {
  list.fold(inputs, [], fn(segments, input) {
    case input, segments {
      types.Replay(_), [Block(items, ids, answers, True), ..rest] -> [
        Block(list.append(items, [input]), add_calls(ids, input), answers, True),
        ..rest
      ]
      types.Replay(_), _ -> [
        Block([input], add_calls([], input), [], True),
        ..segments
      ]
      types.ToolOutput(id, _, _), [Block(items, ids, answers, _), ..rest] ->
        case list.contains(ids, id) {
          True -> [
            Block(items, ids, list.append(answers, [#(id, input)]), False),
            ..rest
          ]
          False -> late(segments, id, input)
        }
      types.ToolOutput(id, _, _), _ -> late(segments, id, input)
      _, _ -> [Plain(input), ..segments]
    }
  })
}

/// `segments` with a result that does not follow its block given to the
/// newest block that made its call, or an orphan pushed when none did.
fn late(
  segments: List(Segment),
  id: String,
  input: types.Input,
) -> List(Segment) {
  let #(newer, rest) =
    list.split_while(segments, fn(segment) {
      case segment {
        Block(_, ids, _, _) -> !list.contains(ids, id)
        _ -> True
      }
    })
  case rest {
    [Block(items, ids, answers, joinable), ..older] ->
      list.append(newer, [
        Block(items, ids, list.append(answers, [#(id, input)]), joinable),
        ..older
      ])
      |> end_newest_block
    _ -> [Orphan, ..segments]
  }
}

fn end_newest_block(segments: List(Segment)) -> List(Segment) {
  case segments {
    [Block(items, ids, answers, _), ..rest] -> [
      Block(items, ids, answers, False),
      ..rest
    ]
    _ -> segments
  }
}

fn add_calls(ids: List(String), input: types.Input) -> List(String) {
  list.fold(message_content.calls(input), ids, fn(ids, call) {
    case list.contains(ids, call.id) {
      True -> ids
      False -> list.append(ids, [call.id])
    }
  })
}

/// The documented pairing: each block is followed by the first answer to
/// each of its calls, in the order they arrived, then a placeholder for each
/// call nothing answered; plain rows keep their order and every other result
/// is dropped.
fn model_pair(inputs: List(types.Input)) -> List(types.Input) {
  segments(inputs)
  |> list.reverse
  |> list.flat_map(fn(segment) {
    case segment {
      Plain(input) -> [input]
      Orphan -> []
      Block(items, ids, answers, _) -> {
        let #(results, answered) =
          list.fold(answers, #([], []), fn(acc, answer) {
            let #(results, answered) = acc
            case list.contains(answered, answer.0) {
              True -> acc
              False -> #([answer.1, ..results], [answer.0, ..answered])
            }
          })
        let placeholders =
          list.filter_map(ids, fn(id) {
            case list.contains(answered, id) {
              True -> Error(Nil)
              False ->
                Ok(types.ToolOutput(id, tool_results.unpaired_result, []))
            }
          })
        list.flatten([items, list.reverse(results), placeholders])
      }
    }
  })
}

/// What a provider checks on a request: every run of provider items is
/// followed by exactly one result per call it made, and no result stands
/// anywhere else.
fn providers_accept(inputs: List(types.Input)) -> Bool {
  let #(ok, open, _) =
    list.fold(inputs, #(True, [], False), fn(state, input) {
      let #(ok, open, in_block) = state
      case input {
        types.Replay(_) ->
          case in_block {
            True -> #(ok, add_calls(open, input), True)
            False -> #(ok && open == [], add_calls([], input), True)
          }
        types.ToolOutput(id, _, _) -> #(
          ok && list.contains(open, id),
          list.filter(open, fn(o) { o != id }),
          False,
        )
        _ -> #(ok && open == [], [], False)
      }
    })
  ok && open == []
}

/// The calls no later result answers, oldest first, each id once.
fn model_unanswered(inputs: List(types.Input)) -> List(String) {
  list.fold(inputs, [], fn(open, input) {
    case input {
      types.Replay(_) ->
        list.fold(message_content.calls(input), open, fn(open, call) {
          list.append(list.filter(open, fn(id) { id != call.id }), [call.id])
        })
      types.ToolOutput(id, _, _) -> list.filter(open, fn(open) { open != id })
      _ -> open
    }
  })
}

pub fn pairing_matches_the_documented_model_test() -> Nil {
  use inputs <- albedo_property.run(400, transcript_generator())
  let paired = tool_results.pair(inputs)
  paired |> should.equal(model_pair(inputs))
  providers_accept(paired) |> should.be_true
  tool_results.pair(paired) |> should.equal(paired)
  tool_results.settle(paired, fn(input) { input }) |> should.equal(paired)
  tool_results.unanswered(inputs)
  |> list.map(fn(call) { call.id })
  |> should.equal(model_unanswered(inputs))
}

/// Settling moves results and nothing else: the same rows come back, plain
/// rows and provider items keep their order, and a transcript already in
/// order is returned as it is.
pub fn settling_only_moves_results_test() -> Nil {
  use inputs <- albedo_property.run(400, transcript_generator())
  let settled = tool_results.settle(inputs, fn(input) { input })
  list.sort(settled, compare_rows)
  |> should.equal(list.sort(inputs, compare_rows))
  list.filter(settled, not_result)
  |> should.equal(list.filter(inputs, not_result))
  tool_results.settle(settled, fn(input) { input }) |> should.equal(settled)
}

fn not_result(input: types.Input) -> Bool {
  case input {
    types.ToolOutput(..) -> False
    _ -> True
  }
}

fn compare_rows(a: types.Input, b: types.Input) -> order.Order {
  string.compare(string.inspect(a), string.inspect(b))
}

/// The generator builds the interactions pairing has to handle often enough
/// for the gate's budget to see them.
pub fn the_generator_builds_late_repeated_and_orphan_results_test() -> Nil {
  let cases = qcheck.generate(transcript_generator(), 400, qcheck.seed(1)).0
  let count = fn(check) { list.count(cases, check) }
  let late =
    count(fn(inputs) { tool_results.settle(inputs, fn(i) { i }) != inputs })
  let reused = count(has_reused)
  let dropped =
    count(fn(inputs) {
      list.count(tool_results.pair(inputs), fn(i) { !not_result(i) })
      < list.count(inputs, fn(i) { !not_result(i) })
    })
  let placeholders = count(has_placeholders)
  list.each([late, reused, dropped, placeholders], fn(n) {
    { n >= 40 } |> should.be_true
  })
}

fn has_reused(inputs: List(types.Input)) -> Bool {
  list.count(segments(inputs), fn(segment) {
    case segment {
      Block(_, ids, _, _) -> list.contains(ids, "a")
      _ -> False
    }
  })
  >= 2
}

fn has_placeholders(inputs: List(types.Input)) -> Bool {
  list.any(tool_results.pair(inputs), fn(input) {
    case input {
      types.ToolOutput(_, text, _) -> text == tool_results.unpaired_result
      _ -> False
    }
  })
}
