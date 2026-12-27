//// Snapshot isolation and connection-owner death need gates inside store callbacks.
//// HTTP tests cannot stop an individual connection owner or interleave snapshot reads,
//// nor read at the moment a store closes, nor look at its files the moment
//// `close` returns. Shutdown registration ordering needs a suspended writer
//// with queued runs and registrations, which HTTP cannot arrange.

import albedo/runtime/services/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_protect
import albedo_sdk/store
import albedo_sqlite
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/list
import gleam/result
import gleam/uri
import gleeunit/should
import sqlight

fn suspend(pid: process.Pid) -> Nil {
  let _ = sys_suspend(pid)
  Nil
}

fn resume(pid: process.Pid) -> Nil {
  let _ = sys_resume(pid)
  Nil
}

/// `sys:suspend/1` answers `ok`, which no caller reads.
@external(erlang, "sys", "suspend")
fn sys_suspend(pid: process.Pid) -> dynamic.Dynamic

/// `sys:resume/1` answers `ok`, which no caller reads.
@external(erlang, "sys", "resume")
fn sys_resume(pid: process.Pid) -> dynamic.Dynamic

/// Traces sends from `pid` to the calling test process, so a test can wait
/// until messages are queued behind a suspended store writer.
fn trace_sends(pid: process.Pid) -> Nil {
  trace(pid, True, [Send])
  Nil
}

/// Waits until `pid` has sent `count` messages to `to`, then stops tracing
/// it. Trace messages about other processes or destinations are dropped.
fn await_sends(pid: process.Pid, to: process.Pid, count: Int) -> Nil {
  let sends =
    process.new_selector()
    |> process.select_record(atom.create("trace"), 4, fn(message) {
      decode.run(message, decode.at([1], decode.dynamic))
      == Ok(pid_dynamic(pid))
      && decode.run(message, decode.at([4], decode.dynamic))
      == Ok(pid_dynamic(to))
    })
  await_traced_sends(pid, sends, count)
}

fn await_traced_sends(
  pid: process.Pid,
  sends: process.Selector(Bool),
  count: Int,
) -> Nil {
  case count {
    0 -> {
      trace(pid, False, [Send])
      Nil
    }
    _ ->
      case process.selector_receive(sends, 30_000) {
        Ok(True) -> await_traced_sends(pid, sends, count - 1)
        Ok(False) -> await_traced_sends(pid, sends, count)
        Error(Nil) -> {
          trace(pid, False, [Send])
          panic as "store test send not seen"
        }
      }
  }
}

type TraceFlag {
  Send
}

/// With no `{tracer, _}` flag, the calling process receives the messages.
@external(erlang, "erlang", "trace")
fn trace(pid: process.Pid, enable: Bool, flags: List(TraceFlag)) -> Int

@external(erlang, "gleam_stdlib", "identity")
fn pid_dynamic(pid: process.Pid) -> dynamic.Dynamic

/// The checkpoint is the store writer's only monitored process that monitors
/// nothing but the writer. Reader pools also monitor their readers.
fn checkpoint_pid(writer: process.Pid) -> process.Pid {
  let assert Monitors(monitors) = monitors_of(writer)
  let candidates =
    list.filter_map(monitors, fn(monitored) {
      case monitored {
        Process(pid) ->
          case monitors_of(pid) {
            Monitors([_]) -> Ok(pid)
            Monitors(_) | Undefined -> Error(Nil)
          }
        Port(_) -> Error(Nil)
      }
    })
  let assert [pid] = candidates as "store test checkpoint not found"
  pid
}

/// What `erlang:process_info(Pid, monitors)` answers: each constructor
/// encodes as the tuple or atom OTP returns, `{monitors, [{process, Pid}]}`
/// or `undefined`.
type MonitorsInfo {
  Monitors(List(Monitored))
  Undefined
}

type Monitored {
  Process(process.Pid)
  Port(dynamic.Dynamic)
}

fn monitors_of(pid: process.Pid) -> MonitorsInfo {
  process_info(pid, atom.create("monitors"))
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: process.Pid, item: atom.Atom) -> MonitorsInfo

/// This test unlinks the writer to observe its failure. Teardown must also
/// stop it when the assertion that it died is the assertion that fails.
fn with_store_cleanup(writer: process.Pid, path: String, run: fn() -> a) -> a {
  use <- albedo_protect.finally(after: fn() {
    let monitor = process.monitor(writer)
    process.kill(writer)
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive_forever
    scratch.remove_database(path)
  })
  run()
}

