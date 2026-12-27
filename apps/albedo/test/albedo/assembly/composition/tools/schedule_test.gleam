//// Late recurring advancement must skip missed intervals without duplicate turns.
//// Explicit timestamps exercise exact due boundaries without a wall-clock race.
//// The ledger also lists a session's jobs soonest first, refuses an edit or
//// delete made against a revision it has replaced (the HTTP 412), and keeps a
//// storage failure a storage failure (503) whatever its message says.

import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_schedule/extension as schedule
import albedo_ext_schedule/generated/sql/ledger_sql
import albedo_ext_schedule/ledger
import albedo_property
import albedo_sdk/storage
import albedo_sdk/store
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should
import qcheck
import sqlight

pub fn schedules_are_session_scoped_and_advance_once_test() -> Nil {
  let assert Ok(ledger_store) =
    store_fixture.start_with_schema(
      ":memory:",
      "CREATE TABLE sessions(id TEXT PRIMARY KEY,stage TEXT NOT NULL DEFAULT 'idle',moved TEXT); INSERT INTO sessions(id) VALUES('a'),('b');",
      core_store.tables(),
    )
  let db = storage.new(ledger_store, "schedule", schedule.tables)
  let assert Ok(_) = storage.query(db, ledger_sql.initialise_schema)
  let assert Ok(first) =
    ledger.save(db, "a", None, "recurring", "inspect", 60, Some(60))
  let assert Ok(one) = ledger.save(db, "b", None, "once", "check", 120, None)
  let assert Ok([listed]) = ledger.list(db, "a", 200)
  listed |> should.equal(first)
  ledger.delete(db, "b", first.id) |> should.equal(Ok(False))
  let assert Ok([]) = ledger.due(db, int.min(first.next_at, one.next_at) - 1)
  let assert Ok([_, _]) = ledger.due(db, int.max(first.next_at, one.next_at))
  storage.query(db, ledger.advance_in(_, first, first.next_at + 180))
  |> should.equal(Ok(True))
  let assert Ok(advanced) = ledger.get(db, "a", first.id)
  advanced.next_at |> should.equal(first.next_at + 240)
  storage.query(db, ledger.advance_in(_, one, one.next_at))
  |> should.equal(Ok(True))
  ledger.get(db, "b", one.id) |> should.be_error
  store.query(ledger_store, fn(connection) {
    sqlight.exec(
      "PRAGMA foreign_keys=ON; DELETE FROM sessions WHERE id='a';",
      connection,
    )
  })
  |> should.be_ok
  ledger.list(db, "a", 200) |> should.equal(Ok([]))
  assert store.close(ledger_store) == Ok(Nil)
}

/// The dispatcher leaves a job due when its session cannot be reached or its
/// inbox is full. When 25 such jobs were the oldest due, the first page of
/// 25 held only them on every tick, and a later due job never ran.
pub fn due_jobs_past_the_oldest_25_are_still_offered_test() -> Nil {
  let assert Ok(ledger_store) =
    store_fixture.start_with_schema(
      ":memory:",
      "CREATE TABLE sessions(id TEXT PRIMARY KEY,stage TEXT NOT NULL DEFAULT 'idle',moved TEXT); INSERT INTO sessions(id) VALUES('stuck'),('healthy');",
      core_store.tables(),
    )
  let db = storage.new(ledger_store, "schedule", schedule.tables)
  let assert Ok(_) = storage.query(db, ledger_sql.initialise_schema)
  let stuck =
    list.index_map(list.repeat(Nil, 26), fn(_, delay) {
      let assert Ok(job) =
        ledger.save(db, "stuck", None, "once", "unreachable", delay, None)
      job
    })
  let assert Ok(healthy) =
    ledger.save(db, "healthy", None, "once", "run me", 40, None)
  let assert Ok(due) = ledger.due(db, healthy.next_at)
  assert list.length(due) == list.length(stuck) + 1
  assert list.contains(due, healthy)
  assert store.close(ledger_store) == Ok(Nil)
}

fn ledger_store() -> #(store.Store, storage.Storage) {
  let assert Ok(ledger_store) =
    store_fixture.start_with_schema(
      ":memory:",
      "CREATE TABLE sessions(id TEXT PRIMARY KEY,stage TEXT NOT NULL DEFAULT 'idle',moved TEXT); INSERT INTO sessions(id) VALUES('a'),('b');",
      core_store.tables(),
    )
  let db = storage.new(ledger_store, "schedule", schedule.tables)
  let assert Ok(_) = storage.query(db, ledger_sql.initialise_schema)
  #(ledger_store, db)
}

/// The chat sidebar shows `list`'s first jobs as the ones that fire next.
pub fn a_session_lists_its_soonest_jobs_first_test() -> Nil {
  let job = qcheck.tuple2(qcheck.bool(), qcheck.bounded_int(0, 5))
  let case_ =
    qcheck.tuple2(
      qcheck.generic_list(job, qcheck.bounded_int(0, 8)),
      qcheck.bounded_int(1, 4),
    )
  use #(jobs, limit) <- albedo_property.run(20, case_)
  let #(ledger_store, db) = ledger_store()
  let saved =
    list.map(jobs, fn(job) {
      let #(in_a, delay) = job
      let session = case in_a {
        True -> "a"
        False -> "b"
      }
      let assert Ok(saved) =
        ledger.save(db, session, None, "once", "p", delay * 60, None)
      saved
    })
  let assert Ok(listed) = ledger.list(db, "a", limit)
  assert store.close(ledger_store) == Ok(Nil)
  let expected =
    saved
    |> list.filter(fn(job) { job.session == "a" })
    |> list.map(fn(job) { job.next_at })
    |> list.sort(int.compare)
    |> list.take(limit)
  assert list.map(listed, fn(job) { job.next_at }) == expected
  assert list.all(listed, fn(job) { job.session == "a" })
}

pub fn a_replaced_revision_can_neither_edit_nor_delete_test() -> Nil {
  let #(ledger_store, db) = ledger_store()
  let assert Ok(original) = ledger.save(db, "a", None, "once", "p", 60, None)
  let assert Ok(edited) =
    ledger.update_observed(db, ledger_sql.JobRow(..original, prompt: "q"))
  assert edited.revision != original.revision
  assert ledger.update_observed(db, ledger_sql.JobRow(..original, prompt: "r"))
    == Error(ledger.Changed)
  assert ledger.delete_observed(db, original.id, original.revision)
    == Error(ledger.Changed)
  assert ledger.get(db, "a", original.id) == Ok(edited)
  let assert Ok(_) = ledger.delete_observed(db, edited.id, edited.revision)
  assert ledger.get(db, "a", original.id) == Error(ledger.NotFound)
  assert store.close(ledger_store) == Ok(Nil)
}

/// Regression: a SQLite refusal whose message read "schedule not found"
/// was answered as a missing schedule (404) instead of a storage failure.
pub fn a_storage_refusal_is_not_a_missing_schedule_test() -> Nil {
  let #(ledger_store, db) = ledger_store()
  assert ledger.save(db, "absent", None, "once", "p", 60, None)
    == Error(ledger.SessionNotFound)
  let assert Ok(Nil) =
    store.query(ledger_store, fn(connection) {
      sqlight.exec(
        "CREATE TRIGGER reject_schedule BEFORE INSERT ON schedules BEGIN SELECT RAISE(FAIL, 'schedule not found'); END",
        connection,
      )
    })
  let assert Error(ledger.Storage(_)) =
    ledger.save(db, "a", None, "once", "p", 60, None)
  assert ledger.list(db, "a", 10) == Ok([])
  assert store.close(ledger_store) == Ok(Nil)
}
