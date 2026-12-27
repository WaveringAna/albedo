//// An import's worker is one process per transfer, so a wake that lands
//// while it is still on its last step cannot be seen by E2E without
//// holding that step.

import albedo/records/transfer/transfer_files
import albedo_property/poll
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int

@external(erlang, "global", "whereis_name")
fn global_whereis(name: #(Atom, String)) -> Dynamic

fn registered(key: String) -> Bool {
  global_whereis(#(atom.create("albedo_transfer"), key))
  != atom.to_dynamic(atom.create("undefined"))
}

fn wait_unregistered(key: String, tries: Int) -> Bool {
  poll.eventually(tries * 20, 20, fn() { !registered(key) })
}

pub fn a_wake_during_the_last_step_runs_the_work_again_test() -> Nil {
  let steps: Subject(#(Pid, Subject(Nil))) = process.new_subject()
  let key = int.to_string(int.random(1_000_000_000))
  let work = fn() {
    let release = process.new_subject()
    process.send(steps, #(process.self(), release))
    let assert Ok(Nil) = process.receive(release, 10_000)
    Nil
  }
  assert transfer_files.run_once(key, work)
  let assert Ok(#(first, release_first)) = process.receive(steps, 5000)
  // The state a wake wrote is not read by a step already past its read.
  assert !transfer_files.run_once(key, work)
  let monitor = process.monitor(first)
  process.send(release_first, Nil)
  let assert Ok(#(_, release_second)) = process.receive(steps, 5000)
    as "the wake was lost"
  process.send(release_second, Nil)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  assert wait_unregistered(key, 50)
}