const schema =
  "CREATE TABLE samples(value INTEGER); INSERT INTO samples VALUES(1);"

fn count(connection: sqlight.Connection) -> Result(Int, String) {
  store_fixture.one(
    connection,
    "SELECT COUNT(*) FROM samples",
    [],
    decode.field(0, decode.int, decode.success),
    "count missing",
  )
}

pub fn a_query_on_a_stopped_store_fails_at_once_test() -> Nil {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  assert store.close(db) == Ok(Nil)
  let caller =
    process.spawn_unlinked(fn() {
      store.query(db, fn(_) { Nil })
      Nil
    })
  let monitor = process.monitor(caller)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(30_000)
    as "the caller is still waiting on a stopped store"
  Nil
}

pub fn memory_snapshot_is_read_only_and_serialized_test() -> Nil {
  let assert Ok(database) =
    store_fixture.start_with_schema(":memory:", schema, core_store.tables())
  let assert Error(_) =
    store.snapshot(database, fn(connection) {
      albedo_sqlite.exec("INSERT INTO samples VALUES(2)", on: connection)
    })
  store.snapshot(database, count) |> should.equal(Ok(1))
  store_fixture.write(database, "INSERT INTO samples VALUES(2)", [])
  |> should.equal(Ok(Nil))
  store.snapshot(database, count) |> should.equal(Ok(2))
  assert store.close(database) == Ok(Nil)
}

type TransactionFailure {
  Refused
  Sql(String)
}

/// A nested typed refusal must roll back its writes without losing the outer transaction.
pub fn typed_refusal_rolls_back_a_savepoint_without_committing_callbacks_test() -> Nil {
  let assert Ok(database) =
    store_fixture.start_with_schema(":memory:", schema, core_store.tables())
  let notified = process.new_subject()
  let outcome =
    store.query(database, fn(db) {
      store.transaction_with(db, Sql, fn() {
        use _ <- result.try(
          albedo_sqlite.exec("INSERT INTO samples VALUES(2)", on: db)
          |> result.map_error(Sql),
        )
        let inner =
          store.transaction_with(db, Sql, fn() {
            use _ <- result.try(
              albedo_sqlite.exec("INSERT INTO samples VALUES(3)", on: db)
              |> result.map_error(Sql),
            )
            store.after_commit(db, fn() { process.send(notified, Nil) })
            Error(Refused)
          })
        inner |> should.equal(Error(Refused))
        count(db) |> result.map_error(Sql)
      })
    })
  outcome |> should.equal(Ok(2))
  store.snapshot(database, count) |> should.equal(Ok(2))
  process.receive(notified, 0) |> should.equal(Error(Nil))
  assert store.close(database) == Ok(Nil)
}

