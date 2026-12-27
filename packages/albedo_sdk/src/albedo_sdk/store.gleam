//// One ordered writer and a fixed pool of read-only snapshot connections.
////
//// A store also carries the typed operations over core's tables that its
//// host started it with (`sdk/core_tables`), so every handle on it reaches
//// them.

import albedo_clock
import albedo_process
import albedo_process/actor_call
import albedo_process/atomic.{type Atomic}
import albedo_process/local
import albedo_protect
import albedo_sdk/core_tables
import albedo_sdk/generated/sql/store_sql
import albedo_sdk/log
import albedo_sdk/observation
import albedo_sqlite
import albedo_sqlite/checkpoint
import albedo_sqlite/readers
import albedo_sqlite/schema
import gleam/bool
import gleam/dynamic
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/uri
import sqlight

/// Logs callbacks that hold a connection this long, with their caller.
const slow_ms = 1000

pub opaque type Store {
  Store(
    writer: Subject(Message),
    owner: process.Pid,
    readers: Option(readers.Pool),
    captures: Option(readers.Pool),
    tables: core_tables.Tables,
    closed: Closed,
  )
}

type FileConnections {
  FileConnections(
    readers: readers.Pool,
    captures: readers.Pool,
    checkpoint: checkpoint.Checkpoint,
  )
}

/// `run` does its work and answers what delivers its result; the writer
/// delivers only after the work is committed. An `alone` run manages its own
/// transaction state across messages and is never grouped.
type Message {
  Run(
    caller: process.Pid,
    callback: String,
    alone: Bool,
    run: fn(sqlight.Connection) -> #(Bool, fn() -> Nil),
    queued: Option(Int),
  )
  Close(Subject(Result(Nil, String)))
  StopBeforeClose(reply: Subject(Nil), stop: fn() -> Nil)
  ReaderStopped
  CheckpointStopped
}

type State {
  State(
    db: sqlight.Connection,
    resources: Option(FileConnections),
    subject: Subject(Message),
    users: List(fn() -> Nil),
    closed: Closed,
  )
}

/// The error returned by fallible operations on a stopped store.
const closed = "the store stopped"

