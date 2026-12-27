//// A slow runtime or reader must not stall the session actor.
////
//// Defects: the actor waits synchronously on a held runtime (to release or
//// move a kernel, check its children before unloading, observe what is
//// loaded, or hear a late kernel announcement) or on a busy reader pool, and
//// stops answering reads; a reset or teardown queued behind the held
//// runtime is lost or overtaken by the next turn's open; capture loans
//// exhaust the actor's own reader pool and deadlock against a mutation; a
//// status read fails because the runtime took longer than the actor's call
//// deadline. `stall_support` holds the runtime with `sys:suspend` or
//// the store's readers with open snapshots and sends the session's internal
//// messages, on the in-process harness. Only an in-process test can hold
//// these owners at a chosen point.

import albedo/history/conversation
import albedo/runtime
import albedo/session
import albedo/session/session_activity
import albedo/session/session_configuration
import albedo/session/session_workspace
import albedo/session/stall_support as stall
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_property
import gleam/dynamic
import gleam/erlang/process.{type Pid}
import gleam/list
import gleam/string

fn runtime_pid(harness: h.Harness) -> Pid {
  let assert Ok(pid) = process.subject_owner(harness.host.subject)
  pid
}

pub fn an_awaited_observation_keeps_the_actor_responsive_test() -> Nil {
  let harness = h.start([], [])
  let pid = runtime_pid(harness)
  let outcome = process.new_subject()
  stall.suspend(pid)
  stall.start(harness.session, stall.Awaited, outcome)
  stall.wait_queued(pid, stall.ObserveLoaded)
  assert stall.responsive(harness.session)
  stall.resume(pid)
  assert process.receive(outcome, 20_000) == Ok("False")
  h.stop(harness)
}

pub fn a_late_kernel_announcement_does_not_query_the_runtime_test() -> Nil {
  let harness = h.start([], [])
  let pid = runtime_pid(harness)
  stall.suspend(pid)
  stall.announce(harness.session)
  let answered = stall.responsive(harness.session)
  stall.resume(pid)
  assert answered
  h.stop(harness)
}

pub fn a_capture_waiting_for_a_reader_keeps_the_actor_responsive_test() -> Nil {
  let harness = h.start([], [])
  let outcome = process.new_subject()
  // A first read loads what the actor keeps, as a client's first look does.
  let _ = h.session_summary(harness)
  let actor = harness.session
  let answered = {
    use <- stall.with_capture_held(runtime.ledger(harness.host))
    let caller =
      process.spawn(fn() { process.send(outcome, session.capture(actor)) })
    stall.wait_reader(caller)
    stall.responsive(actor)
  }
  assert answered
  let assert Ok(Ok(_)) = process.receive(outcome, 20_000)
  h.stop(harness)
}

/// Unloading asks the runtime whether each child still has jobs; that
/// question runs off the parent's actor.
pub fn unload_checks_children_without_blocking_the_parent_test() -> Nil {
  let harness = h.start([], [])
  let _ = h.child(harness, "worker")
  let pid = runtime_pid(harness)
  let outcome = process.new_subject()
  stall.suspend(pid)
  stall.start(harness.session, stall.Unload, outcome)
  stall.wait_queued(pid, stall.ObserveLoaded)
  let answered = stall.responsive(harness.session)
  stall.resume(pid)
  assert answered
  assert process.receive(outcome, 20_000) == Ok("True")
  h.stop(harness)
}

/// A move resets the session's kernel; an input admitted meanwhile waits for
/// the reset, and once it lands the actor sends itself the start of that
/// input's turn. A read answered in between must not call the session idle:
/// a client waiting for idle would take the input for done. The runtime is
/// held so the reset lands while the actor is suspended, with the read
/// queued right behind it.
pub fn a_read_between_a_reset_and_the_next_start_is_not_idle_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let harness =
    h.start([h.python("c1", "x = 1"), h.text("one"), h.text("two")], [])
  let _ = h.say(harness, "before move")
  h.idle(harness, 30_000)
  let destination = harness.workspace <> "/destination"
  let _ = make_dir(destination)
  let assert Ok(observed) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  let version =
    session_configuration.Version(
      observed.configuration.revision,
      observed.family.revision,
    )
  let runtime_pid = runtime_pid(harness)
  let assert Ok(session_pid) = process.subject_owner(harness.session)
  stall.suspend(runtime_pid)
  process.spawn(fn() {
    session.change_workspace(
      harness.session,
      session_workspace.Request(harness.id, version, destination),
    )
  })
  stall.wait_queued(runtime_pid, stall.Delete)
  let _ = h.say(harness, "after move")
  stall.suspend(session_pid)
  stall.resume(runtime_pid)
  let assert Ok(summary) =
    stall.summary_behind(harness.session, stall.WorkspaceReset)
  assert summary.status.phase != session_activity.Idle
  h.idle(harness, 30_000)
  h.stop(harness)
}

