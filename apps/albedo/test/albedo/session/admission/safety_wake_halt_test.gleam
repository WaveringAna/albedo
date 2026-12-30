import albedo/generated/sql/records/history/conversation_sql
import albedo/records/history/conversation
import albedo/records/storage/mail
import albedo/runtime
import albedo/runtime/services/command_state
import albedo/session
import albedo/session/session_fixture
import albedo/support/turn_harness as h
import albedo_ext_rolling
import albedo_model as types
import albedo_property
import albedo_property/poll
import albedo_sdk/command
import albedo_sdk/letter as mail_value
import albedo_sdk/store
import albedo_wire/sessions as wire
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const parent_id = "parent-session"

fn catalog() -> h.Catalog {
  h.Catalog([#("first", []), #("second", [])], None)
}

fn non_title_requests(harness: h.Harness) -> List(types.Request) {
  h.requests(harness) |> list.filter(fn(request) { !h.is_title(request) })
}

fn await_requests(harness: h.Harness, count: Int, timeout_ms: Int) -> Nil {
  let _ =
    poll.eventually(timeout_ms, 20, fn() {
      list.length(non_title_requests(harness)) >= count
    })
  h.idle(harness, 20_000)
}

fn safety_failure() -> h.Reply {
  h.Reply(
    [],
    h.Fails(types.Refused(
      types.ContentRefused(Some("cybersecurity_risk")),
      None,
      "This content was flagged for possible cybersecurity risk.",
    )),
  )
}

fn peer(reply: h.Reply) -> h.Harness {
  let harness = h.start_with_catalog([reply], [], catalog())
  session_fixture.create(harness.host, parent_id, harness.workspace)
  let assert Ok(Nil) =
    store.query(runtime.ledger(harness.host), fn(db) {
      conversation_sql.record_peer_origin(
        db:,
        role: "",
        caller: Some(parent_id),
        session: harness.id,
      )
    })
  harness
}

pub fn safety_refusal_halts_mail_wake_until_model_switch_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = peer(safety_failure())
  let db = runtime.ledger(harness.host)
  let assert Ok(_) =
    mail.post(
      db,
      mail.new_id(),
      harness.id,
      Some(parent_id),
      "parent",
      mail_value.RequestLetter,
      "initial task",
    )
  await_requests(harness, 1, 20_000)
  assert list.length(non_title_requests(harness)) == 1
  // Parent received one Stopped notification.
  let assert Ok(parent_mail) = mail.queued(db, parent_id)
  assert list.length(parent_mail) == 1
  // Follow-up mail arriving while halted must NOT start a new turn.
  let assert Ok(_) =
    mail.post(
      db,
      mail.new_id(),
      harness.id,
      Some(parent_id),
      "parent",
      mail_value.Message,
      "follow-up mail while halted",
    )
  assert_stays_halted(harness, 1)
  let assert Ok(waiting) = mail.queued(db, harness.id)
  assert list.length(waiting) == 1
  // Switching models clears the halt and drains the waiting mail.
  h.push(harness, [h.text("handled on second model")])
  assert session.switch_model(
      harness.session,
      parent_id,
      "scripted",
      "second",
      None,
    )
    == Ok(False)
  await_requests(harness, 2, 20_000)
  let requests = non_title_requests(harness)
  assert list.map(requests, fn(r) { r.model }) == ["first", "second"]
  let assert Ok([]) = mail.queued(db, harness.id)
  h.stop(harness)
}

pub fn a_queued_tier_does_not_restart_refused_mail_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let reached = process.new_subject()
  let h.Reply(events, failure) = safety_failure()
  let reply = h.Reply(events, h.AfterRelease(reached, failure))
  let harness =
    h.start_with_catalog([reply, h.text("unexpected retry")], [], catalog())
  let db = runtime.ledger(harness.host)
  let _ = h.say(harness, "first")
  let assert Ok(release) = process.receive(reached, 20_000)
  let assert Ok(_) =
    command_state.context(harness.id).state(command.TierSelect(
      Some("fast"),
      command.UserCall,
    ))
  process.send(release, Nil)
  h.idle(harness, 20_000)
  let assert Ok(snapshot) = conversation.capture(db, harness.id)
  assert snapshot.configuration.tier == Some("fast")
  let assert Ok(_) =
    mail.post(
      db,
      mail.new_id(),
      harness.id,
      None,
      "test",
      mail_value.Message,
      "follow-up",
    )
  assert_stays_halted(harness, 1)
  let assert Ok([_]) = mail.queued(db, harness.id)
  h.stop(harness)
}