/// Opens the writer and configures it before starting readers and the
/// checkpointer. If configuration fails, closes the writer before returning.
pub fn start(
  path: String,
  configure: fn(sqlight.Connection) -> Result(Nil, String),
  tables: core_tables.Tables,
) -> Result(Store, actor.StartError) {
  let closed = new_closed()
  actor.new_with_initialiser(60_000, fn(subject) {
    albedo_process.label(atom.create("albedo_store"), path)
    use db <- result.try(sqlight.open(path) |> result.map_error(string.inspect))
    hold_connection(db)
    let prepared = {
      use _ <- result.try(albedo_protect.guarded(fn() { configure(db) }))
      open_connections(db)
    }
    case prepared {
      Error(error) -> {
        let _closed = albedo_sqlite.close(db)
        Error(error)
      }
      Ok(resources) -> {
        let pool =
          option.map(resources, fn(connections) { connections.readers })
        let selector = build_selector(subject, resources)
        Ok(
          actor.initialised(State(db, resources, subject, [], closed))
          |> actor.selecting(selector)
          |> actor.returning(Store(
            subject,
            process.self(),
            pool,
            option.map(resources, fn(connections) { connections.captures }),
            tables,
            closed,
          )),
        )
      }
    }
  })
  |> actor.on_message(handle_message)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

fn build_selector(
  subject: Subject(Message),
  resources: Option(FileConnections),
) -> process.Selector(Message) {
  let selector = process.new_selector() |> process.select(subject)
  case resources {
    None -> selector
    Some(connections) ->
      selector
      |> process.select_specific_monitor(
        process.monitor(readers.owner(connections.readers)),
        fn(_) { ReaderStopped },
      )
      |> process.select_specific_monitor(
        process.monitor(readers.owner(connections.captures)),
        fn(_) { ReaderStopped },
      )
      |> process.select_specific_monitor(
        process.monitor(checkpoint.owner(connections.checkpoint)),
        fn(_) { CheckpointStopped },
      )
  }
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  let State(db, resources, subject, users, closed) = state
  case message {
    Run(queued:, ..) as first -> {
      // Dispatch to a group ends the wait, even when the group later
      // rolls back and the writer reruns each callback on its own.
      observation.elapsed(observation.WriterWait, queued)
      let finish = observation.writer_group()
      let leftover = group(db, subject, first)
      finish()
      case leftover {
        None -> actor.continue(state)
        Some(next) -> handle_message(state, next)
      }
    }
    StopBeforeClose(reply, stop) -> {
      let updated = State(db, resources, subject, [stop, ..users], closed)
      process.send(reply, Nil)
      actor.continue(updated)
    }
    ReaderStopped -> actor.stop_abnormal("storage reader stopped")
    CheckpointStopped -> actor.stop_abnormal("storage checkpoint stopped")
    Close(reply) -> close_connections(db, resources, users, closed, reply)
  }
}

/// Most runs in a batch: enough that a burst shares a commit, few enough
/// that the first caller is not kept waiting behind a long queue.
const batch_runs = 64

/// Stops the store's users, latest first, then closes its connections and
/// records that they are closed, so a later close of the stopped store can
/// tell this exit from a crash.
fn close_connections(
  db: sqlight.Connection,
  resources: Option(FileConnections),
  users: List(fn() -> Nil),
  closed: Closed,
  reply: Subject(Result(Nil, String)),
) -> actor.Next(State, Message) {
  list.each(users, fn(stop) {
    let _stopped = albedo_protect.guarded(fn() { Ok(stop()) })
    Nil
  })
  // Every connection is closed, whatever an earlier one answered, and the
  // first refusal is the answer. Only a close every connection accepted
  // marks the store closed.
  let pools = case resources {
    Some(connections) -> [
      readers.close(connections.captures),
      readers.close(connections.readers),
      checkpoint.close(connections.checkpoint),
    ]
    None -> []
  }
  let writer = albedo_sqlite.close(db) |> result.map_error(string.inspect)
  let outcome =
    list.append(pools, [writer]) |> result.all |> result.replace(Nil)
  case outcome {
    Ok(Nil) -> mark_closed(closed)
    Error(_) -> Nil
  }
  process.send(reply, outcome)
  actor.stop()
}

/// Whether the writer finished closing every connection: one cell shared by
/// every copy of the `Store`, set by the writer as its last step.
type Closed =
  Atomic

fn new_closed() -> Closed {
  atomic.new(1)
}

fn mark_closed(closed: Closed) -> Nil {
  atomic.put(closed, 1, 1)
}

fn is_closed(closed: Closed) -> Bool {
  atomic.get(closed, 1) == 1
}

/// Runs `first` and every run already queued behind it in one transaction,
/// then delivers their results: a burst of writes pays for one commit, and
/// nothing is acknowledged before that commit. A lone run, or one that must
/// manage its own transaction, runs as it is. Returns the first message met
/// while gathering that could not join the batch, for the caller to handle
/// in mailbox order after the batch.
fn group(
  db: sqlight.Connection,
  subject: Subject(Message),
  first: Message,
) -> Option(Message) {
  let queued = case first, albedo_sqlite.autocommit(db) {
    Run(alone: False, ..), True -> gather(subject, [], batch_runs - 1)
    _, _ -> #([], None)
  }
  case queued {
    #([], leftover) -> {
      deliver([run_one(db, first)])
      leftover
    }
    #(rest, leftover) -> {
      let delivered = run_batch(db, [first, ..rest])
      deliver(delivered)
      leftover
    }
  }
}

fn run_batch(
  db: sqlight.Connection,
  batch: List(Message),
) -> List(fn() -> Nil) {
  case run_batch_grouped(db, batch) {
    Ok(results) -> {
      observation.count(observation.StoreBatchCommitted)
      results
    }
    // Nothing was acknowledged: each run again on its own, so each
    // caller hears its own outcome.
    Error(_) -> {
      observation.count(observation.StoreBatchFallback)
      list.map(batch, run_one(db, _))
    }
  }
}

