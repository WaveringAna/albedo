//// E2E cannot hold an old owner's cleanup behind a replacement publication.
//// Control owner publications and suspend the real progress monitor to
//// verify reads remain safe even before queued death cleanup runs.

import albedo/platform/bus/bus_queues
import albedo_clock
import albedo_process/registry.{type Registry}
import albedo_protect
import albedo_sdk/session_control
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/option.{None, Some}

type Command {
  Start
  Idle(reply: Subject(Nil))
  Stop
}

@external(erlang, "erlang", "trace")
fn trace(pid: Pid, on: Bool, flags: List(Dynamic)) -> Int

@external(erlang, "erlang", "suspend_process")
fn suspend(pid: Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume(pid: Pid) -> Bool

@external(erlang, "ets", "lookup")
fn ets_lookup(table: Atom, key: String) -> List(#(String, #(Pid, Dynamic)))

fn running_rows(session: String) -> List(#(String, Pid)) {
  case ets_lookup(atom.create("albedo_running"), session) {
    [#(id, #(pid, _))] -> [#(id, pid)]
    [] -> []
    _ -> panic as "more than one running owner"
  }
}

fn progress() -> Registry(String, #(Pid, Dynamic)) {
  registry.new(atom.create("albedo_session_progress"))
}

/// An owner of `session` that marks it running, and the progress monitor
/// registering it spawned.
fn owner(session: String) -> #(Pid, Subject(Command), Pid) {
  // Initialise detached tables before tracing, leaving only the progress
  // monitor as a spawned child of the registering owner.
  bus_queues.mark_running("warmup", True)
  bus_queues.mark_running("warmup", False)
  registry.register(progress(), "warmup", #(process.self(), dynamic.nil()))
  registry.forget(progress(), "warmup")
  let mailbox = process.new_subject()
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let commands = process.new_subject()
      process.send(mailbox, commands)
      let assert Ok(Start) = process.receive(commands, 5000)
      bus_queues.register_owner(session, process.self(), fn(_) { Nil })
      bus_queues.mark_running(session, True)
      process.send(ready, Nil)
      owner_loop(session, commands)
    })
  let assert Ok(commands) = process.receive(mailbox, 5000)
  let _ =
    trace(pid, True, [
      atom.to_dynamic(atom.create("procs")),
      to_dynamic(#(atom.create("tracer"), process.self())),
    ])
  process.send(commands, Start)
  let spawned =
    process.new_selector()
    |> process.select_record(atom.create("trace"), 4, fn(message) {
      decode.run(message, {
        use kind <- decode.field(2, atom.decoder())
        use child <- decode.field(3, decode.dynamic)
        decode.success(#(atom.to_string(kind), child))
      })
    })
  let assert Ok(Ok(#("spawn", child))) = process.selector_receive(spawned, 5000)
    as "the progress monitor was not spawned"
  let assert Ok(Nil) = process.receive(ready, 5000)
  let _ = trace(pid, False, [atom.to_dynamic(atom.create("procs"))])
  #(pid, commands, unsafe_pid(child))
}

@external(erlang, "gleam@function", "identity")
fn unsafe_pid(value: Dynamic) -> Pid

@external(erlang, "gleam@function", "identity")
fn to_dynamic(value: a) -> Dynamic

fn owner_loop(session: String, commands: Subject(Command)) -> Nil {
  case process.receive_forever(commands) {
    Idle(reply) -> {
      bus_queues.mark_running(session, False)
      process.send(reply, Nil)
      owner_loop(session, commands)
    }
    Start -> owner_loop(session, commands)
    Stop -> Nil
  }
}

fn await_down(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
    as "a process did not exit"
  Nil
}

fn stop(owner: #(Pid, Subject(Command), Pid)) -> Nil {
  process.send(owner.1, Stop)
  await_down(owner.0)
}

fn unique() -> String {
  "running-" <> int.to_string(int.random(1_000_000_000))
}

pub fn old_owner_cleanup_preserves_replacement_test() -> Nil {
  let session = unique()
  bus_queues.mark_running(session, True)
  let status = session_control.RetryStatus(2, "connection error", 0)
  let until = albedo_clock.monotonic_ms() + 60_000
  bus_queues.mark_retrying(session, status, until)
  assert bus_queues.turn_status(session) == #(True, Some(status))
  let previous = owner(session)
  let replacement = owner(session)
  bus_queues.mark_retrying(session, status, until)
  assert bus_queues.turn_status(session) == #(True, None)
  albedo_protect.finally(
    fn() {
      let idle = process.new_subject()
      process.send(previous.1, Idle(idle))
      let assert Ok(Nil) = process.receive(idle, 5000)
      assert running_rows(session) == [#(session, replacement.0)]
      bus_queues.forget(session, previous.0)
      assert bus_queues.running(session)
      stop(previous)
      await_down(previous.2)
      assert running_rows(session) == [#(session, replacement.0)]
      let assert Ok(#(published, _)) = registry.lookup(progress(), session)
      assert published == replacement.0
    },
    fn() {
      stop(replacement)
      await_down(replacement.2)
    },
  )
  assert running_rows(session) == []
}

pub fn dead_owner_reads_idle_before_monitor_removes_record_test() -> Nil {
  let session = unique()
  let held = owner(session)
  let watcher = held.2
  let _ = suspend(watcher)
  albedo_protect.finally(
    fn() {
      assert bus_queues.running(session)
      stop(held)
      assert running_rows(session) == [#(session, held.0)]
      assert !bus_queues.running(session)
    },
    fn() {
      let _ = resume(watcher)
      await_down(watcher)
    },
  )
  assert running_rows(session) == []
  assert registry.lookup(progress(), session) == Error(Nil)
}
