//// Notices a model repeating itself: consecutive steps of a turn that call
//// the same kernel bindings with nearly the same cell code. Each step only
//// compares with the one before it, so a turn keeps one step and a count.
//// See robot-docs/sessions.md, "Repeating steps".

import albedo/agent/model_loop/similarity
import albedo/platform/settings/repetition.{type Settings}
import albedo_bytes/scalars
import albedo_sdk/settings
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// A python cell one step ran: its code and the bindings its trace says it
/// called.
pub type Cell {
  Cell(code: String, calls: List(String))
}

/// A run of `steps` repeating steps, all calling `calls`.
pub type Repeated {
  Repeated(steps: Int, calls: List(String))
}

pub opaque type Watch {
  Watch(settings: Option(Settings), last: Option(Step), streak: Int)
}

type Step {
  Step(calls: List(String), code: String)
}

/// A turn's watch before its first step; it reads the settings at that step.
pub fn new() -> Watch {
  Watch(None, None, 0)
}

/// A watch that uses `settings` instead of reading the saved ones.
pub fn with_settings(settings: Settings) -> Watch {
  Watch(Some(settings), None, 0)
}

/// Bindings that only wait for or read back earlier work: a step that calls
/// nothing else is waiting, not repeating, and ends a run.
const waiting = [
  "agents.self.children", "agents.self.siblings", "cells.info", "cells.list",
  "cells.read", "cells.trace", "mail.open", "output.list", "output.read",
]

/// How much of a step's code is compared, which bounds the comparison to
/// about 20 ms.
const compared = 8192

/// The watch after a step that ran `cells`, and the run it completed, if
/// any. Once a run is reported the count starts again, so a model that goes
/// on repeating hears about it once per `steps` steps.
pub fn step(watch: Watch, cells: List(Cell)) -> #(Watch, Option(Repeated)) {
  let found = option.lazy_unwrap(watch.settings, repetition.load)
  let reset = Watch(Some(found), None, 0)
  case found.steps, signature(cells) {
    settings.Unlimited, _ | _, None -> #(reset, None)
    settings.Limited(steps), Some(step) -> {
      let streak = case watch.last {
        Some(last) ->
          case last.calls == step.calls && similar(last, step, found) {
            True -> watch.streak + 1
            False -> 1
          }
        None -> 1
      }
      case streak >= steps {
        True -> #(reset, Some(Repeated(steps, step.calls)))
        False -> #(Watch(Some(found), Some(step), streak), None)
      }
    }
  }
}

/// What the model is told; the user sees the same note in the transcript.
pub fn note(repeated: Repeated) -> String {
  "Your last "
  <> int.to_string(repeated.steps)
  <> " steps called the same bindings ("
  <> string.join(repeated.calls, ", ")
  <> ") with nearly the same code each time, so you may be repeating yourself. "
  <> "Check whether the last results changed anything; if they did not, try a different approach, "
  <> "or stop and say what is blocking you."
}

/// A step's bindings and code, or `None` when its cells called no binding
/// that does more than wait.
fn signature(cells: List(Cell)) -> Option(Step) {
  let calls =
    list.flat_map(cells, fn(cell) { cell.calls })
    |> list.unique
    |> list.sort(string.compare)
  case calls == [] || list.all(calls, list.contains(waiting, _)) {
    True -> None
    False -> {
      let code =
        list.map(cells, fn(cell) { cell.code })
        |> string.join("\n")
        |> scalars.take(compared)
      Some(Step(calls, code))
    }
  }
}

fn similar(last: Step, step: Step, found: Settings) -> Bool {
  similarity.at_least(
    last.code,
    step.code,
    int.to_float(found.similarity) /. 100.0,
  )
}