fn run_batch_grouped(
  db: sqlight.Connection,
  batch: List(Message),
) -> Result(List(fn() -> Nil), String) {
  use _ <- result.try(store_sql.begin_write(db:))
  let outcome = {
    use results <- result.try(
      list.try_map(batch, fn(run) {
        use _ <- result.try(store_sql.begin_group(db:))
        let result = run_one(db, run)
        use _ <- result.map(store_sql.release_group(db:))
        result
      }),
    )
    let committing = albedo_clock.monotonic_ms()
    let started = observation.timer()
    let committed = store_sql.commit_write(db:)
    observation.elapsed(observation.BatchCommit, started)
    log_commit(list.length(batch), committing)
    use _ <- result.map(committed)
    results
  }
  case outcome {
    Ok(results) -> Ok(results)
    Error(error) -> {
      let _rolled_back = store_sql.rollback(db:)
      Error(error)
    }
  }
}

/// Takes runs already in the mailbox, without waiting, up to `room`; stops
/// at the first message that cannot join the batch, and hands that back.
fn gather(
  subject: Subject(Message),
  taken: List(Message),
  room: Int,
) -> #(List(Message), Option(Message)) {
  case room {
    0 -> #(list.reverse(taken), None)
    _ ->
      case process.receive(subject, 0) {
        Error(Nil) -> #(list.reverse(taken), None)
        Ok(Run(alone: False, queued:, ..) as run) -> {
          observation.elapsed(observation.WriterWait, queued)
          gather(subject, [run, ..taken], room - 1)
        }
        Ok(other) -> #(list.reverse(taken), Some(other))
      }
  }
}

fn run_one(db: sqlight.Connection, message: Message) -> fn() -> Nil {
  case message {
    Run(caller, callback, _, run, ..) -> {
      let began = albedo_clock.monotonic_ms()
      let _cleared = take_committed()
      let started = observation.timer()
      let #(keep_committed, delivery) = run(db)
      observation.elapsed(observation.WriterCallback, started)
      let committed = take_committed()
      log_duration(caller, callback, began)
      albedo_process.collect_over(131_072)
      fn() { deliver_run(delivery, keep_committed, committed) }
    }
    _ -> fn() { Nil }
  }
}

fn deliver_run(
  delivery: fn() -> Nil,
  keep_committed: Bool,
  committed: List(fn() -> Nil),
) -> Nil {
  delivery()
  use <- bool.guard(when: !keep_committed, return: Nil)
  list.each(committed, fn(callback) { callback() })
}

fn deliver(deliveries: List(fn() -> Nil)) -> Nil {
  list.each(deliveries, fn(delivery) { delivery() })
}

fn open_connections(
  db: sqlight.Connection,
) -> Result(Option(FileConnections), String) {
  use path <- result.try(schema.main_database_path(db))
  case path {
    "" -> Ok(None)
    _ -> {
      use modes <- result.try(store_sql.enable_wal(db:))
      case list.first(modes) {
        Ok(Some("wal")) -> open_wal_connections(db, path)
        Error(_) | Ok(None) -> Error("database journal mode is unavailable")
        Ok(Some(_)) -> Error("file-backed storage requires WAL")
      }
    }
  }
}

fn open_wal_connections(
  db: sqlight.Connection,
  path: String,
) -> Result(Option(FileConnections), String) {
  // The checkpoint worker backfills; a WAL a pinned reader let grow
  // is cut back to this size when the writer next restarts it.
  use _ <- result.try(store_sql.configure_writer(db:))
  let uri = "file:" <> uri.percent_encode(path)
  let read_only = uri <> "?mode=ro&cache=private"
  use pool <- result.try(
    readers.start(read_only, 4) |> result.map_error(string.inspect),
  )
  case readers.start(read_only, 1) |> result.map_error(string.inspect) {
    Error(error) -> {
      let _closed_pool = readers.close(pool)
      Error(error)
    }
    Ok(captures) ->
      case
        checkpoint.start_observed(
          uri <> "?mode=rw&cache=private",
          path,
          observation.checkpoint,
        )
        |> result.map_error(string.inspect)
      {
        Ok(worker) -> Ok(Some(FileConnections(pool, captures, worker)))
        Error(error) -> {
          let _closed_captures = readers.close(captures)
          let _closed_pool = readers.close(pool)
          Error(error)
        }
      }
  }
}

