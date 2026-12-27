//// `credentials.replace`, `forget`, `sweep`, and `resolve` against a model of
//// rows and their committed secrets, through a real `creds.json`.
////
//// Defects: resolving a staged secret no committed reference names (an
//// interrupted rotation taking effect), a cleanup that drops the committed
//// secret, keeping secrets no row selects after a sweep, reading a legacy
//// secret that happens to start with `albedo-creds:` as a reference, and a
//// sweep that drops a secret staged by an operation still committing it,
//// including one whose caller stopped after queueing its write. A
//// pure model cannot see these: the file round trip and the lock are what
//// the extensions rely on.

import albedo_property
import albedo_sdk/credentials.{type SecretColumn, SecretColumn}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import qcheck

const section = "webhooks"

type Op {
  /// Replace a row's secret and commit its reference, as a create or a
  /// rotation that succeeds.
  Commit(row: Int)
  /// Replace a row's secret and fail the commit.
  Fail(row: Int)
  /// Stage a secret and stop before committing, as a crash would.
  Interrupt(row: Int)
  /// Delete the row and forget its secrets, as a delete that succeeds.
  Delete(row: Int)
  /// Remove the row without touching creds.json, as a cascading session
  /// delete.
  Cascade(row: Int)
  /// Store a secret in the column itself with no marker, as an older build
  /// did. Some such secrets look like references.
  Legacy(row: Int, lookalike: Bool)
  /// Write a new secret into the column and leave the marker, as an older
  /// build that rotates a row this build staged.
  Downgraded(row: Int)
  /// Sweep everything staged so far.
  Sweep
}

fn op_gen() -> qcheck.Generator(Op) {
  let row = qcheck.bounded_int(0, 2)
  qcheck.from_weighted_generators(#(4, qcheck.map(row, Commit)), [
    #(2, qcheck.map(row, Fail)),
    #(2, qcheck.map(row, Interrupt)),
    #(1, qcheck.map(row, Delete)),
    #(1, qcheck.map(row, Cascade)),
    #(1, qcheck.map2(row, qcheck.bool(), Legacy)),
    #(1, qcheck.map(row, Downgraded)),
    #(1, qcheck.return(Sweep)),
  ])
}