pub fn file_snapshot_keeps_one_read_transaction_test() -> Nil {
  let path = scratch.database()
  let assert Ok(database) =
    store_fixture.start_with_schema(path, schema, core_store.tables())
  let entered = process.new_subject()
  let release_ready = process.new_subject()
  let finished = process.new_subject()
  let result = process.new_subject()
  process.spawn_unlinked(fn() {
    let value =
      store.snapshot(database, fn(connection) {
        let assert Ok(before) = count(connection)
        process.send(entered, Nil)
        let gate = process.new_subject()
        process.send(release_ready, gate)
        let assert Ok(Nil) = process.receive(gate, 30_000)
        let assert Ok(after) = count(connection)
        #(before, after)
      })
    process.send(result, value)
    process.send(finished, Nil)
  })
  let assert Ok(Nil) = process.receive(entered, 30_000)
  let writer_done = process.new_subject()
  process.spawn_unlinked(fn() {
    let result =
      store_fixture.write(database, "INSERT INTO samples VALUES(2)", [])
    process.send(writer_done, result)
  })
  let assert Ok(Ok(Nil)) = process.receive(writer_done, 30_000)
  let assert Ok(gate) = process.receive(release_ready, 30_000)
  process.send(gate, Nil)
  let assert Ok(#(1, 1)) = process.receive(result, 30_000)
  let assert Ok(Nil) = process.receive(finished, 30_000)
  assert store.close(database) == Ok(Nil)
  scratch.remove_database(path)
}

pub fn stopped_file_store_ends_snapshot_waiter_test() -> Nil {
  let path = scratch.database()
  let assert Ok(database) = store_fixture.start(path, core_store.tables())
  assert store.close(database) == Ok(Nil)
  let caller =
    process.spawn_unlinked(fn() {
      store.snapshot(database, fn(_) { Nil })
      Nil
    })
  let monitor = process.monitor(caller)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(30_000)
    as "the snapshot caller is still waiting"
  scratch.remove_database(path)
}

pub fn a_closing_store_stops_its_users_before_reads_fail_test() -> Nil {
  let path = scratch.database()
  let assert Ok(database) =
    store_fixture.start_with_schema(path, schema, core_store.tables())
  let read = fn() {
    store_fixture.read(database, "SELECT value FROM samples", [], {
      use value <- decode.field(0, decode.int)
      decode.success(value)
    })
  }
  let seen = process.new_subject()
  // A user stopping mid-read: its read runs in its own process.
  store.stop_before_close(database, fn() {
    let done = process.new_subject()
    process.spawn_unlinked(fn() { process.send(done, read()) })
    let assert Ok(answer) = process.receive(done, 5000)
    process.send(seen, answer)
  })
  |> should.equal(Ok(Nil))
  assert store.close(database) == Ok(Nil)
  process.receive(seen, 0) |> should.equal(Ok(Ok([1])))
  read() |> should.be_error
  store_fixture.write(database, "INSERT INTO samples VALUES(2)", [])
  |> should.be_error
  scratch.remove_database(path)
}

pub fn connection_owner_death_stops_the_whole_store_test() -> Nil {
  list.each([True, False], fn(reader_stops) {
    let path = scratch.database()
    let assert Ok(database) =
      store_fixture.start_with_schema(path, schema, core_store.tables())
    let writer = store.owner(database)
    process.unlink(writer)
    let readers =
      list.map(list.repeat(Nil, 4), fn(_) {
        store.snapshot(database, fn(_) { process.self() })
      })
    let monitors = list.map([writer, ..readers], process.monitor)
    process.spawn_unlinked(fn() {
      case reader_stops {
        True ->
          store.snapshot(database, fn(_) { process.send_exit(process.self()) })
        False ->
          store.query(database, fn(_) { process.send_exit(process.self()) })
      }
    })
    list.each(monitors, fn(monitor) {
      let assert Ok(_) =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(down) { down })
        |> process.selector_receive(30_000)
        as "connection owner survived store failure"
    })
    scratch.remove_database(path)
  })
}

pub fn file_uri_uses_the_same_database_for_readers_test() -> Nil {
  let path = scratch.database() <> " ?#"
  let assert Ok(database) =
    store_fixture.start_with_schema(
      "file:" <> uri.percent_encode(path),
      schema,
      core_store.tables(),
    )
  store.snapshot(database, count) |> should.equal(Ok(1))
  let assert Error(_) =
    store.snapshot(database, fn(db) {
      albedo_sqlite.exec(
        "PRAGMA query_only=OFF; INSERT INTO samples VALUES(2)",
        on: db,
      )
    })
  store.snapshot(database, count) |> should.equal(Ok(1))
  let assert Error(_) =
    store_fixture.read(
      database,
      "INSERT INTO samples VALUES(2) RETURNING value",
      [],
      decode.dynamic,
    )
  store_fixture.read(
    database,
    "SELECT COUNT(*) FROM samples",
    [],
    decode.field(0, decode.int, decode.success),
  )
  |> should.equal(Ok([1]))
  assert store.close(database) == Ok(Nil)
  scratch.remove_database(path)
}

/// Each connection runs queries whose statements wait for the garbage
/// collector, and a connection closed with one outstanding stays open after
/// `sqlight.close`. `close` returns only once all of them are closed, so the
/// last close has already moved the log into the database and removed its
/// `-wal` and `-shm` files. The startup check for breaking migrations reads
/// those files next and refuses a log with commits but no index.
pub fn a_closed_store_leaves_only_its_database_file_test() -> Nil {
  let path = scratch.database()
  let assert Ok(database) =
    store_fixture.start_with_schema(path, schema, core_store.tables())
  store_fixture.write(database, "INSERT INTO samples VALUES(2)", [])
  |> should.equal(Ok(Nil))
  store.query(database, count) |> should.equal(Ok(2))
  store.snapshot(database, count) |> should.equal(Ok(2))
  store_fixture.read(
    database,
    "SELECT COUNT(*) FROM samples",
    [],
    decode.field(0, decode.int, decode.success),
  )
  |> should.equal(Ok([2]))
  assert store.close(database) == Ok(Nil)
  list.filter(["-wal", "-shm"], fn(suffix) { is_file(path <> suffix) })
  |> should.equal([])
  scratch.remove_database(path)
}