/// A group's commit syncs the WAL for every run in it; a slow disk shows here
/// rather than in any one callback.
fn log_commit(runs: Int, began: Int) -> Nil {
  let held = albedo_clock.monotonic_ms() - began
  case held >= slow_ms {
    True ->
      log.warning(
        "store: committing "
        <> int.to_string(runs)
        <> " grouped runs took "
        <> int.to_string(held)
        <> " ms",
      )
    False -> Nil
  }
}

fn log_duration(caller: process.Pid, callback: String, began: Int) -> Nil {
  let held = albedo_clock.monotonic_ms() - began
  case held >= slow_ms {
    True ->
      log.warning(
        "store: one query held the store "
        <> int.to_string(held)
        <> " ms for "
        <> albedo_protect.describe(caller_label(caller))
        <> " in "
        <> callback,
      )
    False -> Nil
  }
}

/// The operations over core's tables the host started this store with.
pub fn tables(store: Store) -> core_tables.Tables {
  store.tables
}

pub fn owner(store: Store) -> process.Pid {
  store.owner
}

/// Why a close returned before the store confirmed it.
pub type CloseError {
  /// The writer did not finish closing within the wait. The close stays
  /// queued behind the writer's earlier work and still happens, but the
  /// database files are not yet in their final state.
  CloseTimedOut
  /// The writer stopped without closing its connections, such as a crash
  /// while waiting for a read pool to close, or SQLite refused to close one
  /// of them. Connections may still be open.
  CloseFailed
}

/// Stops the store's users, then closes its read pools, its checkpointer and
/// its writer, and returns `Ok(Nil)` once every connection is closed. A file
/// database with no other connection is then whole: its last close moved the
/// log into it and removed the `-wal` and `-shm` files. Waits at most five
/// seconds; see `close_within`.
pub fn close(store: Store) -> Result(Nil, CloseError) {
  close_within(store, 5000)
}

/// `close`, waiting at most `milliseconds` for the writer to confirm it.
/// A store that an earlier close already finished answers `Ok(Nil)`, so
/// closing twice is safe. `Error(CloseTimedOut)` means the close is still
/// queued, and `Error(CloseFailed)` that the writer stopped without closing
/// its connections. A caller that must leave the files whole, such as a
/// shutdown about to halt, has to report either rather than carry on as if
/// the store were closed.
pub fn close_within(
  store: Store,
  milliseconds: Int,
) -> Result(Nil, CloseError) {
  let Store(subject, closed:, ..) = store
  case actor_call.try_call(subject, waiting: milliseconds, sending: Close) {
    Ok(Ok(Nil)) -> Ok(Nil)
    Ok(Error(_)) -> Error(CloseFailed)
    Error(actor_call.TimedOut) -> Error(CloseTimedOut)
    Error(actor_call.CalleeDown) ->
      case is_closed(closed) {
        True -> Ok(Nil)
        False -> Error(CloseFailed)
      }
  }
}

/// Runs `stop` when the store closes, before its connections close, so a
/// process that reads the store on its own schedule is gone first. `stop` runs
/// in the store's process: it must not use the store, and every `stop` shares
/// the close's five seconds. Returns `Ok(Nil)` only once the writer has stored
/// the callback; it returns an error when the store closes or stops before
/// storing it, and when the caller is the writer itself, which could not wait
/// for its own answer. Callbacks run newest first when the store closes.
pub fn stop_before_close(
  store: Store,
  stop: fn() -> Nil,
) -> Result(Nil, String) {
  let Store(subject, ..) = store
  let caller = process.self()
  case process.subject_owner(subject) {
    Ok(owner) if owner == caller ->
      Error("the store writer cannot register its own stop callback")
    _ ->
      case
        actor_call.await_reply(subject, fn(reply) {
          StopBeforeClose(reply, stop)
        })
      {
        Ok(Nil) -> Ok(Nil)
        Error(_) -> Error(closed)
      }
  }
}

/// The result of `run` in the store. A queued `run` executes even after its
/// caller stopped waiting, so a deadline would report a failure for work that
/// still happens: the caller waits as long as the store is alive.
pub fn query(store: Store, run: fn(sqlight.Connection) -> a) -> a {
  submit(store, False, run)
}

