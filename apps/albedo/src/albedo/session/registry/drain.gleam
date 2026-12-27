//// The daemon's shutdown drain: its steps run in order in their own
//// process, bounded by one deadline, and the drain ends in one halt whatever
//// the steps do.

import albedo_clock
import albedo_process
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/string

/// How long before the drain's deadline a step's own wait must end.
pub const step_margin_ms = 250

type DrainEvent {
  StepStarted(String)
  StepDone(String, Int)
  DrainDown(process.ExitReason)
}

/// Run `drain` in its own process, then call `halt` once with the drain's
/// line: the steps it finished in order with their times, or the step still
/// running at the deadline, or the one that failed. The daemon's halt logs
/// the line and stops the VM, so a stuck step costs at most the deadline:
/// kernels outlive a daemon that stops hard, and the transcript is already
/// durable. `drain` runs its steps through the function it is given, which
/// names each one, and gets the drain's monotonic deadline: a step that
/// waits on its own deadline derives it from that one, ending at least
/// `step_margin_ms` earlier so the drain hears how the step ended.
pub fn within(
  deadline_ms: Int,
  halt: fn(String) -> Nil,
  drain: fn(fn(String, fn() -> Nil) -> Nil, Int) -> Nil,
) -> Nil {
  let deadline = albedo_clock.monotonic_ms() + deadline_ms
  let events = process.new_subject()
  let ready = process.new_subject()
  let worker =
    process.spawn_unlinked(fn() {
      // Nothing runs until the caller monitors this process: a drain that
      // ended first would read as a process already gone (`noproc`), a
      // failed drain, rather than a finished one.
      let go = process.new_subject()
      process.send(ready, go)
      process.receive_forever(go)
      drain(
        fn(name, run) {
          process.send(events, StepStarted(name))
          let began = albedo_clock.monotonic_ms()
          run()
          process.send(
            events,
            StepDone(name, albedo_clock.monotonic_ms() - began),
          )
        },
        deadline,
      )
    })
  let monitor = process.monitor(worker)
  process.send(process.receive_forever(ready), Nil)
  let selector =
    process.new_selector()
    |> process.select(events)
    |> process.select_specific_monitor(monitor, fn(down) {
      DrainDown(down.reason)
    })
  halt(await_drain(selector, deadline, deadline_ms, "starting", []))
}

/// The line the log keeps about this drain.
fn await_drain(
  selector: process.Selector(DrainEvent),
  deadline: Int,
  deadline_ms: Int,
  current: String,
  done: List(String),
) -> String {
  let left = int.max(0, deadline - albedo_clock.monotonic_ms())
  case process.selector_receive(selector, left) {
    Ok(StepStarted(name)) ->
      await_drain(selector, deadline, deadline_ms, name, done)
    Ok(StepDone(name, ms)) ->
      await_drain(selector, deadline, deadline_ms, "past " <> name, [
        name <> " " <> int.to_string(ms) <> " ms",
        ..done
      ])
    Ok(DrainDown(process.Normal)) ->
      "shutdown: " <> string.join(list.reverse(done), ", ")
    Ok(DrainDown(reason)) ->
      "shutdown: "
      <> current
      <> " failed ("
      <> albedo_process.describe_exit_reason(reason)
      <> "); stopping without it"
    Error(Nil) ->
      "shutdown: still "
      <> current
      <> " at the "
      <> int.to_string(deadline_ms)
      <> " ms deadline; stopping without it"
  }
}