@external(erlang, "filelib", "is_file")
fn is_file(path: String) -> Bool

/// A schema batch spans writer calls; HTTP cannot install synthetic failing DDL.
pub fn schema_batch_rolls_back_a_failed_owner_and_nested_transaction_test() -> Nil {
  let assert Ok(database) =
    store_fixture.start_with_schema(":memory:", schema, core_store.tables())
  let assert Ok(_) =
    store.initialise(database, fn() {
      use _ <- result.try(
        store.query(database, fn(db) {
          store.transaction(db, fn() {
            albedo_sqlite.exec("INSERT INTO samples VALUES(2)", on: db)
          })
        }),
      )
      let assert Error(_) =
        store.initialise(database, fn() {
          use _ <- result.try(
            store.query(database, albedo_sqlite.exec(
              "INSERT INTO samples VALUES(3)",
              on: _,
            )),
          )
          Error("owner failed")
        })
      Ok(Nil)
    })
  store.query(database, count) |> should.equal(Ok(2))
  let assert Error(_) =
    store.initialise(database, fn() {
      use _ <- result.try(
        store.query(database, albedo_sqlite.exec(
          "INSERT INTO samples VALUES(4)",
          on: _,
        )),
      )
      Error("batch failed")
    })
  store.query(database, count) |> should.equal(Ok(2))
  assert store.close(database) == Ok(Nil)
}

/// Starts `body` when the caller sends to the returned subject. The worker
/// owns that subject, so a test can trace its sends before releasing it.
fn spawn_gated(body: fn() -> Nil) -> #(process.Pid, process.Subject(Nil)) {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let go = process.new_subject()
      process.send(ready, go)
      let assert Ok(Nil) = process.receive(go, 30_000)
      body()
    })
  let assert Ok(go) = process.receive(ready, 30_000)
  #(pid, go)
}

pub fn registration_behind_a_batch_runs_before_close_test() -> Nil {
  let assert Ok(database) =
    store_fixture.start_with_schema(":memory:", schema, core_store.tables())
  let writer = store.owner(database)
  let events = process.new_subject()
  let registered = process.new_subject()
  let #(registrar, registrar_go) =
    spawn_gated(fn() {
      store.query_then(
        database,
        fn(connection) {
          albedo_sqlite.exec("INSERT INTO samples VALUES(2)", on: connection)
        },
        fn(_) { process.send(events, "first") },
      )
      let result =
        store.stop_before_close(database, fn() { process.send(events, "stop") })
      process.send(registered, result)
    })
  let closed = process.new_subject()
  let #(closer, closer_go) =
    spawn_gated(fn() {
      assert store.close(database) == Ok(Nil)
      process.send(closed, Nil)
    })
  suspend(writer)
  trace_sends(registrar)
  process.send(registrar_go, Nil)
  await_sends(registrar, writer, 2)
  process.receive(registered, 0) |> should.be_error
  store.query_then(
    database,
    fn(connection) {
      albedo_sqlite.exec("INSERT INTO samples VALUES(3)", on: connection)
    },
    fn(_) { process.send(events, "second") },
  )
  trace_sends(closer)
  process.send(closer_go, Nil)
  await_sends(closer, writer, 1)
  resume(writer)
  process.receive(registered, 30_000) |> should.equal(Ok(Ok(Nil)))
  process.receive(closed, 30_000) |> should.equal(Ok(Nil))
  process.receive(events, 30_000) |> should.equal(Ok("first"))
  process.receive(events, 30_000) |> should.equal(Ok("second"))
  process.receive(events, 30_000) |> should.equal(Ok("stop"))
}

pub fn stop_callbacks_run_newest_first_when_one_raises_test() -> Nil {
  let assert Ok(database) =
    store_fixture.start_with_schema(":memory:", schema, core_store.tables())
  let events = process.new_subject()
  store.stop_before_close(database, fn() { process.send(events, "oldest") })
  |> should.equal(Ok(Nil))
  store.stop_before_close(database, fn() {
    process.send(events, "middle")
    panic as "stop callback failed"
  })
  |> should.equal(Ok(Nil))
  store.stop_before_close(database, fn() { process.send(events, "newest") })
  |> should.equal(Ok(Nil))
  assert store.close(database) == Ok(Nil)
  process.receive(events, 30_000) |> should.equal(Ok("newest"))
  process.receive(events, 30_000) |> should.equal(Ok("middle"))
  process.receive(events, 30_000) |> should.equal(Ok("oldest"))
}

