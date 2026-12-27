//// The kernel can withdraw a job notice after a running turn takes it but
//// before its steering commit. Drive the worker protocol while the provider
//// waits, so the test sees exactly what the model loop would receive.

import albedo/records/storage/mail
import albedo/runtime
import albedo/session
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo/support/writer_step
import albedo_model as types
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/store
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/string

pub fn steering_keeps_only_the_notices_not_withdrawn_before_commit_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start([h.Reply([], h.Waits(reached, h.text_turn("finished")))], [])
  let _ = h.say(harness, "start")
  let assert Ok(release) = process.receive(reached, 20_000)
  let assert Some(run) = h.session_summary(harness).status.run_id
  let ledger = runtime.ledger(harness.host)
  let post = fn(text) {
    let id = mail.new_id()
    let assert Ok(_) =
      mail.post(ledger, id, harness.id, None, "jobs", letter.Job, text)
    id
  }
  let drain = fn(withdrawn) {
    // Readers still see the notice until we release the writer.
    let gate = writer_step.start(ledger)
    process.spawn(fn() {
      let assert Ok(True) = mail.withdraw(ledger, harness.id, withdrawn)
      Nil
    })
    assert writer_step.queued(gate, "-withdraw") == "queued"
    let answer = process.new_subject()
    process.send(
      harness.session,
      session.DrainSteering(run, True, answer, process.new_subject()),
    )
    assert writer_step.queued(gate, "-commit_drained_steering/") == "queued"
    assert writer_step.release(gate) == "released"
    let assert Ok(outcome) = process.receive(answer, 20_000)
    outcome
  }

  assert drain(post("already read")) == Ok(#(0, []))
  // Losing a notice must not turn a failed delivery of another row into
  // success. The next drain must still find that row, in order.
  let first = post("first")
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER fail_delivery BEFORE UPDATE OF delivered_at ON mail BEGIN SELECT RAISE(ABORT, 'injected delivery failure'); END",
      [],
    )
  let assert Error(reason) = drain(post("read before failed commit"))
  assert string.contains(reason, "injected delivery failure")
  assert mail.still_waiting(ledger, harness.id, [first]) == Ok([first])
  let assert Ok(_) =
    store_fixture.write(ledger, "DROP TRIGGER fail_delivery", [])

  let withdrawn = post("also read")
  let _ = post("last")
  let assert Ok(#(_, inputs)) = drain(withdrawn)
  assert list.map(inputs, fn(row) { row.0.input })
    == [types.User("first"), types.User("last")]
  assert mail.queued(ledger, harness.id) == Ok([])
  process.send(release, Nil)
  h.idle(harness, 20_000)
  let users =
    list.filter_map(h.transcript(harness), fn(entry) {
      case entry.input {
        types.User(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  assert users == ["start", "first", "last"]
  h.stop(harness)
}

pub fn commit_first_steering_withdrawal_delivers_row_and_returns_false_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start([h.Reply([], h.Waits(reached, h.text_turn("finished")))], [])
  let _ = h.say(harness, "start")
  let assert Ok(release) = process.receive(reached, 20_000)
  let assert Some(run) = h.session_summary(harness).status.run_id
  let ledger = runtime.ledger(harness.host)
  let notice_id = mail.new_id()
  let assert Ok(_) =
    mail.post(
      ledger,
      notice_id,
      harness.id,
      None,
      "jobs",
      letter.Job,
      "steered before withdraw",
    )
  // Queue the steering commit first, then queue the withdrawal behind it.
  let gate = writer_step.start(ledger)
  let answer = process.new_subject()
  process.send(
    harness.session,
    session.DrainSteering(run, True, answer, process.new_subject()),
  )
  assert writer_step.queued(gate, "-commit_drained_steering/") == "queued"
  let withdrawn = process.new_subject()
  process.spawn(fn() {
    process.send(withdrawn, mail.withdraw(ledger, harness.id, notice_id))
  })
  assert writer_step.queued(gate, "-withdraw") == "queued"
  assert writer_step.release(gate) == "released"
  let assert Ok(Ok(#(timestamp, inputs))) = process.receive(answer, 20_000)
  assert timestamp > 0
  assert list.map(inputs, fn(row) { #(row.0.input, row.1) })
    == [#(types.User("steered before withdraw"), True)]
  assert process.receive(withdrawn, 20_000) == Ok(Ok(False))
  assert mail.dropped(ledger, harness.id, [notice_id]) == Ok([])
  assert mail.queued(ledger, harness.id) == Ok([])
  process.send(release, Nil)
  h.idle(harness, 20_000)
  let users =
    list.filter_map(h.transcript(harness), fn(entry) {
      case entry.input {
        types.User(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  assert users == ["start", "steered before withdraw"]
  h.stop(harness)
}

pub fn all_taken_steering_rows_withdrawn_returns_empty_without_failing_turn_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start([h.Reply([], h.Waits(reached, h.text_turn("finished")))], [])
  let _ = h.say(harness, "start")
  let assert Ok(release) = process.receive(reached, 20_000)
  let assert Some(run) = h.session_summary(harness).status.run_id
  let ledger = runtime.ledger(harness.host)
  let post = fn(text) {
    let id = mail.new_id()
    let assert Ok(_) =
      mail.post(ledger, id, harness.id, None, "jobs", letter.Job, text)
    id
  }
  let post_filed = fn(group, text) {
    let id = mail.new_id()
    let assert Ok(True) =
      mail.post_input(
        ledger,
        input.Input(
          harness.id,
          input.Daemon("jobs"),
          letter.Job,
          text,
          text,
          letter.Steer,
          input.Filed(id, group),
        ),
      )
    id
  }
  let group = "batch-" <> mail.new_id()
  let gone_one = post_filed(group, "withdrawn one")
  let gone_two = post_filed(group, "withdrawn two")
  // Even with a delivery failure trigger active, an empty surviving batch
  // skips the commit and returns Ok(#(0, [])) without failing the turn.
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER fail_steering_delivery BEFORE UPDATE OF delivered_at ON mail BEGIN SELECT RAISE(ABORT, 'injected steering failure'); END",
      [],
    )
  let gate = writer_step.start(ledger)
  let withdrawals = process.new_subject()
  process.spawn(fn() {
    let assert Ok(True) = mail.withdraw(ledger, harness.id, group)
    process.send(withdrawals, Nil)
  })
  assert writer_step.queued(gate, "-withdraw") == "queued"
  let answer = process.new_subject()
  process.send(
    harness.session,
    session.DrainSteering(run, True, answer, process.new_subject()),
  )
  assert writer_step.queued(gate, "-commit_drained_steering/") == "queued"
  assert writer_step.release(gate) == "released"
  assert process.receive(withdrawals, 20_000) == Ok(Nil)
  assert process.receive(answer, 20_000) == Ok(Ok(#(0, [])))
  let assert Ok(dropped) =
    mail.dropped(ledger, harness.id, [gone_one, gone_two])
  assert set.from_list(dropped) == set.from_list([gone_one, gone_two])
  assert mail.queued(ledger, harness.id) == Ok([])
  // By contrast, a surviving row hits the genuine write failure and stays waiting.
  let survivor = post("surviving notice")
  let fail_answer = process.new_subject()
  process.send(
    harness.session,
    session.DrainSteering(run, True, fail_answer, process.new_subject()),
  )
  let assert Ok(Error(reason)) = process.receive(fail_answer, 20_000)
  assert string.contains(reason, "injected steering failure")
  assert mail.still_waiting(ledger, harness.id, [survivor]) == Ok([survivor])
  let assert Ok(_) =
    store_fixture.write(ledger, "DROP TRIGGER fail_steering_delivery", [])
  // Once the failure clears, the next drain delivers the surviving row cleanly.
  let retry_answer = process.new_subject()
  process.send(
    harness.session,
    session.DrainSteering(run, True, retry_answer, process.new_subject()),
  )
  let assert Ok(Ok(#(_, inputs))) = process.receive(retry_answer, 20_000)
  assert list.map(inputs, fn(row) { #(row.0.input, row.1) })
    == [#(types.User("surviving notice"), True)]
  process.send(release, Nil)
  h.idle(harness, 20_000)
  let users =
    list.filter_map(h.transcript(harness), fn(entry) {
      case entry.input {
        types.User(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  assert users == ["start", "surviving notice"]
  h.stop(harness)
}

/// Issue #438: a row another commit delivered between the step's read and its
/// steering commit is in the transcript already. The step leaves it out and
/// takes the rest, instead of failing the turn with "already delivered".
pub fn steering_skips_a_row_delivered_before_its_commit_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start([h.Reply([], h.Waits(reached, h.text_turn("finished")))], [])
  let _ = h.say(harness, "start")
  let assert Ok(release) = process.receive(reached, 20_000)
  let assert Some(run) = h.session_summary(harness).status.run_id
  let ledger = runtime.ledger(harness.host)
  let post = fn(text) {
    let id = mail.new_id()
    let assert Ok(_) =
      mail.post(ledger, id, harness.id, None, "jobs", letter.Job, text)
    id
  }
  let delivered = post("delivered elsewhere")
  let _ = post("still waiting")
  let gate = writer_step.start(ledger)
  process.spawn(fn() { deliver_elsewhere(ledger, harness.id, delivered) })
  assert writer_step.queued(gate, "-deliver_elsewhere/") == "queued"
  let answer = process.new_subject()
  process.send(
    harness.session,
    session.DrainSteering(run, True, answer, process.new_subject()),
  )
  assert writer_step.queued(gate, "-commit_drained_steering/") == "queued"
  assert writer_step.release(gate) == "released"
  let assert Ok(Ok(#(_, inputs))) = process.receive(answer, 20_000)
  assert list.map(inputs, fn(row) { #(row.0.input, row.1) })
    == [#(types.User("still waiting"), True)]
  assert mail.queued(ledger, harness.id) == Ok([])
  process.send(release, Nil)
  h.idle(harness, 20_000)
  h.stop(harness)
}

/// Marks `id` delivered in a commit of its own, as another path would.
fn deliver_elsewhere(ledger: store.Store, session: String, id: String) -> Nil {
  let assert Ok(Nil) = store.query(ledger, mail.receive(_, session, [id]))
  Nil
}
