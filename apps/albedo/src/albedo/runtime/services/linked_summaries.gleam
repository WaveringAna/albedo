//// What each recipient of a links note hears about the workspaces that
//// joined its link group (`extension.Daemon.linked_summaries`). One runtime
//// read answers the `LinkedSummaryPlugin`s active in every recipient's
//// loaded composition, and they run here, outside the runtime actor.
////
//// A plugin is extension code that may read a slow filesystem, start a
//// linked process, or crash, so the plugins of one batch run side by side
//// under a guardian. The caller starts the guardian unlinked and monitors
//// it. The guardian traps exits and starts each plugin on a helper linked
//// to itself, so a helper's crash, or a linked child's that takes the
//// helper down, reaches only the guardian, which records that plugin's
//// failure. The guardian forwards each answer as it arrives. When the
//// collection deadline passes, the caller kills the guardian, and its
//// helpers die with it through their links; the caller, which only
//// monitors it, is untouched. When the caller stops first, such as a
//// request handler whose client went away, the guardian sees it go and
//// kills itself, taking its helpers with it. No helper outlives the batch.
//// The links extension posts each note after this answers, whatever a
//// plugin did.

import albedo/runtime
import albedo_clock
import albedo_env/log
import albedo_process
import albedo_protect
import albedo_sdk/extension.{type LinkedRecipient}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option
import gleam/result

/// How long the daemon collects every recipient's answers, once the runtime
/// has said which plugins apply: a collection deadline, not a bound on the
/// whole call.
pub const deadline_ms = 2000

