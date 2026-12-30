//// A real writer and inbox distinguish actual row transitions from attempted
//// writes, repeated drops and whole batches discarded by rollback.

import albedo/observation/metrics_fixture
import albedo/records/storage/mail
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo/telemetry/metric
import albedo_clock
import albedo_property
import albedo_protect
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/store
import gleam/int
import gleam/list
import gleam/option.{None}
import qcheck

const schema =
  "CREATE TABLE sessions(id TEXT PRIMARY KEY, peer_closed_at INTEGER, stage TEXT);
   CREATE TABLE session_family(session TEXT PRIMARY KEY, closed_at INTEGER, handoff_pending INTEGER);
   INSERT INTO sessions(id) VALUES('recipient'), ('another');"

pub fn counts_committed_rows_not_attempts_or_batches_test() -> Nil {
  use old <- albedo_property.run(6, qcheck.bounded_int(1, 12))
  let assert Ok(db) =
    store_fixture.start_with_schema(":memory:", schema, core_store.tables())
  use <- albedo_protect.finally(after: fn() {
    assert store.close(db) == Ok(Nil)
  })
  let assert Ok(Nil) = mail.initialise(db)
  use registry <- metrics_fixture.record()

  // Invalid and distant timestamps exercise age classes without racing the clock.
  let timestamps = [0, 9_000_000_000_000, ..list.repeat(1, old)]
  let messages =
    list.index_map(timestamps, fn(at, i) {
      letter.Letter(
        int.to_string(i),
        "recipient",
        None,
        "source",
        letter.Note,
        "body",
        at,
      )
    })
  let ids = list.map(messages, fn(message) { message.id })
  let post = fn(id) {
    input.Input(
      ..input.note("recipient", "source", "note", "body"),
      key: input.Filed(id, "group"),
    )
  }
  let assert Ok(True) = mail.post_input(db, post("a"))
  let assert Ok(False) = mail.post_input(db, post("a"))
  let assert Ok(True) = mail.post_input(db, post("b"))
  let assert Ok(True) = mail.post_input(db, post("c"))

  let attempt = fn(rollback) {
    store.query(db, fn(connection) {
      store.transaction(connection, fn() {
        list.each(messages, fn(message) {
          let assert Ok(True) =
            mail.put(connection, message, mail.stored(message.kind))
          Nil
        })
        let assert Ok(Nil) = mail.receive(connection, "recipient", ids)
        let assert Ok(["a"]) =
          mail.drop_in(connection, "recipient", ["a", "a", "missing", ..ids])
        case rollback {
          True -> Error("rollback")
          False -> Ok(Nil)
        }
      })
    })
  }
  let assert Error("rollback") = attempt(True)
  let assert Ok(Nil) = attempt(False)
  let assert Ok(True) = mail.withdraw(db, "recipient", "group")
  // The writer answers before running callbacks. A second call fences the first.
  let assert Ok(False) = mail.withdraw(db, "recipient", "group")
  assert metrics_fixture.value(registry, metric.InboxInserted) == old + 5
  assert metrics_fixture.value(registry, metric.InboxDropped) == 3
  assert metrics_fixture.value(registry, metric.InboxConsumed) == old + 2
  assert metrics_fixture.value(registry, metric.InboxConsumedAgeUnknown) == 2
  assert metrics_fixture.value(registry, metric.InboxConsumedAgeMinutePlus)
    == old
}

pub fn recipient_scan_samples_rows_not_groups_test() -> Nil {
  use extra <- albedo_property.run(4, qcheck.bounded_int(1, 10))
  let assert Ok(db) =
    store_fixture.start_with_schema(":memory:", schema, core_store.tables())
  use <- albedo_protect.finally(after: fn() {
    assert store.close(db) == Ok(Nil)
  })
  let assert Ok(Nil) = mail.initialise(db)
  let oldest = 1_600_000_000 + extra
  let steer = int.range(0, extra, [], fn(ids, i) { [int.to_string(i), ..ids] })
  let put = fn(connection, id, recipient, delivery, seconds) {
    let message =
      letter.Letter(
        id,
        recipient,
        None,
        "source",
        letter.Note,
        "body",
        seconds * 1000,
      )
    let how = mail.Stored(..mail.stored(message.kind), delivery:)
    let assert Ok(True) = mail.put(connection, message, how)
    Nil
  }
  store.query(db, fn(connection) {
    put(connection, "note", "another", letter.NextTurn, oldest - 100)
    put(connection, "attach", "another", letter.Attach, oldest - 100)
    put(connection, "alone", "another", letter.Alone, oldest + 100)
    list.each(steer, put(connection, _, "recipient", letter.Steer, oldest + 200))
    put(connection, "wait", "recipient", letter.AfterTurn, oldest)
  })
  // With and without collection, the older group comes first.
  assert mail.recipients(db) == Ok(["recipient", "another"])
  use registry <- metrics_fixture.record()
  let gauge = metrics_fixture.gauge(registry, _)
  let before = albedo_clock.system_seconds()
  assert mail.recipients(db) == Ok(["recipient", "another"])
  let sampled = gauge(metric.InboxDispatchTimestamp)
  assert sampled >= before && sampled <= albedo_clock.system_seconds()
  assert gauge(metric.InboxDispatchRows) == extra + 2
  assert gauge(metric.InboxDispatchOldestSeconds) == sampled - oldest

  let assert Ok(Nil) =
    store.query(db, fn(connection) {
      let assert Ok(Nil) = mail.receive(connection, "another", ["alone"])
      mail.receive(connection, "recipient", ["wait", ..steer])
    })
  assert mail.recipients(db) == Ok([])
  assert gauge(metric.InboxDispatchRows) == 0
  assert gauge(metric.InboxDispatchOldestSeconds) == 0
  assert gauge(metric.InboxDispatchTimestamp) >= sampled

  store.query(db, fn(connection) {
    put(connection, "unknown", "recipient", letter.Steer, 0)
  })
  assert mail.recipients(db) == Ok(["recipient"])
  assert gauge(metric.InboxDispatchRows) == 1
  assert gauge(metric.InboxDispatchOldestSeconds) == 0
  assert store.close(db) == Ok(Nil)
  let assert Error(_) = mail.recipients(db)
  assert gauge(metric.InboxDispatchTimestamp) == 0
  assert gauge(metric.InboxDispatchRows) == 1
  assert metrics_fixture.value(registry, metric.InboxScanFailed) == 1
  assert metrics_fixture.value(registry, metric.InboxScanReturned) == 3
}