/// Each live row's stored secret and the secret it must resolve to.
type Model {
  Model(rows: Dict(String, #(SecretColumn, String)), next: Int)
}

pub fn staged_secrets_match_their_committed_references_test_() -> albedo_property.Timed {
  albedo_property.within(120, staged_secrets_match_their_committed_references)
}

fn staged_secrets_match_their_committed_references() -> Nil {
  use ops <- albedo_property.run(
    40,
    qcheck.generic_list(op_gen(), qcheck.bounded_int(1, 12)),
  )
  let home = new_home()
  let final =
    list.fold(ops, Model(dict.new(), 0), fn(model, op) {
      let model = step(home, model, op)
      let staged = credentials.staged(home, section)
      dict.each(model.rows, fn(id, row) {
        assert credentials.resolve(staged, id, row.0) == Ok(row.1)
      })
      model
    })
  // A sweep leaves exactly the secrets live rows select.
  let _ = step(home, final, Sweep)
  let names =
    dict.fold(final.rows, dict.new(), fn(names, id, row) {
      case credentials.is_reference(row.0) {
        True -> dict.insert(names, id, [reference_name(row.0.value)])
        False -> names
      }
    })
  assert saved_names(home) == names
  let _ = del_dir_r(home)
  Nil
}

fn step(home: String, model: Model, op: Op) -> Model {
  let secret = "secret-" <> int.to_string(model.next)
  let model = Model(..model, next: model.next + 1)

  case op {
    Commit(row) -> {
      let assert Ok(reference) =
        credentials.replace(home, section, hook_id(row), secret, Ok, fn(reason) {
          reason
        })
      let stored = SecretColumn(reference, Some(reference))
      Model(
        ..model,
        rows: dict.insert(model.rows, hook_id(row), #(stored, secret)),
      )
    }
    Fail(row) -> {
      refuse_secret(home, row, secret, model)
    }
    Interrupt(row) -> {
      let assert Ok(_) = credentials.stage(home, section, hook_id(row), secret)
      model
    }
    Delete(row) -> delete_secret(home, model, row)
    Cascade(row) -> Model(..model, rows: dict.delete(model.rows, hook_id(row)))
    Legacy(row, lookalike) -> {
      let value = case lookalike {
        True -> "albedo-creds:" <> secret
        False -> secret
      }
      let stored = SecretColumn(value, None)
      Model(
        ..model,
        rows: dict.insert(model.rows, hook_id(row), #(stored, value)),
      )
    }
    Downgraded(row) -> downgrade_secret(model, row, secret)
    Sweep -> {
      let live = dict.map_values(model.rows, fn(_, row) { row.0 })
      let assert Ok(Nil) = credentials.sweep(home, section, fn() { Ok(live) })
      model
    }
  }
}

fn hook_id(row: Int) -> String {
  "hook-" <> int.to_string(row)
}

fn delete_secret(home: String, model: Model, row: Int) -> Model {
  case dict.get(model.rows, hook_id(row)) {
    Ok(#(stored, _)) -> {
      let assert Ok(Nil) =
        credentials.forget(home, section, hook_id(row), stored)
      Model(..model, rows: dict.delete(model.rows, hook_id(row)))
    }
    Error(Nil) -> model
  }
}

fn downgrade_secret(model: Model, row: Int, secret: String) -> Model {
  case dict.get(model.rows, hook_id(row)) {
    Ok(#(SecretColumn(_, marker), _)) -> {
      let stored = SecretColumn(secret, marker)
      Model(
        ..model,
        rows: dict.insert(model.rows, hook_id(row), #(stored, secret)),
      )
    }
    Error(Nil) -> model
  }
}

fn refuse_secret(
  home: String,
  row: Int,
  secret: String,
  model: Model,
) -> Model {
  let assert Error("refused") =
    credentials.replace(
      home,
      section,
      hook_id(row),
      secret,
      fn(_) { Error("refused") },
      fn(reason) { reason },
    )
  model
}

/// Regression: a sweep dropped secrets staged more than ten minutes earlier
/// that no row named. A create whose insert waited longer than that for the
/// writer, or a forward clock step, lost its secret the moment it committed.
/// The sweep now takes the settings lock that an operation holds from its
/// stage to its cleanup, so it never sees a secret not yet committed.
pub fn a_sweep_never_drops_a_secret_an_operation_is_committing_test() -> Nil {
  let home = new_home()
  // The rows table: the commit inserts the row, and the sweep reads it.
  let table = start_table()
  let committing = process.new_subject()
  let done = process.new_subject()
  process.spawn(fn() {
    let answer =
      credentials.replace(
        home,
        section,
        "being-created",
        "fresh",
        fn(reference) {
          let release = process.new_subject()
          process.send(committing, release)
          let assert Ok(Nil) = process.receive(release, 10_000)
          let stored = SecretColumn(reference, Some(reference))
          process.send(table, Insert("being-created", stored))
          Ok(reference)
        },
        fn(reason) { reason },
      )
    process.send(done, answer)
  })
  let assert Ok(release) = process.receive(committing, 5000)
  // The row is not committed yet: a sweep that read the table now would see
  // no row and drop the staged secret.
  let reading = process.new_subject()
  let swept = process.new_subject()
  process.spawn(fn() {
    process.send(
      swept,
      credentials.sweep(home, section, fn() {
        process.send(reading, Nil)
        Ok(actor.call(table, 5000, Rows))
      }),
    )
  })
  // Give a sweep that ignores the lock time to read the rows before the
  // insert, as a slow writer would.
  let _ = process.receive(reading, 300)
  process.send(release, Nil)
  let assert Ok(Ok(reference)) = process.receive(done, 10_000)
  let assert Ok(Ok(Nil)) = process.receive(swept, 10_000)
  let stored = SecretColumn(reference, Some(reference))
  assert credentials.resolve(
      credentials.staged(home, section),
      "being-created",
      stored,
    )
    == Ok("fresh")
  let _ = del_dir_r(home)
  Nil
}

/// Regression: the operation ran in its caller, so a caller that stopped
/// after its insert was queued released the lock while the writer still held
/// the insert. A sweep then dropped the secret the row was about to select.
/// The operation now outlives its caller and holds the lock until the writer
/// answers.
pub fn a_stopped_caller_keeps_the_lock_until_its_write_lands_test() -> Nil {
  let home = new_home()
  let table = start_table()
  // The writer applies queued inserts to the table in order, and can be held.
  let assert Ok(writer) =
    actor.new(Nil)
    |> actor.on_message(fn(state, message) {
      case message {
        Hold(gate) -> {
          let release = process.new_subject()
          process.send(gate, release)
          let assert Ok(Nil) = process.receive(release, 10_000)
          actor.continue(state)
        }
        Write(id, stored, reply) -> {
          process.send(table, Insert(id, stored))
          process.send(reply, Nil)
          actor.continue(state)
        }
      }
    })
    |> actor.start
  let writer = writer.data
  let release = actor.call(writer, 5000, Hold)
  let enqueued = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      credentials.replace(
        home,
        section,
        "being-created",
        "fresh",
        fn(reference) {
          let reply = process.new_subject()
          let stored = SecretColumn(reference, Some(reference))
          process.send(writer, Write("being-created", stored, reply))
          process.send(enqueued, Nil)
          let assert Ok(Nil) = process.receive(reply, 10_000)
          Ok(reference)
        },
        fn(reason) { reason },
      )
    })
  let assert Ok(Nil) = process.receive(enqueued, 5000)
  process.kill(caller)
  let swept = process.new_subject()
  process.spawn(fn() {
    process.send(
      swept,
      credentials.sweep(home, section, fn() {
        Ok(actor.call(table, 5000, Rows))
      }),
    )
  })
  // A sweep the dead caller's lock no longer holds back runs now.
  let early = process.receive(swept, 300)
  process.send(release, Nil)
  let assert Ok(Ok(Nil)) = case early {
    Ok(answer) -> Ok(answer)
    Error(Nil) -> process.receive(swept, 10_000)
  }
  // Every write queued so far has landed once the writer answers this.
  let reply = process.new_subject()
  process.send(writer, Write("probe", SecretColumn("probe", None), reply))
  let assert Ok(Nil) = process.receive(reply, 5000)
  let assert Ok(stored) =
    actor.call(table, 5000, Rows) |> dict.get("being-created")
  assert credentials.resolve(
      credentials.staged(home, section),
      "being-created",
      stored,
    )
    == Ok("fresh")
  let _ = del_dir_r(home)
  Nil
}

fn start_table() -> process.Subject(Table) {
  let assert Ok(table) =
    actor.new(dict.new())
    |> actor.on_message(fn(rows, message) {
      case message {
        Insert(id, stored) -> actor.continue(dict.insert(rows, id, stored))
        Rows(reply) -> {
          process.send(reply, rows)
          actor.continue(rows)
        }
      }
    })
    |> actor.start
  table.data
}

type Writer {
  Hold(gate: process.Subject(process.Subject(Nil)))
  Write(id: String, stored: SecretColumn, reply: process.Subject(Nil))
}

/// Regression: a delete's cleanup dropped every secret of its row's id, so
/// one that ran late removed the secret a row saved after it under the same
/// id, as a re-import is.
pub fn a_late_cleanup_keeps_a_secret_saved_after_the_delete_test() -> Nil {
  let home = new_home()
  let assert Ok(old) =
    credentials.replace(home, section, "hook", "old", Ok, fn(reason) { reason })
  let deleted = SecretColumn(old, Some(old))
  let assert Ok(new) =
    credentials.replace(home, section, "hook", "new", Ok, fn(reason) { reason })
  let assert Ok(Nil) = credentials.forget(home, section, "hook", deleted)
  let staged = credentials.staged(home, section)
  assert credentials.resolve(staged, "hook", SecretColumn(new, Some(new)))
    == Ok("new")
  let _ = del_dir_r(home)
  Nil
}

/// A rotation that commits between reading creds.json and reading the row
/// leaves the row naming a secret the read file lacks. The reader reads both
/// again, and treats the secret as missing only once rereads run out.
pub fn a_reference_the_file_lacked_is_read_again_test() -> Nil {
  let home = new_home()
  let assert Ok(old) =
    credentials.replace(home, section, "hook", "old", Ok, fn(reason) { reason })
  let before = credentials.staged(home, section)
  let assert Ok(new) =
    credentials.replace(home, section, "hook", "new", Ok, fn(reason) { reason })
  let row = SecretColumn(new, Some(new))
  assert credentials.misses(before, "hook", row)
  assert !credentials.misses(before, "hook", SecretColumn(old, Some(old)))
  let attempt = fn(staged) {
    let found = credentials.resolve(staged, "hook", row)
    case credentials.misses(staged, "hook", row) {
      True -> Ok(credentials.Reread(found))
      False -> Ok(credentials.Answer(found))
    }
  }
  // The first read is the file from before the rotation.
  let reads = process.new_subject()
  process.send(reads, before)
  let read_staged = fn() {
    case process.receive(reads, 0) {
      Ok(staged) -> staged
      Error(Nil) -> credentials.staged(home, section)
    }
  }
  assert credentials.attempt_consistently(read_staged, attempt, 1)
    == Ok(Ok("new"))
  // A reference to no secret stays missing once rereads run out.
  let unusable = credentials.unusable()
  let gone = SecretColumn(unusable, Some(unusable))
  assert credentials.consistently(home, section, fn(staged) {
      case credentials.misses(staged, "hook", gone) {
        True -> Ok(credentials.Reread("missing"))
        False -> Error(Nil)
      }
    })
    == Ok("missing")
  let _ = del_dir_r(home)
  Nil
}

/// A legacy secret resolves as itself without reading `creds.json`, so an
/// unreadable file stops only rows that hold a reference. An unusable
/// reference resolves to no secret.
pub fn legacy_secrets_resolve_without_creds_test() -> Nil {
  let unreadable = Error("creds.json is unreadable")
  let legacy = SecretColumn("albedo-creds:legacy-key-0123", None)
  assert credentials.resolve(unreadable, "h", legacy)
    == Ok("albedo-creds:legacy-key-0123")
  let unusable = credentials.unusable()
  assert unusable != credentials.unusable()
  let moved = SecretColumn(unusable, Some(unusable))
  assert credentials.resolve(Ok(credentials.no_staged()), "h", moved) == Ok("")
  assert result.is_error(credentials.resolve(unreadable, "h", moved))
}

type Table {
  Insert(id: String, stored: SecretColumn)
  Rows(reply: process.Subject(Dict(String, SecretColumn)))
}

fn new_home() -> String {
  let home =
    "/tmp/albedo-sdk-staged-"
    <> int.to_string(int.absolute_value(unique_integer()))
  let _ = make_dir(home)
  home
}

fn reference_name(reference: String) -> String {
  let assert Ok(#(_, name)) = string.split_once(reference, ":")
  name
}

fn saved_names(home: String) -> Dict(String, List(String)) {
  let document = case read_file(home <> "/creds.json") {
    Ok(bytes) -> {
      let assert Ok(document) =
        json.parse_bits(bytes, decode.dict(decode.string, decode.dynamic))
      document
    }
    Error(_) -> dict.new()
  }
  case dict.get(document, section) {
    Error(Nil) -> dict.new()
    Ok(rows) -> {
      let assert Ok(rows) =
        decode.run(
          rows,
          decode.dict(decode.string, decode.dict(decode.string, decode.dynamic)),
        )
      dict.map_values(rows, fn(_, staged) { dict.keys(staged) })
    }
  }
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
