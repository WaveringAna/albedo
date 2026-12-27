//// A turn whose opening commit loses a row to a withdrawal starts again with
//// what still waits.
////
//// Defect: the session takes its waiting rows, then queues the commit that
//// marks them delivered. A row withdrawn between the two (the kernel takes a
//// job notice back once the model read the job's result) failed the whole
//// commit, and the session reported "waiting inputs are blocked: mail ... was
//// already delivered" and started nothing for 15 s.

import albedo/records/storage/mail
import albedo/records/storage/operations
import albedo/runtime
import albedo/session
import albedo/session/session_fixture
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo/support/writer_step
import albedo_property/poll
import albedo_sdk/letter as mail_value
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import sqlight

pub fn a_row_withdrawn_before_the_opening_commit_does_not_block_test() -> Nil {
  let harness = h.start([h.text("read it")], [])
  let ledger = runtime.ledger(harness.host)
  // The row waits for the session without the session hearing of it: it is
  // posted to another session and moved over.
  session_fixture.create(harness.host, "elsewhere", harness.workspace)
  let withdrawn = mail.new_id()
  let assert Ok(_) =
    mail.post(
      ledger,
      withdrawn,
      "elsewhere",
      None,
      "outside",
      mail_value.Message,
      "the withdrawn letter",
    )
  let assert Ok(_) =
    store_fixture.write(ledger, "UPDATE mail SET recipient = ? WHERE id = ?", [
      sqlight.text(harness.id),
      sqlight.text(withdrawn),
    ])
  // The withdrawal and a second letter queue behind the held writer, then
  // the session takes the first row and queues its commit behind both.
  let gate = writer_step.start(ledger)
  process.spawn(fn() {
    let assert Ok(True) = mail.withdraw(ledger, harness.id, withdrawn)
    let assert Ok(_) =
      mail.post(
        ledger,
        mail.new_id(),
        harness.id,
        None,
        "outside",
        mail_value.Message,
        "the letter that still waits",
      )
    Nil
  })
  assert writer_step.queued(gate, "-withdraw") == "queued"
  mail.tell(harness.id)
  assert writer_step.queued(gate, "-prepare_turn_pipeline/") == "queued"
  assert writer_step.release(gate) == "released"
  settle(harness, 5000)
  assert h.session_summary(harness).status.blocking_reason == None
  let kept = list.map(h.transcript(harness), h.describe)
  let read = fn(text) { list.count(kept, string.contains(_, text)) }
  assert read("the withdrawn letter") == 0
  assert read("the letter that still waits") == 1
  h.stop(harness)
}

pub fn commit_first_opening_withdrawal_delivers_row_and_returns_false_test() -> Nil {
  let harness = h.start([h.text("read it")], [])
  let ledger = runtime.ledger(harness.host)
  session_fixture.create(harness.host, "elsewhere", harness.workspace)
  let letter_id = mail.new_id()
  let assert Ok(_) =
    mail.post(
      ledger,
      letter_id,
      "elsewhere",
      None,
      "outside",
      mail_value.Message,
      "commits before withdrawal",
    )
  let assert Ok(_) =
    store_fixture.write(ledger, "UPDATE mail SET recipient = ? WHERE id = ?", [
      sqlight.text(harness.id),
      sqlight.text(letter_id),
    ])
  // Queue the opening commit first, then queue the producer withdrawal behind it.
  let gate = writer_step.start(ledger)
  mail.tell(harness.id)
  assert writer_step.queued(gate, "-prepare_turn_pipeline/") == "queued"
  let withdrawn = process.new_subject()
  process.spawn(fn() {
    process.send(withdrawn, mail.withdraw(ledger, harness.id, letter_id))
  })
  assert writer_step.queued(gate, "-withdraw") == "queued"
  assert writer_step.release(gate) == "released"
  assert process.receive(withdrawn, 20_000) == Ok(Ok(False))
  settle(harness, 5000)
  assert h.session_summary(harness).status.blocking_reason == None
  assert mail.dropped(ledger, harness.id, [letter_id]) == Ok([])
  let kept = list.map(h.transcript(harness), h.describe)
  assert list.count(kept, string.contains(_, "commits before withdrawal")) == 1
  h.stop(harness)
}