pub fn capture_loans_cannot_exhaust_the_actors_reader_pool_test_() -> albedo_property.Timed {
  use <- albedo_property.within(90)
  let harness = h.start([], [])
  stall.capture_lock_order(harness.session, harness.home)
  h.stop(harness)
}

/// A session without a kernel asks the runtime what is loaded. Asking from
/// the actor's own call made every read of the session fail once the runtime
/// took longer than that call's deadline, so the hold outlasts the deadline
/// a client's read waits.
pub fn status_reads_wait_out_a_busy_runtime_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = h.start([], [])
  let pid = runtime_pid(harness)
  let reads = process.new_subject()
  stall.suspend(pid)
  process.spawn(fn() {
    process.send(reads, #(
      "capture",
      result_ok(session.capture(harness.session)),
    ))
  })
  process.spawn(fn() {
    process.send(reads, #(
      "status",
      result_ok(session.status_read(harness.session)),
    ))
  })
  // nolint: albedo_test_sleep -- Hold stalled actor past session.read_timeout_ms to verify read timeout.
  process.sleep(session.read_timeout_ms + 1000)
  stall.resume(pid)
  let assert Ok(first) = process.receive(reads, 30_000)
  let assert Ok(second) = process.receive(reads, 30_000)
  assert first.1 && second.1
  h.stop(harness)
}

fn result_ok(result: Result(a, e)) -> Bool {
  case result {
    Ok(_) -> True
    Error(_) -> False
  }
}

fn held(harness: h.Harness) -> Result(runtime.Session, Nil) {
  list.key_find(runtime.held_kernels(harness.host), harness.id)
}

/// A release saves the namespace off the actor and queues the runtime's
/// reset behind a held runtime. The actor answers meanwhile, and a turn
/// admitted before the runtime resumes runs on a fresh kernel that restored
/// the saved value: its open never overtakes the reset.
pub fn a_release_behind_a_held_runtime_resets_before_the_next_open_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let harness =
    h.start(
      [
        h.python("c1", "saved_value = 42"),
        h.text("saved"),
        h.python("c2", "assert saved_value == 42\nprint('restored')"),
        h.text("done"),
      ],
      [],
    )
  let _ = h.say(harness, "save")
  h.idle(harness, 30_000)
  let assert Ok(original) = held(harness)
  let pid = runtime_pid(harness)
  let outcome = process.new_subject()
  stall.suspend(pid)
  stall.start(harness.session, stall.Release, outcome)
  stall.wait_queued(pid, stall.Reset)
  assert stall.responsive(harness.session)
  assert process.receive(outcome, 20_000) == Ok("True")
  let _ = h.say(harness, "restore")
  stall.resume(pid)
  h.idle(harness, 30_000)
  let outputs =
    list.filter_map(h.transcript(harness), fn(entry) {
      case entry.input {
        types.ToolOutput(..) -> Ok(h.describe(entry))
        _ -> Error(Nil)
      }
    })
  let assert [_, restored] = outputs
  assert string.contains(restored, "restored")
  assert !string.contains(restored, "Error")
  let assert Ok(fresh) = held(harness)
  assert fresh != original
  h.stop(harness)
}

/// A move stops the old kernel through the runtime before the session runs
/// anywhere new. With the runtime held, the actor still answers, a turn
/// admitted meanwhile waits for the move, and it runs on a fresh kernel in
/// the destination.
pub fn a_move_waits_for_teardown_without_blocking_admission_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let harness =
    h.start(
      [
        h.python("c1", "old_workspace_value = 42"),
        h.text("before"),
        h.python(
          "c2",
          "import os\nassert 'old_workspace_value' not in globals()\nprint(os.getcwd())",
        ),
        h.text("after"),
      ],
      [],
    )
  let _ = h.say(harness, "before move")
  h.idle(harness, 30_000)
  let destination = harness.workspace <> "/destination"
  let _ = make_dir(destination)
  let assert Ok(observed) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  let version =
    session_configuration.Version(
      observed.configuration.revision,
      observed.family.revision,
    )
  let pid = runtime_pid(harness)
  let moved = process.new_subject()
  stall.suspend(pid)
  process.spawn(fn() {
    let outcome =
      session.change_workspace(
        harness.session,
        session_workspace.Request(harness.id, version, destination),
      )
    process.send(moved, result_ok(outcome))
  })
  stall.wait_queued(pid, stall.Delete)
  let answered = stall.responsive(harness.session)
  let _ = h.say(harness, "after move")
  stall.resume(pid)
  assert answered
  assert process.receive(moved, 30_000) == Ok(True)
  h.idle(harness, 30_000)
  let outputs =
    list.filter_map(h.transcript(harness), fn(entry) {
      case entry.input {
        types.ToolOutput(..) -> Ok(h.describe(entry))
        _ -> Error(Nil)
      }
    })
  let assert [_, after] = outputs
  assert string.contains(after, destination)
  assert !string.contains(after, "Error")
  h.stop(harness)
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> dynamic.Dynamic