/// Queues `run` on the writer and returns at once. `delivered` gets the result
/// in the writer's process after the commit, or never if the store stops
/// first: for an actor that must not wait for a commit before its next message.
/// `run` may call `query` on this store, which then runs inline in its batch.
pub fn query_then(
  store: Store,
  run: fn(sqlight.Connection) -> a,
  delivered: fn(a) -> Nil,
) -> Nil {
  let Store(writer, ..) = store
  process.send(writer, run_message(False, run, delivered))
}

/// What `subject` receives from a run the actor `owner` queued with
/// `query_then`, waiting as long as both it and the store live; `Error(Nil)`
/// once either stops.
pub fn await_delivery(
  store: Store,
  subject: Subject(a),
  owner: process.Pid,
) -> Result(a, Nil) {
  let Store(writer, ..) = store
  use writer <- result.try(process.subject_owner(writer))
  let watching = [process.monitor(owner), process.monitor(writer)]
  let answer =
    list.fold(
      watching,
      process.new_selector() |> process.select_map(subject, Ok),
      fn(selector, monitor) {
        process.select_specific_monitor(selector, monitor, fn(_) { Error(Nil) })
      },
    )
    |> process.selector_receive_forever
  list.each(watching, process.demonitor_process)
  answer
}

/// Queues `run` on the writer as a run of its own, outside any batch, and
/// returns at once. A test holds the writer with a `run` that blocks, then
/// lets it through one batch at a time.
@internal
pub fn queue_alone(store: Store, run: fn(sqlight.Connection) -> Nil) -> Nil {
  let Store(writer, ..) = store
  process.send(writer, run_message(True, run, fn(_) { Nil }))
}

/// `query` for a run that opens or closes a transaction it leaves to a later
/// run, which a shared batch transaction would break.
fn query_alone(store: Store, run: fn(sqlight.Connection) -> a) -> a {
  submit(store, True, run)
}

fn submit(store: Store, alone: Bool, run: fn(sqlight.Connection) -> a) -> a {
  try_submit(store, alone, run) |> result.replace_error(closed) |> require_ok
}

fn require_ok(result: Result(a, String)) -> a {
  case result {
    Ok(value) -> value
    Error(message) -> {
      // nolint: avoid_panic -- Public query/snapshot APIs return generic a and must fail rather than run or return outside a valid transaction on a live store.
      panic as message
    }
  }
}

/// `submit`, or `Error(Nil)` when the store closed before answering.
fn try_submit(
  store: Store,
  alone: Bool,
  run: fn(sqlight.Connection) -> a,
) -> Result(a, Nil) {
  let Store(writer, ..) = store
  // A run already on this store's writer (one `query_then` queued) runs
  // inline, inside the batch it belongs to.
  case process.subject_owner(writer) == Ok(process.self()), held_connection() {
    True, Ok(db) -> Ok(run(db))
    _, _ ->
      call_subject(writer, fn(reply) {
        run_message(alone, run, process.send(reply, _))
      })
  }
}

fn run_message(
  alone: Bool,
  run: fn(sqlight.Connection) -> a,
  delivered: fn(a) -> Nil,
) -> Message {
  Run(
    process.self(),
    albedo_process.callback_name(run),
    alone,
    fn(db) {
      let value = run(db)
      #(True, fn() { delivered(value) })
    },
    observation.timer(),
  )
}

/// Loans the separate capture lane until its callback returns. No actor may
/// wait for this lane: the callback can itself wait for a session actor.
/// A process other than the caller that runs queries on the lent connection
/// calls `albedo_sqlite.release` before the loan ends, so the lane's close
/// stays complete.
/// Private in-memory stores have no loan; their actor uses the writer instead.
pub fn capture_snapshot(
  store: Store,
  run: fn(Option(sqlight.Connection)) -> a,
) -> a {
  case store.captures {
    None -> run(None)
    Some(pool) ->
      in_snapshot(pool, observation.CaptureWait, fn(db) { run(Some(db)) })
  }
}

/// Runs a callback on one independent read connection in one read snapshot.
pub fn snapshot(store: Store, run: fn(sqlight.Connection) -> a) -> a {
  let Store(readers: pool, ..) = store
  case pool {
    None -> query_alone(store, read_only(_, run))
    Some(pool) -> in_snapshot(pool, observation.ReaderWait, run)
  }
}

