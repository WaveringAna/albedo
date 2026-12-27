//// Turns through the real session actor, runtime, and kernel, with only the
//// provider scripted (`support/turn_harness`).
////
//// Defects: preparing a session's composition boots a kernel; a cancelled
//// input's queued preparation cancels the next input instead; a long run of
//// tool steps stops short or loses results; a turn stopped before the
//// provider's first token leaves the session unable to take the next one.
//// Each needs a session actor and a runtime but no HTTP, so the end-to-end
//// versions with their inspection probes are not needed.

import albedo/runtime
import albedo/runtime/ownership_support
import albedo/session
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_property
import albedo_property/poll
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string

fn queue_length(pid: Pid) -> Int {
  process_info(pid, atom.create("message_queue_len")).1
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: Atom) -> #(Atom, Int)

fn runtime_pid(host: runtime.Runtime) -> Pid {
  let assert Ok(pid) = process.subject_owner(host.subject)
  pid
}

fn await_queue(pid: Pid, length: Int, remaining: Int) -> Nil {
  case poll.eventually(remaining, 5, fn() { queue_length(pid) >= length }) {
    True -> Nil
    False -> panic as "the runtime never received the request"
  }
}

pub fn preparing_a_session_boots_no_kernel_test() -> Nil {
  let harness = h.start([], [])
  let assert Ok(prepared) =
    runtime.prepare_session(harness.host, harness.id, harness.workspace)
  assert runtime.tools(prepared) != []
  assert !list.any(runtime.held_kernels(harness.host), fn(held) {
    held.0 == harness.id
  })
  h.stop(harness)
}

pub fn a_cancelled_preparation_does_not_cancel_the_next_input_test() -> Nil {
  let harness = h.start([h.text("next input completed")], [])
  let pid = runtime_pid(harness.host)
  let before = queue_length(pid)
  ownership_support.suspend(pid)
  let cancelled = h.say(harness, "cancel before preparation")
  await_queue(pid, before + 1, 10_000)
  let assert Ok(session.Cancelled) =
    session.cancel_input(harness.session, cancelled, None)
  let _ = h.say(harness, "next input")
  ownership_support.resume(pid)
  h.idle(harness, 20_000)
  let kept = list.map(h.transcript(harness), h.describe)
  assert list.any(kept, string.contains(_, "next input completed"))
  assert !list.any(kept, string.contains(_, "cancel before preparation"))
  assert !list.any(kept, string.contains(_, "could not start"))
  h.stop(harness)
}

/// More than a hundred tool steps in one turn all run and are answered.
/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn a_turn_of_more_than_a_hundred_tool_steps_completes_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let steps = 101
  let replies =
    list.append(
      list.repeat(Nil, steps)
        |> list.index_map(fn(_, index) {
          h.python(
            "c" <> int.to_string(index),
            "print(" <> int.to_string(index) <> ")",
          )
        }),
      [h.text("finished")],
    )
  let harness = h.start(replies, [])
  let _ = h.say(harness, "continue for over 100 turns")
  h.idle(harness, 120_000)
  assert list.length(h.requests(harness)) == steps + 1
  let entries = h.transcript(harness)
  let outputs =
    list.count(entries, fn(entry) {
      case entry.input {
        types.ToolOutput(..) -> True
        _ -> False
      }
    })
  assert outputs == steps
  assert list.any(entries, fn(entry) {
    string.contains(h.describe(entry), "finished")
  })
  h.stop(harness)
}

pub fn a_turn_stopped_before_its_first_token_leaves_the_session_ready_test() -> Nil {
  let reached = process.new_subject()
  let harness = h.start([h.Reply([], h.Hangs(reached)), h.text("finished")], [])
  let _ = h.say(harness, "no first token")
  let assert Ok(Nil) = process.receive(reached, 20_000)
  assert session.interrupt(harness.session)
  h.idle(harness, 20_000)
  let _ = h.say(harness, "continue")
  h.idle(harness, 20_000)
  assert list.any(h.transcript(harness), fn(entry) {
    string.contains(h.describe(entry), "finished")
  })
  h.stop(harness)
}
