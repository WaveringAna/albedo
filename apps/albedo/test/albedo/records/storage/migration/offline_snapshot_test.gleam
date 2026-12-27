//// The offline storage report copies the database and its WAL while the
//// daemon may still be writing, then reads the copy. It must report one
//// committed state or refuse and ask for a retry; a copy that mixes two
//// states reports totals no commit ever had. Commits here change a
//// session's pinned prompt, its transcript, or both, on separate pages; a
//// whole copy reports the session's total as some commit left it. Writers
//// commit and checkpoint between the copies of the two files, as only an
//// injected copy step can arrange.

import albedo/records/storage/accounting/storage_cli
import albedo_property
import albedo_sqlite
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/int
import gleam/json
import gleam/list
import gleam/string
import qcheck.{type Generator}
import sqlight

type Action {
  /// New sizes for the prompt, the transcript, or both.
  Commit(prompt: Bool, transcript: Bool)
  Passive
  Restart
  Truncate
}

pub fn a_copy_taken_while_the_store_changes_is_whole_or_refused_test() -> Nil {
  use #(before_db, before_wal) <- albedo_property.run(
    150,
    qcheck.tuple2(actions(), actions()),
  )
  check(before_db, before_wal)
}

/// The shrunk counterexample: after the database was copied, a checkpoint
/// restarted the WAL and a commit rewrote it in place, both within the same
/// second and at the same sizes, so the copy paired the old database with
/// the new WAL and reported a total no commit left.
pub fn a_wal_restarted_between_the_copies_is_not_paired_with_the_old_database_test() -> Nil {
  check([], [Restart, Commit(True, False), Commit(False, False)])
}

/// Copies the store with `before_db` done before the database file is
/// copied and `before_wal` before its WAL, and checks the outcome.
fn check(before_db: List(Action), before_wal: List(Action)) -> Nil {
  let home = scratch()
  let path = home <> "/albedo.sqlite"
  let _ = ensure_path(home <> "/scratch/")
  let assert Ok(writer) = sqlight.open(path)
  let assert Ok(Nil) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; PRAGMA busy_timeout=0;
       CREATE TABLE sessions(id TEXT);
       CREATE TABLE transcript(session TEXT, payload BLOB);
       CREATE TABLE session_prompts(session TEXT, kind TEXT, context BLOB);
       INSERT INTO sessions VALUES('s');
       INSERT INTO transcript VALUES('s', zeroblob(3000));
       INSERT INTO session_prompts VALUES('s', 'pinned', zeroblob(1000));
       PRAGMA wal_checkpoint(TRUNCATE);",
      writer,
    )
  // Commits after a full checkpoint: the database file is at its full size,
  // so a later checkpoint rewrites it in place, and the WAL has frames a
  // restart reuses.
  let counter = counter_start()
  list.each([Commit(True, True), Commit(True, False), Commit(False, True)], act(
    writer,
    counter,
    _,
  ))
  let committed = [total(writer)]
  let committed_ref = cell_new(committed)
  let copy = fn(source, target) {
    let actions = case string.ends_with(source, "-wal") {
      True -> before_wal
      False -> before_db
    }
    list.each(actions, fn(action) {
      act(writer, counter, action)
      cell_set(committed_ref, [total(writer), ..cell_get(committed_ref)])
    })
    case copy_file(source, target) {
      Ok(_) -> Ok(Nil)
      Error(_) -> Error("copy failed: " <> source)
    }
  }
  let outcome = storage_cli.snapshot_with(path, home <> "/scratch", copy)
  let committed = cell_get(committed_ref)
  let _ = albedo_sqlite.close(writer)
  let _ = del_dir_r(home)
  case outcome {
    Ok(report) -> {
      let assert [#("s", bytes)] = sessions(report)
      assert list.contains(committed, bytes)
        as {
          "reported " <> int.to_string(bytes) <> " bytes, which no commit left"
        }
      Nil
    }
    Error(reason) -> {
      assert string.starts_with(reason, "storage changed while copying")
        as reason
      Nil
    }
  }
}