/// `run` in one read-only transaction on a private in-memory store's writer.
fn read_only(db: sqlight.Connection, run: fn(sqlight.Connection) -> a) -> a {
  store_sql.begin_memory_snapshot(db:) |> require_ok
  let value = run(db)
  store_sql.end_memory_snapshot(db:) |> require_ok
  value
}

/// `run` in one read transaction on a connection from `pool`; panics once the
/// store has closed, since `run` chooses the result type.
fn in_snapshot(
  pool: readers.Pool,
  wait: observation.Duration,
  run: fn(sqlight.Connection) -> a,
) -> a {
  run_reader(pool, wait, fn(db) {
    store_sql.begin_read(db:) |> require_ok
    let value = run(db)
    store_sql.rollback(db:) |> require_ok
    value
  })
  |> result.replace_error(closed)
  |> require_ok
}

/// End the wait at admission, before opening a snapshot or running any SQL.
fn run_reader(
  pool: readers.Pool,
  wait: observation.Duration,
  run: fn(sqlight.Connection) -> a,
) -> Result(a, Nil) {
  case observation.timer() {
    None -> readers.run(pool, run)
    Some(_) as queued ->
      readers.run(pool, fn(db) {
        observation.elapsed(wait, queued)
        run(db)
      })
  }
}

fn call_subject(
  subject: Subject(message),
  make: fn(Subject(a)) -> message,
) -> Result(a, Nil) {
  use owner <- result.try(process.subject_owner(subject))
  let monitor = process.monitor(owner)
  let reply = process.new_subject()
  process.send(subject, make(reply))
  let answer =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive_forever
  process.demonitor_process(monitor)
  answer
}

/// Runs a fallible operation on the writer, or returns an error if it closed.
/// Pass a generated write with `db: _` to run one statement. For a group of
/// statements that must succeed together, call `transaction` in the callback.
pub fn writing(
  store: Store,
  run: fn(sqlight.Connection) -> Result(a, String),
) -> Result(a, String) {
  try_submit_writing(store, False, run)
  |> result.replace_error(closed)
  |> result.flatten
}

/// Runs `run` on the writer. A run that fails keeps the notifications it
/// asked for: outside a transaction, what it wrote before failing commits
/// all the same, and a `transaction` it rolled back has already dropped its
/// own. A notification is a wake-up to read again, so a spare one costs a
/// read, while a lost one leaves a committed write unannounced.
fn run_writing(
  db: sqlight.Connection,
  run: fn(sqlight.Connection) -> Result(a, String),
) -> Result(a, String) {
  run(db)
}

fn try_submit_writing(
  store: Store,
  alone: Bool,
  run: fn(sqlight.Connection) -> Result(a, String),
) -> Result(Result(a, String), Nil) {
  let Store(writer, ..) = store
  case process.subject_owner(writer) == Ok(process.self()), held_connection() {
    True, Ok(db) -> Ok(run_writing(db, run))
    _, _ ->
      call_subject(writer, fn(reply) {
        fallible_run_message(alone, run, process.send(reply, _))
      })
  }
}

fn fallible_run_message(
  alone: Bool,
  run: fn(sqlight.Connection) -> Result(a, String),
  delivered: fn(Result(a, String)) -> Nil,
) -> Message {
  Run(
    process.self(),
    albedo_process.callback_name(run),
    alone,
    fn(db) {
      let value = run_writing(db, run)
      #(True, fn() { delivered(value) })
    },
    observation.timer(),
  )
}

/// Runs a fallible operation on a reader, or returns an error if it closed.
/// Pass a generated read with `db: _` to run one statement. Use `snapshot`
/// when multiple reads must see the same committed state.
pub fn reading(
  store: Store,
  run: fn(sqlight.Connection) -> Result(a, String),
) -> Result(a, String) {
  case store.readers {
    None -> try_submit(store, True, read_only(_, run))
    Some(pool) -> run_reader(pool, observation.ReaderWait, run)
  }
  |> result.replace_error(closed)
  |> result.flatten
}

/// Runs `callback` on the writer once the write `db` belongs to commits, right
/// after that write's caller has its answer. Only a rollback drops it: a
/// rolled-back `transaction`, or a batch commit that failed before its runs
/// are retried. A `writing` run that answers `Error` without rolling back
/// keeps it, because what it wrote commits. Call it inside a `query`,
/// `query_then` or `writing` run. `callback` must only send or update
/// fixed atomic observations. Never block or make a store call here.
pub fn after_commit(_db: sqlight.Connection, callback: fn() -> Nil) -> Nil {
  register_committed(callback)
}