pub fn human_input_clears_safety_halt_and_drains_queued_mail_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = h.start_with_catalog([safety_failure()], [], catalog())
  let db = runtime.ledger(harness.host)
  session_fixture.create(harness.host, parent_id, harness.workspace)
  let assert Ok(_) =
    mail.post(
      db,
      mail.new_id(),
      harness.id,
      Some(parent_id),
      "parent",
      mail_value.Task,
      "initial task",
    )
  await_requests(harness, 1, 20_000)
  assert list.length(non_title_requests(harness)) == 1
  let assert Ok(_) =
    mail.post(
      db,
      mail.new_id(),
      harness.id,
      Some(parent_id),
      "parent",
      mail_value.Message,
      "queued mail",
    )
  assert_stays_halted(harness, 1)
  h.push(harness, [h.text("human cleared halt")])
  let _ = h.say(harness, "rephrased human prompt")
  await_requests(harness, 2, 20_000)
  assert list.length(non_title_requests(harness)) == 2
  let assert Ok([]) = mail.queued(db, harness.id)
  h.stop(harness)
}

pub fn compaction_clears_safety_halt_and_drains_queued_mail_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness =
    h.start_with_catalog(
      [
        h.text("turn 1"),
        h.text("turn 2"),
        h.text("turn 3"),
        safety_failure(),
      ],
      [albedo_ext_rolling.extension()],
      catalog(),
    )
  let db = runtime.ledger(harness.host)
  session_fixture.create(harness.host, parent_id, harness.workspace)
  list.each(["first", "second", "third"], fn(p) {
    let _ = h.say(harness, p)
    h.idle(harness, 20_000)
  })
  let assert Ok(_) =
    mail.post(
      db,
      mail.new_id(),
      harness.id,
      Some(parent_id),
      "parent",
      mail_value.Task,
      "poisoned step",
    )
  await_requests(harness, 4, 20_000)
  assert list.length(non_title_requests(harness)) == 4
  let assert Ok(_) =
    mail.post(
      db,
      mail.new_id(),
      harness.id,
      Some(parent_id),
      "parent",
      mail_value.Message,
      "waiting after safety refusal",
    )
  assert_stays_halted(harness, 4)
  h.push(harness, [h.text("compacted summary"), h.text("resumed after compact")])
  let assert Ok(report) = session.compact_session(harness.session, None)
  assert report.state == wire.CompactionResultStateCompacted
  await_requests(harness, 6, 20_000)
  assert list.length(non_title_requests(harness)) == 6
  let assert Ok([]) = mail.queued(db, harness.id)
  h.stop(harness)
}

pub fn safety_refusal_notifies_the_peer_starter_without_a_request_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let words = "private words before the refusal"
  let failure = safety_failure()
  let reply = h.Reply([types.TextDelta(0, 0, words)], failure.ending)
  let harness = peer(reply)
  let db = runtime.ledger(harness.host)
  let assert Ok(_) =
    mail.post(
      db,
      mail.new_id(),
      harness.id,
      Some(parent_id),
      "parent",
      mail_value.Message,
      "continue",
    )
  await_requests(harness, 1, 20_000)
  let assert Ok([stopped]) = mail.queued(db, parent_id)
  let assert mail_value.Stopped(_, mail_value.Errored(_)) = stopped.letter.kind
  assert !string.contains(stopped.letter.body, "cybersecurity")
  assert !string.contains(stopped.letter.body, words)
  let seen = list.map(h.transcript(harness), h.describe) |> string.join("\n")
  assert string.contains(seen, words)
  h.stop(harness)
}

fn assert_stays_halted(harness: h.Harness, expected: Int) -> Nil {
  // The writer notifies the actor after replying to mail.post. Wait for
  // that send before asking the actor whether it is idle.
  store.query(runtime.ledger(harness.host), fn(_) { Nil })
  h.idle(harness, 5000)
  assert list.length(non_title_requests(harness)) == expected
}
