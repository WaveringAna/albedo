//// Cancelling one identified input stops only what that input owns.
////
//// Defects: cancelling a queued input that stops the running turn, or lets
//// the input run later; cancelling an input that shares the running turn
//// with other contributions that stops them all; a repeated or late
//// cancellation, after its input settled, that stops a later turn. These
//// moved from the CLI's end-to-end prompt tests, which waited on the daemon
//// serially, to the in-process turn harness: the real session, admission,
//// and store, with held provider replies. The CLI's own handling of the
//// outcomes is `cli/internal/app/prompt_test.go`.

import albedo/observation/session_activity
import albedo/records/storage/submission
import albedo/session
import albedo/support/turn_harness as h
import albedo_model as types
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None}
import gleam/string

fn held(reply: h.Reply, reached: Subject(Subject(Nil))) -> h.Reply {
  let assert h.Reply(events, h.Ends(turn)) = reply
  h.Reply(events, h.Waits(reached, turn))
}

fn reached(subject: Subject(Subject(Nil))) -> Subject(Nil) {
  let assert Ok(release) = process.receive(subject, 20_000)
  release
}

fn running(harness: h.Harness) -> Bool {
  h.session_summary(harness).status.phase != session_activity.Idle
}

fn turn_inputs(harness: h.Harness) -> List(String) {
  h.requests(harness)
  |> list.filter(fn(request) { !h.is_title(request) })
  |> list.map(fn(request: types.Request) { string.inspect(request.input) })
}

/// Whether the transcript records that a turn was stopped.
fn stopped(harness: h.Harness) -> Bool {
  list.any(h.transcript(harness), fn(entry) {
    string.contains(h.describe(entry), "stopped this response")
  })
}

fn cancel(harness: h.Harness, input: String) -> session.InputCancellation {
  let assert Ok(outcome) = session.cancel_input(harness.session, input, None)
  outcome
}

pub fn a_queued_input_cancelled_leaves_the_running_turn_and_never_runs_test() -> Nil {
  let gate = process.new_subject()
  let harness = h.start([held(h.text("first"), gate), h.text("after")], [])
  let _ = h.say(harness, "the running turn")
  let release = reached(gate)
  let queued = h.say(harness, "a queued input to cancel")
  assert cancel(harness, queued) == session.Cancelled
  assert cancel(harness, queued) == session.NotPending
  assert running(harness)
  process.send(release, Nil)
  h.idle(harness, 20_000)
  let sent = turn_inputs(harness)
  assert list.length(sent) == 1
  assert !list.any(sent, string.contains(_, "a queued input to cancel"))
  assert !stopped(harness)
  // An input the session never received is not pending either.
  assert cancel(harness, h.uuid_v7()) == session.NotPending
  h.stop(harness)
}

/// An editor prompt that arrives while the session runs a turn of its own (a
/// job wake) waits instead of joining it; cancelling it answers Cancelled,
/// the wake turn runs on, and the prompt never reaches the model. This
/// replaced `e2e/scenarios/clients/acp_test.py`'s cancel of a prompt queued behind a system
/// turn; the adapter's answer to the receipt is `state_model_test.go`'s.
pub fn an_editor_prompt_queued_behind_a_system_turn_cancels_alone_test() -> Nil {
  let gate = process.new_subject()
  let harness = h.start([held(h.text("waking"), gate), h.text("after")], [])
  let _ = h.say_from(harness, "the job finished", submission.JobWake)
  let release = reached(gate)
  let queued = h.say_from(harness, "an editor prompt", submission.Acp)
  assert cancel(harness, queued) == session.Cancelled
  assert running(harness)
  process.send(release, Nil)
  h.idle(harness, 20_000)
  let sent = turn_inputs(harness)
  assert list.length(sent) == 1
  assert !list.any(sent, string.contains(_, "an editor prompt"))
  assert !stopped(harness)
  h.stop(harness)
}

pub fn cancelling_a_shared_contribution_leaves_the_turn_running_test() -> Nil {
  let gate = process.new_subject()
  let harness =
    h.start([held(h.text("first"), gate), held(h.text("shared"), gate)], [])
  let _ = h.say(harness, "the blocking turn")
  let first = reached(gate)
  let identified = h.say(harness, "identified contribution")
  let _ = h.say(harness, "another contribution")
  let queued = h.say(harness, "cancel this queued contribution")
  assert cancel(harness, queued) == session.Cancelled
  process.send(first, Nil)
  let shared = reached(gate)
  assert cancel(harness, identified) == session.SharedRunning
  assert cancel(harness, identified) == session.SharedRunning
  assert running(harness)
  process.send(shared, Nil)
  h.idle(harness, 20_000)
  let assert [_, second] = turn_inputs(harness)
  assert string.contains(second, "identified contribution")
  assert string.contains(second, "another contribution")
  assert !string.contains(second, "cancel this queued contribution")
  h.stop(harness)
}

pub fn cancelling_an_input_that_owns_its_turn_stops_it_test() -> Nil {
  let gate = process.new_subject()
  // No text streams before the hold, so nothing partial is salvaged.
  let harness =
    h.start([h.Reply([], h.Waits(gate, h.text_turn("never seen")))], [])
  let only = h.say(harness, "the only input")
  let release = reached(gate)
  assert cancel(harness, only) == session.InterruptRequested
  h.idle(harness, 20_000)
  process.send(release, Nil)
  assert !list.any(list.map(h.transcript(harness), h.describe), string.contains(
    _,
    "never seen",
  ))
  h.stop(harness)
}

/// Cancellation races the release of the turn ahead of its target. Whatever
/// it answers, once the target settles a repeated cancellation cannot stop
/// a later turn.
pub fn a_settled_inputs_cancellation_cannot_stop_a_later_turn_test() -> Nil {
  let gate = process.new_subject()
  let harness = h.start(list.repeat(held(h.text("answer"), gate), 8), [])
  let _ = h.say(harness, "hold the first turn")
  let first = reached(gate)
  let target = h.say(harness, "a short target")
  let answer = process.new_subject()
  process.spawn(fn() { process.send(answer, cancel(harness, target)) })
  process.send(first, Nil)
  let assert Ok(outcome) = process.receive(answer, 10_000)
  assert list.contains(
    [
      session.Cancelled,
      session.InterruptRequested,
      session.SharedRunning,
      session.NotPending,
    ],
    outcome,
  )
  settle(harness, gate, 20_000)
  let _ = h.say(harness, "hold a later turn")
  let later = reached(gate)
  assert cancel(harness, target) == session.NotPending
  assert running(harness)
  process.send(later, Nil)
  settle(harness, gate, 20_000)
  h.stop(harness)
}

/// Release every held reply until the session rests.
fn settle(
  harness: h.Harness,
  gate: Subject(Subject(Nil)),
  remaining: Int,
) -> Nil {
  case running(harness), remaining > 0 {
    False, _ -> Nil
    True, False -> panic as "the session never came to rest"
    True, True -> {
      case process.receive(gate, 50) {
        Ok(release) -> process.send(release, Nil)
        Error(Nil) -> Nil
      }
      settle(harness, gate, remaining - 50)
    }
  }
}