pub fn cancelling_input_during_opening_commit_interrupts_once_opened_test() -> Nil {
  let first_reached = process.new_subject()
  let second_reached = process.new_subject()
  let harness =
    h.start(
      [
        h.Reply([], h.Waits(first_reached, h.text_turn("first"))),
        h.Reply([], h.Waits(second_reached, h.text_turn("never seen"))),
      ],
      [],
    )
  let _ = h.say(harness, "first turn")
  let assert Ok(release_first) = process.receive(first_reached, 20_000)
  // Hold the second message so turn 1 finishes without steering it, leaving
  // the session idle with the held message ready to open turn 2 on release.
  let target = h.say(harness, "cancel during opening commit")
  let assert Ok(Nil) = session.hold_input(harness.session, target)
  process.send(release_first, Nil)
  h.idle(harness, 20_000)
  let ledger = runtime.ledger(harness.host)
  let gate = writer_step.start(ledger)
  let released = process.new_subject()
  process.spawn(fn() {
    process.send(released, session.release_input(harness.session, target))
  })
  assert writer_step.hold_before(gate, "-prepare_turn_pipeline/") == "held"
  assert process.receive(released, 20_000) == Ok(Ok(Nil))
  // Spawn the cancellation so it defers behind the outstanding opening commit.
  let cancelled = process.new_subject()
  process.spawn(fn() {
    process.send(cancelled, session.cancel_input(harness.session, target, None))
  })
  assert writer_step.queued(gate, "-cancel_running_input/") == "queued"
  assert writer_step.release(gate) == "released"
  assert process.receive(cancelled, 20_000)
    == Ok(Ok(session.InterruptRequested))
  h.idle(harness, 20_000)
  case process.receive(second_reached, 0) {
    Ok(release_second) -> process.send(release_second, Nil)
    Error(Nil) -> Nil
  }
  let assert Ok(Some(receipt)) = operations.lookup(ledger, target)
  assert receipt.delivery == Some(operations.Committed)
  let kept = list.map(h.transcript(harness), h.describe)
  assert list.count(kept, string.contains(_, "cancel during opening commit"))
    == 1
  assert list.count(kept, string.contains(_, "never seen")) == 0
  h.stop(harness)
}

pub fn cancelling_input_during_failed_opening_commit_cancels_waiting_row_test() -> Nil {
  let first_reached = process.new_subject()
  let harness =
    h.start(
      [
        h.Reply([], h.Waits(first_reached, h.text_turn("first"))),
        h.text("never runs"),
      ],
      [],
    )
  let _ = h.say(harness, "first turn")
  let assert Ok(release_first) = process.receive(first_reached, 20_000)
  let target = h.say(harness, "cancel during failed opening")
  let assert Ok(Nil) = session.hold_input(harness.session, target)
  process.send(release_first, Nil)
  h.idle(harness, 20_000)
  let ledger = runtime.ledger(harness.host)
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER fail_opening_delivery BEFORE UPDATE OF delivered_at ON mail BEGIN SELECT RAISE(ABORT, 'injected opening failure'); END",
      [],
    )
  let gate = writer_step.start(ledger)
  let released = process.new_subject()
  process.spawn(fn() {
    process.send(released, session.release_input(harness.session, target))
  })
  assert writer_step.hold_before(gate, "-prepare_turn_pipeline/") == "held"
  assert process.receive(released, 20_000) == Ok(Ok(Nil))
  // Spawn cancellation while opening commit is pending; commit failure returns
  // the input to the queue so the deferred cancellation cancels it cleanly.
  let cancelled = process.new_subject()
  process.spawn(fn() {
    process.send(cancelled, session.cancel_input(harness.session, target, None))
  })
  assert writer_step.queued(gate, "-cancel_running_input/") == "queued"
  assert writer_step.release(gate) == "released"
  assert process.receive(cancelled, 20_000) == Ok(Ok(session.Cancelled))
  let assert Ok(_) =
    store_fixture.write(ledger, "DROP TRIGGER fail_opening_delivery", [])
  h.idle(harness, 20_000)
  let assert Ok(Some(receipt)) = operations.lookup(ledger, target)
  assert receipt.delivery == Some(operations.Cancelled)
  assert mail.queued(ledger, harness.id) == Ok([])
  let kept = list.map(h.transcript(harness), h.describe)
  assert list.count(kept, string.contains(_, "cancel during failed opening"))
    == 0
  assert list.count(kept, string.contains(_, "never runs")) == 0
  h.stop(harness)
}

/// Idle with nothing unread, or a panic once `remaining` ms have passed.
fn settle(harness: h.Harness, remaining: Int) -> Nil {
  // A wake already sent may still be on its way to the actor.
  let done =
    poll.eventually(remaining, 50, fn() {
      h.idle(harness, 20_000)
      let assert Ok(waiting) =
        mail.queued(runtime.ledger(harness.host), harness.id)
      waiting == []
    })
  case done {
    True -> Nil
    False -> panic as "the session rests with unread mail"
  }
}
