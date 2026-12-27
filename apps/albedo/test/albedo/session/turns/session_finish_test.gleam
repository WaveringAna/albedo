//// An interrupt or input cancel that arrives while a finished turn's end is
//// still being committed must say the run already ended: its outcome is
//// fixed. The window opens only while the store's writer holds the
//// `finish_turn` commit, so `support/writer_step` gates the writer of an
//// in-process session (`support/turn_harness`) at exactly that write.

import albedo/runtime
import albedo/session
import albedo/support/turn_harness as h
import albedo/support/writer_step
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/string

/// A session whose turn has its answer waiting, and that turn's capture.
fn waiting_turn() -> #(h.Harness, process.Subject(Nil), String, session.Capture) {
  let reached = process.new_subject()
  let harness =
    h.start([h.Reply([], h.Waits(reached, h.text_turn("finished answer")))], [])
  let input = h.say(harness, "answer once")
  let assert Ok(release) = process.receive(reached, 20_000)
  let assert Ok(capture) = session.capture(harness.session)
  #(harness, release, input, capture)
}

/// Let the turn return and hold the writer at the commit of its end.
fn hold_finish(
  harness: h.Harness,
  release: process.Subject(Nil),
) -> writer_step.Gate {
  let gate = writer_step.start(runtime.ledger(harness.host))
  process.send(release, Nil)
  assert writer_step.hold_before(gate, "-finish_turn/") == "held"
  gate
}

fn completed(harness: h.Harness) -> Bool {
  h.idle(harness, 20_000)
  let kept = list.map(h.transcript(harness), h.describe)
  list.any(kept, string.contains(_, "finished answer"))
  && !list.any(kept, string.contains(_, "stopped this response"))
}

pub fn an_interrupt_during_the_finish_commit_finds_the_run_ended_test() -> Nil {
  let #(harness, release, _, capture) = waiting_turn()
  let gate = hold_finish(harness, release)
  let answer = process.new_subject()
  process.spawn(fn() {
    process.send(
      answer,
      session.interrupt_captured(
        harness.session,
        option.Some(#(capture.status.run_id, capture.input_order)),
      ),
    )
  })
  // Its cancellation of queued inputs commits right behind the run's end.
  assert writer_step.queued(gate, "cancel_through") == "queued"
  assert writer_step.release(gate) == "released"
  let assert Ok(Ok(interruption)) = process.receive(answer, 20_000)
  assert !interruption.requested
  assert completed(harness)
  assert list.length(h.requests(harness)) == 1
  h.stop(harness)
}

pub fn an_input_cancel_during_the_finish_commit_is_not_pending_test() -> Nil {
  let #(harness, release, input, _) = waiting_turn()
  let gate = hold_finish(harness, release)
  let outcome = session.cancel_input(harness.session, input, None)
  assert writer_step.release(gate) == "released"
  assert outcome == Ok(session.NotPending)
  assert completed(harness)
  h.stop(harness)
}

pub fn an_interrupt_without_an_observation_stops_the_running_turn_test() -> Nil {
  let #(harness, release, _, capture) = waiting_turn()
  let assert Ok(interruption) =
    session.interrupt_captured(harness.session, option.None)
  assert interruption.requested
  assert interruption.run_id == capture.status.run_id
  process.send(release, Nil)
  h.idle(harness, 20_000)
  h.stop(harness)
}