/// Each recipient's summaries, by session, collected for at most
/// `within_ms` after the runtime answers which plugins apply. A recipient
/// whose runtime read fails hears nothing, and a plugin that fails or
/// misses the deadline is logged and left out. An empty answer is dropped.
pub fn answer(
  host: runtime.Runtime,
  recipients: List(LinkedRecipient),
  within_ms: Int,
) -> Dict(String, List(String)) {
  let heard =
    dict.from_list(
      list.map(recipients, fn(recipient) { #(recipient.session, []) }),
    )
  let ids = list.map(recipients, fn(recipient) { recipient.session })
  case runtime.linked_summaries(host, ids, within_ms) {
    Error(reason) -> {
      log.warning("linked summaries unavailable: " <> reason)
      heard
    }
    Ok(found) -> {
      let tasks = list.flat_map(recipients, recipient_tasks(found, _))
      run_all(tasks, within_ms)
      |> list.fold(heard, fn(heard, answered) {
        let #(session, text) = answered
        dict.upsert(heard, session, append(_, text))
      })
    }
  }
}

fn recipient_tasks(
  found: List(#(String, List(fn(List(String)) -> String))),
  recipient: LinkedRecipient,
) -> List(#(String, fn() -> String)) {
  list.key_find(found, recipient.session)
  |> result.unwrap([])
  |> list.map(fn(summary) {
    #(recipient.session, fn() { summary(recipient.joined) })
  })
}

fn append(texts: option.Option(List(String)), text: String) -> List(String) {
  list.append(option.unwrap(texts, []), [text])
}

type Answer =
  #(Int, Result(String, String))

/// Runs every task under one guardian and collects the non-empty answers, in
/// task order, until all have answered or failed, or `within_ms` passes.
fn run_all(
  tasks: List(#(String, fn() -> String)),
  within_ms: Int,
) -> List(#(String, String)) {
  let deadline = albedo_clock.monotonic_ms() + within_ms
  let answers: Subject(Answer) = process.new_subject()
  let caller = process.self()
  let runs = list.map(tasks, fn(task) { task.1 })
  let guardian = process.spawn_unlinked(fn() { guard(caller, runs, answers) })
  let watched = process.monitor(guardian)
  let received =
    collect(answers, watched, list.length(tasks), deadline, dict.new())
  // A guardian still running holds a helper past the deadline: killing it
  // kills its linked helpers. One that already finished ignores the kill.
  albedo_process.unlink_and_kill(guardian)
  process.demonitor_process(watched)
  list.index_map(tasks, fn(task, index) { #(index, task.0) })
  |> list.filter_map(fn(task) {
    let #(index, session) = task
    case dict.get(received, index) {
      Ok(Ok("")) -> Error(Nil)
      Ok(Ok(text)) -> Ok(#(session, text))
      Ok(Error(reason)) -> {
        log.warning(
          "a linked summary for session "
          <> session
          <> " failed, so its note goes without it: "
          <> reason,
        )
        Error(Nil)
      }
      Error(Nil) -> {
        log.warning(
          "a linked summary for session "
          <> session
          <> " did not answer within "
          <> int.to_string(within_ms)
          <> " ms, so its note goes without it",
        )
        Error(Nil)
      }
    }
  })
}

/// Answers until all `left` have arrived, the deadline passes, or the
/// guardian is gone.
fn collect(
  answers: Subject(Answer),
  watched: process.Monitor,
  left: Int,
  deadline: Int,
  received: Dict(Int, Result(String, String)),
) -> Dict(Int, Result(String, String)) {
  case left {
    0 -> received
    _ -> {
      let wait = int.max(0, deadline - albedo_clock.monotonic_ms())
      let next =
        process.new_selector()
        |> process.select_map(answers, Ok)
        |> process.select_specific_monitor(watched, fn(_) { Error(Nil) })
        |> process.selector_receive(wait)
      case next {
        Ok(Ok(#(index, outcome))) ->
          collect(
            answers,
            watched,
            left - 1,
            deadline,
            dict.insert(received, index, outcome),
          )
        _ -> received
      }
    }
  }
}

/// The guardian of one batch: starts each run on a helper linked to it,
/// forwards every answer or failure to the caller, and ends with the batch,
/// or kills itself, and so its helpers, when the caller stops.
fn guard(
  caller: Pid,
  runs: List(fn() -> String),
  answers: Subject(Answer),
) -> Nil {
  process.trap_exits(True)
  let caller_gone = process.monitor(caller)
  let results = process.new_subject()
  let helpers =
    list.index_map(runs, fn(run, index) {
      #(
        process.spawn(fn() { process.send(results, #(index, Ok(run()))) }),
        index,
      )
    })
    |> dict.from_list
  let selector =
    process.new_selector()
    |> process.select_map(results, Answered)
    |> process.select_trapped_exits(Exited)
    |> process.select_specific_monitor(caller_gone, fn(_) { CallerGone })
  watch(selector, helpers, answers)
}

type Event {
  Answered(Answer)
  Exited(process.ExitMessage)
  CallerGone
}

/// `helpers` are the ones that have not answered yet, by pid. A helper sends
/// its answer before it exits, so its normal exit always follows it.
fn watch(
  selector: process.Selector(Event),
  helpers: Dict(Pid, Int),
  answers: Subject(Answer),
) -> Nil {
  use <- bool.guard(when: dict.is_empty(helpers), return: Nil)
  case process.selector_receive_forever(selector) {
    Answered(#(index, outcome)) -> {
      process.send(answers, #(index, outcome))
      watch(
        selector,
        dict.filter(helpers, fn(_, waiting) { waiting != index }),
        answers,
      )
    }
    Exited(process.ExitMessage(pid, reason)) ->
      case dict.get(helpers, pid), reason {
        Ok(index), process.Abnormal(cause) -> {
          process.send(answers, #(index, Error(albedo_protect.describe(cause))))
          watch(selector, dict.delete(helpers, pid), answers)
        }
        Ok(index), process.Killed -> {
          process.send(answers, #(index, Error("killed")))
          watch(selector, dict.delete(helpers, pid), answers)
        }
        _, _ -> watch(selector, helpers, answers)
      }
    CallerGone -> {
      albedo_process.kill_self()
    }
  }
}
