//// How a turn's requests are sized from what earlier replies reported,
//// against a model that keeps the inputs a measured request carried as a
//// list, over generated sequences of sends (with and without usage),
//// appended tool results, rewritten and folded history, and counted
//// requests. Catches a measurement used for a request that no longer starts
//// with what was measured (a compaction or a rewritten input), new tool
//// results left out of the size, a stale measurement kept after a reply
//// without usage, and a provider count that does not win. These decided the
//// provider-usage e2e scenarios; the loop keeps only their wiring.

import albedo/agent/model_loop/measured
import albedo_model as types
import albedo_model/size
import albedo_property
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleeunit/should
import qcheck

type Op {
  /// The request goes out with the history; its reply adds `replies`
  /// provider items and reports `usage` total tokens, or nothing.
  Send(usage: Option(Int), replies: Int)
  /// Tool results or a prompt arrive after the reply.
  Append(count: Int)
  /// The projection rewrites history input `at` (an elided image, a
  /// repaired replay).
  Rewrite(at: Int)
  /// A compaction replaces all but the newest `kept` inputs with a summary.
  Fold(kept: Int)
  /// The route counts this request at `tokens`.
  Count(tokens: Int)
}

fn op_generator() -> qcheck.Generator(Op) {
  qcheck.from_weighted_generators(
    #(3, {
      use usage <- qcheck.bind(qcheck.option_from(qcheck.bounded_int(1, 900)))
      use replies <- qcheck.map(qcheck.bounded_int(0, 2))
      Send(usage, replies)
    }),
    [
      #(3, qcheck.map(qcheck.bounded_int(1, 3), Append)),
      #(1, qcheck.map(qcheck.bounded_int(0, 8), Rewrite)),
      #(1, qcheck.map(qcheck.bounded_int(0, 3), Fold)),
      #(1, qcheck.map(qcheck.bounded_int(1, 900), Count)),
    ],
  )
}

/// The session's projected history, and what the last measured request
/// carried with the total its reply reported.
type Model {
  Model(
    history: List(types.Input),
    measured: Option(#(List(types.Input), Int)),
    reported: Option(measured.ReportedUsage),
    next: Int,
  )
}

/// A crude estimate the model can add up: ten tokens an input.
fn estimate(inputs: List(types.Input)) -> size.Size {
  size.Estimated(10 * list.length(inputs), size.Calibrated(1000))
}

fn fresh(
  model: Model,
  prefix: String,
  count: Int,
) -> #(List(types.Input), Int) {
  #(
    list.repeat(Nil, count)
      |> list.index_map(fn(_, index) {
        types.User(prefix <> int.to_string(model.next + index))
      }),
    model.next + count,
  )
}

/// What the request with `history` should weigh, worked out from the lists.
fn expected(model: Model, counted: Option(Int)) -> Int {
  case counted, model.measured {
    Some(tokens), _ -> tokens
    None, Some(#(carried, tokens)) ->
      case list.take(model.history, list.length(carried)) == carried {
        True ->
          tokens + 10 * { list.length(model.history) - list.length(carried) }
        False -> 10 * list.length(model.history) + 5
      }
    None, None -> 10 * list.length(model.history) + 5
  }
}

fn sized(model: Model, counted: Option(Int)) -> size.Total {
  measured.request_size(
    counted,
    model.reported,
    model.history,
    estimate,
    // The whole request: its history and five tokens of prompt and tools.
    fn() {
      size.Estimated(10 * list.length(model.history) + 5, size.Calibrated(1000))
    },
  )
}

fn step(model: Model, op: Op) -> Model {
  case op {
    Send(usage, replies) -> {
      let #(reply, next) = fresh(model, "reply ", replies)
      let sent = list.append(model.history, reply)
      Model(
        history: sent,
        measured: option.map(usage, fn(tokens) { #(sent, tokens) }),
        reported: measured.of_reply(
          option.map(usage, fn(tokens) {
            types.Usage(tokens - 1, 1, None, None, None, None, None)
          }),
          sent,
        ),
        next:,
      )
    }
    Append(count) -> {
      let #(added, next) = fresh(model, "result ", count)
      Model(..model, history: list.append(model.history, added), next:)
    }
    Rewrite(at) ->
      case list.length(model.history) {
        0 -> model
        length -> {
          let at = at % length
          let history =
            list.index_map(model.history, fn(input, index) {
              case index == at {
                True -> types.User("rewritten " <> int.to_string(model.next))
                False -> input
              }
            })
          Model(..model, history:, next: model.next + 1)
        }
      }
    Fold(kept) -> {
      let tail =
        list.drop(model.history, int.max(0, list.length(model.history) - kept))
      Model(
        ..model,
        history: [types.User("summary " <> int.to_string(model.next)), ..tail],
        next: model.next + 1,
      )
    }
    Count(_) -> model
  }
}

pub fn requests_are_sized_by_what_still_measures_them_test() -> Nil {
  use ops <- albedo_property.run(
    300,
    qcheck.generic_list(op_generator(), qcheck.bounded_int(1, 12)),
  )
  list.fold(ops, Model([], None, None, 0), fn(model, op) {
    let model = step(model, op)
    let counted = case op {
      Count(tokens) -> Some(tokens)
      _ -> None
    }
    let total = sized(model, counted)
    size.total_tokens(total) |> should.equal(expected(model, counted))
    // Whatever the provider counted or reported is said to be measured.
    { total.measured > 0 }
    |> should.equal(
      counted != None
      || case model.measured {
        Some(#(carried, _)) ->
          list.take(model.history, list.length(carried)) == carried
        None -> False
      },
    )
    total.counted |> should.equal(counted != None)
    model
  })
  Nil
}