fn act(writer: sqlight.Connection, counter: Dynamic, action: Action) -> Nil {
  let assert Ok(Nil) = case action {
    Commit(prompt:, transcript:) -> {
      let n = counter_next(counter)
      let set = fn(table, column, wanted, size) {
        case wanted {
          True ->
            "UPDATE "
            <> table
            <> " SET "
            <> column
            <> "=zeroblob("
            <> int.to_string(size)
            <> ");"
          False -> ""
        }
      }
      sqlight.exec(
        "BEGIN;"
          <> set("session_prompts", "context", prompt, 1000 + n * 7)
          <> set("transcript", "payload", transcript, 3000 + n * 13)
          <> "COMMIT;",
        writer,
      )
      |> result_nil
    }
    Passive -> checkpoint(writer, "PASSIVE")
    Restart -> checkpoint(writer, "RESTART")
    Truncate -> checkpoint(writer, "TRUNCATE")
  }
  Nil
}

/// The session's bytes as committed now.
fn total(writer: sqlight.Connection) -> Int {
  let assert Ok([bytes]) =
    sqlight.query(
      "SELECT (SELECT sum(length(context)) FROM session_prompts)+(SELECT sum(length(payload)) FROM transcript)",
      writer,
      [],
      decode.field(0, decode.int, decode.success),
    )
  bytes
}

fn checkpoint(writer: sqlight.Connection, mode: String) -> Result(Nil, Nil) {
  sqlight.query(
    "PRAGMA wal_checkpoint(" <> mode <> ")",
    writer,
    [],
    decode.success(Nil),
  )
  |> result_nil
}

fn result_nil(found: Result(a, b)) -> Result(Nil, Nil) {
  case found {
    Ok(_) -> Ok(Nil)
    Error(_) -> Error(Nil)
  }
}

fn sessions(report: json.Json) -> List(#(String, Int)) {
  let assert Ok(found) =
    json.parse(
      json.to_string(report),
      decode.field(
        "sessions",
        decode.list({
          use id <- decode.field("id", decode.string)
          use bytes <- decode.field("bytes", decode.int)
          decode.success(#(id, bytes))
        }),
        decode.success,
      ),
    )
  found
}

fn actions() -> Generator(List(Action)) {
  qcheck.generic_list(
    qcheck.from_weighted_generators(
      #(4, qcheck.map2(qcheck.bool(), qcheck.bool(), Commit)),
      [
        #(1, qcheck.return(Passive)),
        #(1, qcheck.return(Restart)),
        #(1, qcheck.return(Truncate)),
      ],
    ),
    qcheck.bounded_int(0, 4),
  )
}

fn scratch() -> String {
  case is_dir("/dev/shm") {
    True -> "/dev/shm"
    False -> "/tmp"
  }
  <> "/albedo-offline-snapshot-"
  <> charlist.to_string(os_getpid())
  <> "-"
  <> int.to_string(unique_integer([atom.create("positive")]))
}

/// A counter the copy step reads and advances, so commits differ.
fn counter_start() -> Dynamic {
  counters_new(1, [])
}

fn counter_next(counter: Dynamic) -> Int {
  counters_add(counter, 1, 1)
  counters_get(counter, 1)
}

/// A mutable list the copy step appends to, read after the copy.
fn cell_new(value: List(Int)) -> Dynamic {
  let cell = make_ref()
  let _ = persistent_put(cell, value)
  cell
}

fn cell_get(cell: Dynamic) -> List(Int) {
  persistent_get(cell)
}

fn cell_set(cell: Dynamic, value: List(Int)) -> Nil {
  let _ = persistent_put(cell, value)
  Nil
}

@external(erlang, "erlang", "make_ref")
fn make_ref() -> Dynamic

@external(erlang, "erlang", "put")
fn persistent_put(key: Dynamic, value: List(Int)) -> Dynamic

@external(erlang, "erlang", "get")
fn persistent_get(key: Dynamic) -> List(Int)

@external(erlang, "counters", "new")
fn counters_new(size: Int, options: List(a)) -> Dynamic

@external(erlang, "counters", "add")
fn counters_add(counter: Dynamic, index: Int, by: Int) -> Dynamic

@external(erlang, "counters", "get")
fn counters_get(counter: Dynamic, index: Int) -> Int

@external(erlang, "file", "copy")
fn copy_file(source: String, destination: String) -> Result(Int, Dynamic)

@external(erlang, "filelib", "ensure_path")
fn ensure_path(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "os", "getpid")
fn os_getpid() -> charlist.Charlist

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(atom.Atom)) -> Int

@external(erlang, "filelib", "is_dir")
fn is_dir(path: String) -> Bool
