//// Repetition detection over a turn's steps (`repetition.step`).
////
//// Defects: a run that never reports, a report one step early or late, a
//// streak that survives a step with different bindings, different code, or
//// only waiting, and a run that keeps reporting on every step after the
//// first report. The rule is the module's documentation, written as a model:
//// a run counts consecutive steps that call the same bindings (other than
//// the waiting ones) with code at least `similarity` percent alike, and is
//// reported, then restarted, at every `steps`-th step. Code variants are
//// either identical or share no scalar, so the model needs no ratio. Whether
//// the ratio itself matches difflib is the `similarity` contract.

import albedo/agent/model_loop/repetition.{Cell, Repeated}
import albedo/platform/settings/repetition as repetition_settings
import albedo_property
import albedo_sdk/settings
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

const waiting = ["cells.read", "output.read"]

fn cell() -> Generator(repetition.Cell) {
  let calls =
    qcheck.generic_list(
      qcheck.from_generators(qcheck.return("files.find"), [
        qcheck.return("shell.run"),
        qcheck.return("cells.read"),
        qcheck.return("output.read"),
      ]),
      qcheck.bounded_int(0, 2),
    )
  // Code that is identical within a variant and shares no scalar but a space
  // across them.
  let code =
    qcheck.from_generators(qcheck.return("aaaa bbbb aaaa"), [
      qcheck.return("xyzxyz qqq"),
      qcheck.return("1234 5678 90"),
    ])
  qcheck.map2(code, calls, Cell)
}

/// Steps of one or two cells, so a step's bindings and code are the union of
/// its cells'. Most steps repeat the one before, so runs reach the limit and
/// pass it.
fn steps() -> Generator(List(List(repetition.Cell))) {
  let fresh =
    qcheck.from_weighted_generators(#(4, qcheck.map(cell(), list.wrap)), [
      #(1, qcheck.generic_list(cell(), qcheck.bounded_int(0, 2))),
    ])
  let choice =
    qcheck.from_weighted_generators(#(3, qcheck.return(None)), [
      #(1, qcheck.map(fresh, Some)),
    ])
  use choices <- qcheck.map(qcheck.generic_list(
    choice,
    qcheck.bounded_int(0, 30),
  ))
  let #(steps, _) =
    list.fold(choices, #([], []), fn(state, choice) {
      let #(steps, previous) = state
      let step = option.unwrap(choice, previous)
      #([step, ..steps], step)
    })
  list.reverse(steps)
}

/// A step's signature as the documentation states it: its distinct bindings,
/// sorted, and its code, or nothing when it only waits.
fn signature(cells: List(repetition.Cell)) -> Option(#(List(String), String)) {
  let calls =
    list.flat_map(cells, fn(cell) { cell.calls })
    |> list.unique
    |> list.sort(string.compare)
  case list.any(calls, fn(call) { !list.contains(waiting, call) }) {
    False -> None
    True ->
      Some(#(calls, string.join(list.map(cells, fn(cell) { cell.code }), "\n")))
  }
}

/// The reports the model expects after each step.
fn expected(
  steps: List(List(repetition.Cell)),
  limit: Int,
) -> List(Option(repetition.Repeated)) {
  let #(_, _, reports) =
    list.fold(steps, #(None, 0, []), fn(state, cells) {
      let #(last, run, reports) = state
      case signature(cells) {
        None -> #(None, 0, [None, ..reports])
        Some(step) -> {
          let run = case last == Some(step) {
            True -> run + 1
            False -> 1
          }
          case run == limit {
            True -> #(None, 0, [Some(Repeated(limit, step.0)), ..reports])
            False -> #(Some(step), run, [None, ..reports])
          }
        }
      }
    })
  list.reverse(reports)
}

pub fn repeats_are_reported_at_every_limit_test() -> Nil {
  let generator = qcheck.tuple2(steps(), qcheck.bounded_int(2, 4))
  use #(steps, limit) <- albedo_property.run(300, generator)
  let watch =
    repetition.with_settings(repetition_settings.Settings(
      settings.Limited(limit),
      80,
      settings.Unlimited,
    ))
  let #(_, reports) =
    list.fold(steps, #(watch, []), fn(state, cells) {
      let #(watch, reports) = state
      let #(watch, report) = repetition.step(watch, cells)
      #(watch, [report, ..reports])
    })
  assert list.reverse(reports) == expected(steps, limit)
}

/// An unlimited setting never reports.
pub fn an_unlimited_watch_never_reports_test() -> Nil {
  use steps <- albedo_property.run(50, steps())
  let watch =
    repetition.with_settings(repetition_settings.Settings(
      settings.Unlimited,
      80,
      settings.Unlimited,
    ))
  let _ =
    list.fold(steps, watch, fn(watch, cells) {
      let #(watch, report) = repetition.step(watch, cells)
      assert report == None
      watch
    })
  Nil
}
