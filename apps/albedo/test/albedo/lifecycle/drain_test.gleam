//// The shutdown drain ends in exactly one halt by its deadline, whatever its
//// steps do, and its log line says what happened: the steps it finished in
//// order, the step still running at the deadline, or the step that failed.
//// E2E reached this only through a daemon whose store was held locked.

import albedo/session/registry/drain
import albedo_clock
import albedo_property
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/string
import qcheck

type Step {
  Finish
  Hang
  Crash
}

const deadline_ms = 150

/// How late a halt may come past the deadline on a loaded machine.
const slack_ms = 1000

fn steps() -> qcheck.Generator(List(Step)) {
  qcheck.generic_list(
    qcheck.from_weighted_generators(#(4, qcheck.return(Finish)), [
      #(1, qcheck.return(Hang)),
      #(1, qcheck.return(Crash)),
    ]),
    qcheck.bounded_int(0, 5),
  )
}

fn name(index: Int) -> String {
  "step " <> int.to_string(index)
}

/// The line the drain must end with, up to each finished step's time.
fn expected(steps: List(Step)) -> String {
  let indexed = list.index_map(steps, fn(step, index) { #(name(index), step) })
  case list.find(indexed, fn(step) { step.1 != Finish }) {
    Ok(#(name, Hang)) ->
      "shutdown: still "
      <> name
      <> " at the "
      <> int.to_string(deadline_ms)
      <> " ms deadline; stopping without it"
    Ok(#(name, _)) -> "shutdown: " <> name <> " failed ("
    Error(Nil) ->
      "shutdown: " <> string.join(list.map(indexed, fn(step) { step.0 }), ", ")
  }
}

/// A finished step's line without its times: "step 0 3 ms" reads "step 0".
fn without_times(line: String) -> String {
  case string.split_once(line, " failed (") {
    Ok(#(head, _)) -> head <> " failed ("
    Error(Nil) ->
      case string.contains(line, "deadline") {
        True -> line
        False ->
          string.split(line, ", ")
          |> list.map(fn(part) {
            string.split(part, " ")
            |> list.take(case string.starts_with(part, "shutdown: ") {
              True -> 3
              False -> 2
            })
            |> string.join(" ")
          })
          |> string.join(", ")
      }
  }
}

pub fn a_drain_halts_once_by_its_deadline_and_says_why_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  albedo_property.run(60, steps(), fn(steps) {
    let halts = process.new_subject()
    let began = albedo_clock.monotonic_ms()
    drain.within(deadline_ms, process.send(halts, _), fn(step, _ends) {
      list.index_map(steps, fn(kind, index) {
        step(name(index), fn() {
          case kind {
            Finish -> Nil
            // Held past the deadline until the drain abandons it.
            Hang -> process.sleep_forever()
            Crash -> panic as "the step failed"
          }
        })
      })
      Nil
    })
    let assert Ok(line) = process.receive(halts, deadline_ms + slack_ms)
      as "the drain never halted"
    let elapsed = albedo_clock.monotonic_ms() - began
    assert elapsed <= deadline_ms + slack_ms
    assert without_times(line) == expected(steps)
    // One halt only: it comes as the drain returns.
    assert process.receive(halts, 0) == Error(Nil)
  })
}

fn spin() -> Nil {
  spin()
}

@external(erlang, "erlang", "system_info")
fn system_info(item: atom.Atom) -> Int

/// A drain with nothing to do ends at once. Under load the worker ran to its
/// end before the caller monitored it, and the monitor's `noproc` read as a
/// failed drain: "shutdown: starting failed (noproc)". Busy processes on
/// every scheduler make that ordering common (about 1 in 3000 drains).
pub fn a_drain_that_ends_at_once_is_a_finished_drain_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let busy =
    list.repeat(Nil, system_info(atom.create("schedulers")) * 2)
    |> list.map(fn(_) { process.spawn_unlinked(spin) })
  let halts = process.new_subject()
  let failed =
    list.repeat(Nil, 20_000)
    |> list.filter(fn(_) {
      drain.within(deadline_ms, process.send(halts, _), fn(_, _) { Nil })
      process.receive(halts, 0) != Ok("shutdown: ")
    })
    |> list.length
  list.each(busy, process.kill)
  assert failed == 0
}