/// Commits `body` on success and rolls it back on failure. Nested calls use
/// a savepoint; an outer transaction acquires the write lock immediately.
pub fn transaction(
  db: sqlight.Connection,
  body: fn() -> Result(a, String),
) -> Result(a, String) {
  transaction_with(db, fn(error) { error }, body)
}

/// `transaction` for a body that fails with the caller's own error type:
/// any error of `body` rolls it back and is answered as it is, and `failed`
/// turns a failure to begin or commit into that type.
pub fn transaction_with(
  db: sqlight.Connection,
  failed: fn(String) -> e,
  body: fn() -> Result(a, e),
) -> Result(a, e) {
  let #(begin, commit, rollback) = case albedo_sqlite.autocommit(db) {
    True -> #(store_sql.begin_write, store_sql.commit_write, store_sql.rollback)
    False -> #(
      store_sql.begin_nested,
      store_sql.commit_nested,
      store_sql.rollback_nested,
    )
  }
  use _ <- result.try(begin(db) |> result.map_error(failed))
  // A rolled-back body committed nothing, so nobody hears of it.
  let registered = committed_mark()
  case body() {
    Ok(value) ->
      case commit(db) {
        Ok(_) -> Ok(value)
        Error(error) -> {
          let _rolled_back = rollback(db)
          committed_restore(registered)
          Error(failed(error))
        }
      }
    Error(error) -> {
      let _rolled_back = rollback(db)
      committed_restore(registered)
      Error(error)
    }
  }
}

/// Batches schema before normal writers start. The callback uses writer queries;
/// an in-memory store must not admit snapshots until this returns.
pub fn initialise(
  store: Store,
  body: fn() -> Result(a, String),
) -> Result(a, String) {
  use _ <- result.try(query_alone(store, store_sql.begin_schema))
  case albedo_protect.guarded(body) {
    Ok(value) ->
      case query_alone(store, store_sql.commit_schema) {
        Ok(_) -> Ok(value)
        Error(error) -> {
          let _rolled_back = query_alone(store, store_sql.rollback_schema)
          Error(error)
        }
      }
    Error(error) -> {
      let _rolled_back = query_alone(store, store_sql.rollback_schema)
      Error(error)
    }
  }
}

/// The owner process's dictionary keys: the writer connection it keeps for
/// reentrant runs, and the callbacks a run asks for once its write commits.
type Held {
  AlbedoStoreConnection
  AlbedoStoreCommitted
}

fn connection_key() -> local.Key(Held, sqlight.Connection) {
  local.key("albedo_sdk/store", AlbedoStoreConnection)
}

fn committed_key() -> local.Key(Held, List(fn() -> Nil)) {
  local.key("albedo_sdk/store", AlbedoStoreCommitted)
}

fn hold_connection(db: sqlight.Connection) -> Nil {
  local.put(connection_key(), db)
}

fn held_connection() -> Result(sqlight.Connection, Nil) {
  local.get(connection_key()) |> option.to_result(Nil)
}

fn register_committed(callback: fn() -> Nil) -> Nil {
  let callbacks = case committed_mark() {
    Some(callbacks) -> [callback, ..callbacks]
    None -> [callback]
  }
  local.put(committed_key(), callbacks)
}

/// The callbacks registered since the last take, oldest first.
fn take_committed() -> List(fn() -> Nil) {
  case local.take(committed_key()) {
    Some(callbacks) -> list.reverse(callbacks)
    None -> []
  }
}

/// What is registered now, for a transaction to restore if it rolls back.
fn committed_mark() -> Option(List(fn() -> Nil)) {
  local.get(committed_key())
}

fn committed_restore(mark: Option(List(fn() -> Nil))) -> Nil {
  case mark {
    None -> {
      let _erased = local.take(committed_key())
      Nil
    }
    Some(callbacks) -> local.put(committed_key(), callbacks)
  }
}

@external(erlang, "proc_lib", "get_label")
fn caller_label(pid: process.Pid) -> dynamic.Dynamic