pub fn registration_queued_behind_close_is_refused_test() -> Nil {
  let assert Ok(database) =
    store_fixture.start_with_schema(":memory:", schema, core_store.tables())
  let writer = store.owner(database)
  let stopped = process.new_subject()
  let closed = process.new_subject()
  let #(closer, closer_go) =
    spawn_gated(fn() {
      assert store.close(database) == Ok(Nil)
      process.send(closed, Nil)
    })
  let registered = process.new_subject()
  let #(registrar, registrar_go) =
    spawn_gated(fn() {
      let result =
        store.stop_before_close(database, fn() { process.send(stopped, Nil) })
      process.send(registered, result)
    })
  suspend(writer)
  trace_sends(closer)
  process.send(closer_go, Nil)
  await_sends(closer, writer, 1)
  trace_sends(registrar)
  process.send(registrar_go, Nil)
  await_sends(registrar, writer, 1)
  process.receive(registered, 0) |> should.be_error
  resume(writer)
  process.receive(registered, 30_000)
  |> should.equal(Ok(Error("the store stopped")))
  process.receive(closed, 30_000) |> should.equal(Ok(Nil))
  process.receive(stopped, 0) |> should.be_error
}

pub fn registration_waiting_on_a_store_that_dies_is_released_test() -> Nil {
  let assert Ok(database) =
    store_fixture.start_with_schema(":memory:", schema, core_store.tables())
  let writer = store.owner(database)
  let stopped = process.new_subject()
  let registered = process.new_subject()
  let #(registrar, registrar_go) =
    spawn_gated(fn() {
      let result =
        store.stop_before_close(database, fn() { process.send(stopped, Nil) })
      process.send(registered, result)
    })
  suspend(writer)
  trace_sends(registrar)
  process.send(registrar_go, Nil)
  await_sends(registrar, writer, 1)
  let writer_down = process.monitor(writer)
  process.unlink(writer)
  process.kill(writer)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(writer_down, fn(down) { down })
    |> process.selector_receive(30_000)
    as "the store writer is still running"
  process.receive(registered, 30_000)
  |> should.equal(Ok(Error("the store stopped")))
  process.receive(stopped, 0) |> should.be_error
}

pub fn registration_from_the_writer_is_refused_test() -> Nil {
  let assert Ok(database) =
    store_fixture.start_with_schema(":memory:", schema, core_store.tables())
  let stopped = process.new_subject()
  store.query(database, fn(_) {
    store.stop_before_close(database, fn() { process.send(stopped, Nil) })
  })
  |> should.equal(Error(
    "the store writer cannot register its own stop callback",
  ))
  store.query(database, count) |> should.equal(Ok(1))
  assert store.close(database) == Ok(Nil)
  process.receive(stopped, 0) |> should.be_error
}

pub fn a_connection_owner_death_stops_the_store_with_work_pending_test() -> Nil {
  list.each([False, True], fn(kill_checkpoint) {
    let path = scratch.database()
    let assert Ok(database) =
      store_fixture.start_with_schema(path, schema, core_store.tables())
    let writer = store.owner(database)
    let writer_down = process.monitor(writer)
    process.unlink(writer)
    use <- with_store_cleanup(writer, path)
    let gate = hold_writer(database)
    store.query_then(
      database,
      fn(connection) {
        albedo_sqlite.exec("INSERT INTO samples VALUES(2)", on: connection)
      },
      fn(_) { Nil },
    )
    case kill_checkpoint {
      False -> {
        process.spawn_unlinked(fn() {
          store.snapshot(database, fn(_) { process.send_exit(process.self()) })
        })
        Nil
      }
      True -> {
        process.kill(checkpoint_pid(writer))
        Nil
      }
    }
    process.send(gate, Nil)
    let assert Ok(_) =
      process.new_selector()
      |> process.select_specific_monitor(writer_down, fn(down) { down })
      |> process.selector_receive(30_000)
      as "the store writer survived a connection owner death"
  })
}

fn hold_writer(database: store.Store) -> process.Subject(Nil) {
  let entered = process.new_subject()
  process.spawn_unlinked(fn() {
    store.query(database, fn(_) {
      let gate = process.new_subject()
      process.send(entered, gate)
      let assert Ok(Nil) = process.receive(gate, 30_000)
      Nil
    })
  })
  let assert Ok(gate) = process.receive(entered, 30_000)
  gate
}
