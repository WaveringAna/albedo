//// The storage reports count stored bytes. The daemon's report
//// (`storage_report`) and the offline one (`storage_cli`) read the same
//// byte sources. Both projections run on a plain SQLite connection, so
//// no daemon is needed.

import albedo/records/history/conversation
import albedo/records/storage/accounting/storage_cli
import albedo/records/storage/accounting/storage_report
import albedo/runtime
import albedo/session/registry
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_model as types
import albedo_property
import albedo_sdk/session_info
import albedo_sdk/store
import albedo_sqlite
import albedo_wire/storage as wire
import gleam/bit_array
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import qcheck.{type Generator}
import sqlight

/// One stored value: TEXT or BLOB, both as their bytes.
type Value {
  Text(String)
  Blob(BitArray)
}

/// A row in one of the counted tables, for a session id that may or may not
/// have a session row.
type Row {
  Transcript(session: String, payload: Value)
  Prompt(session: String, kind: String, context: Value)
  Trace(session: String, payload: Value)
  Image(data: Value)
}

/// Each session's bytes are its pinned prompt, transcript payloads and fork
/// traces; the image store is every image's bytes. Rows of sessions without
/// a session row, and unpinned prompts, count nowhere.
pub fn reports_count_every_stored_byte_test() -> Nil {
  use #(sessions, rows) <- albedo_property.run(
    150,
    qcheck.tuple2(
      qcheck.generic_list(one_of(["a", "b", "c"]), qcheck.bounded_int(0, 3)),
      qcheck.generic_list(row(), qcheck.bounded_int(0, 12)),
    ),
  )
  let sessions = list.unique(sessions) |> list.sort(string.compare)
  use db <- sqlight.with_connection(":memory:")
  let assert Ok(_) = sqlight.exec(schema, db)
  list.each(sessions, fn(id) {
    let assert Ok(_) =
      sqlight.query(
        "INSERT INTO sessions VALUES(?, '', 't', '/w', NULL, NULL)",
        db,
        [sqlight.text(id)],
        decode.success(Nil),
      )
  })
  list.each(rows, insert(db, _))
  let expected_sessions =
    list.map(sessions, fn(id) {
      #(
        id,
        list.fold(rows, 0, fn(total, row) {
          case row {
            Transcript(session:, payload:) if session == id ->
              total + size(payload)
            Prompt(session:, kind: "pinned", context:) if session == id ->
              total + size(context)
            Trace(session:, payload:) if session == id -> total + size(payload)
            _ -> total
          }
        }),
      )
    })
  let expected_images =
    list.fold(rows, 0, fn(total, row) {
      case row {
        Image(data:) -> total + size(data)
        _ -> total
      }
    })
  let assert Ok(online) = storage_report.projection(db)
  assert session_bytes(online.sessions) == expected_sessions
  assert online.images.bytes == expected_images
  assert offline(db) == #(expected_sessions, expected_images)
}

const schema =
  "CREATE TABLE sessions(id TEXT, name TEXT, title TEXT, cwd TEXT, created_at INTEGER, activity_at INTEGER);
  CREATE TABLE transcript(session TEXT, payload BLOB);
  CREATE TABLE session_prompts(session TEXT, kind TEXT, context TEXT);
  CREATE TABLE transcript_traces(session TEXT, cell_id TEXT, payload BLOB);
  CREATE TABLE images(data BLOB);"

fn insert(db: sqlight.Connection, row: Row) -> Nil {
  let #(sql, arguments) = case row {
    Transcript(session:, payload:) -> #("INSERT INTO transcript VALUES(?, ?)", [
      sqlight.text(session),
      value(payload),
    ])
    Prompt(session:, kind:, context:) -> #(
      "INSERT INTO session_prompts VALUES(?, ?, ?)",
      [sqlight.text(session), sqlight.text(kind), value(context)],
    )
    Trace(session:, payload:) -> #(
      "INSERT INTO transcript_traces VALUES(?, 'cell', ?)",
      [sqlight.text(session), value(payload)],
    )
    Image(data:) -> #("INSERT INTO images VALUES(?)", [value(data)])
  }
  let assert Ok(_) = sqlight.query(sql, db, arguments, decode.success(Nil))
  Nil
}

fn value(value: Value) -> sqlight.Value {
  case value {
    Text(text) -> sqlight.text(text)
    Blob(bytes) -> sqlight.blob(bytes)
  }
}

fn size(value: Value) -> Int {
  case value {
    Text(text) -> bit_array.byte_size(bit_array.from_string(text))
    Blob(bytes) -> bit_array.byte_size(bytes)
  }
}

fn row() -> Generator(Row) {
  // "d" has rows but never a session row.
  let session = one_of(["a", "b", "c", "d"])
  qcheck.from_generators(qcheck.map2(session, stored(), Transcript), [
    qcheck.map3(session, one_of(["pinned", "turn"]), stored(), Prompt),
    qcheck.map2(session, stored(), Trace),
    qcheck.map(stored(), Image),
  ])
}

/// Short values whose characters are 1 to 4 bytes long.
fn stored() -> Generator(Value) {
  let text =
    qcheck.generic_string(
      qcheck.codepoint_from_strings("a", ["é", "€", "🐈", "\n"]),
      qcheck.bounded_int(0, 6),
    )
  qcheck.from_generators(qcheck.map(text, Text), [
    qcheck.map(text, fn(text) { Blob(bit_array.from_string(text)) }),
  ])
}

fn one_of(values: List(a)) -> Generator(a) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

/// SQLite's `length` counts characters of a TEXT value. Legacy image rows
/// and transcript payloads may be TEXT, and their bytes are what the disk
/// holds.
pub fn text_values_count_their_utf8_bytes_test() -> Nil {
  use db <- sqlight.with_connection(":memory:")
  let assert Ok(_) =
    sqlight.exec(
      "CREATE TABLE sessions(id TEXT, name TEXT, title TEXT, cwd TEXT, created_at INTEGER, activity_at INTEGER);
       CREATE TABLE transcript(session TEXT, payload BLOB);
       CREATE TABLE session_prompts(session TEXT, kind TEXT, context TEXT);
       CREATE TABLE images(data BLOB);
       INSERT INTO sessions VALUES('s', '', 't', '/w', NULL, NULL);
       INSERT INTO transcript VALUES('s', 'é🐈');
       INSERT INTO session_prompts VALUES('s', 'pinned', 'ü');
       INSERT INTO images VALUES('é🐈');",
      db,
    )
  let assert Ok(online) = storage_report.projection(db)
  // 'é🐈' is 6 bytes and 'ü' is 2.
  assert session_bytes(online.sessions) == [#("s", 8)]
  assert online.images.bytes == 6
  assert offline(db) == #([#("s", 8)], 6)

  // Offline reports must still include a legacy prompt saved on the session.
  let assert Ok(_) =
    sqlight.exec(
      "ALTER TABLE sessions ADD COLUMN pinned_context BLOB;
     UPDATE sessions SET pinned_context='猫' WHERE id='s';",
      db,
    )
  assert offline(db) == #([#("s", 11)], 6)

  // A compressed context counts the bytes of its frame.
  let assert Ok(_) =
    sqlight.exec(
      "ALTER TABLE session_prompts ADD COLUMN context_packed BLOB;
       UPDATE session_prompts SET context='', context_packed=zeroblob(5);",
      db,
    )
  let assert Ok(online) = storage_report.projection(db)
  assert session_bytes(online.sessions) == [#("s", 11)]
  assert offline(db) == #([#("s", 14)], 6)

  let assert Ok(_) =
    sqlight.exec("DROP TABLE session_prompts; DROP TABLE images;", db)
  assert offline(db) == #([#("s", 9)], 0)
}

/// The daemon report's sessions, with their bytes.
fn session_bytes(page: wire.StorageSessionPage) -> List(#(String, Int)) {
  list.map(page.items, fn(session) {
    #(session.id, session.estimated_content_bytes)
  })
}

/// The offline report's sessions and image bytes.
fn offline(db: sqlight.Connection) -> #(List(#(String, Int)), Int) {
  let assert Ok(report) = storage_cli.projection(db)
  let assert Ok(read) =
    json.parse(json.to_string(report), {
      use sessions <- decode.field(
        "sessions",
        decode.list({
          use id <- decode.field("id", decode.string)
          use bytes <- decode.field("bytes", decode.int)
          decode.success(#(id, bytes))
        }),
      )
      use images <- decode.field("images", decode.int)
      decode.success(#(sessions, images))
    })
  #(list.sort(read.0, fn(a, b) { string.compare(a.0, b.0) }), read.1)
}

/// The daemon's report reads a session's prompt and transcript in one
/// snapshot: while a writer keeps moving bytes between them, each report
/// counts the session's committed total, never half of one commit. The
/// store is file-backed, so reports read on its reader pool while the writer
/// commits.
pub fn a_report_reads_one_snapshot_while_the_store_changes_test() -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start_with_extensions(path, [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        "s",
        "fixture",
        "/w",
        "fixture",
        "fixture",
        types.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO transcript(session,payload,row_class) VALUES('s',zeroblob(2048),'user')",
      [],
    )
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO session_prompts(session,kind,instructions,context) VALUES('s','pinned','',zeroblob(1024))",
      [],
    )
  let home = path <> ".home"
  let _ = ensure_path(home <> "/")
  let done = process.new_subject()
  let stops = process.new_subject()
  process.spawn(fn() {
    let stop = process.new_subject()
    process.send(stops, stop)
    move_bytes(ledger, stop, done, 0)
  })
  let assert Ok(stop) = process.receive(stops, 5000)
  let reports =
    list.map(list.repeat(Nil, 40), fn(_) {
      let assert Ok(observed) = storage_report.observe(ledger, home)
      session_bytes(observed.sessions)
    })
  process.send(stop, Nil)
  let assert Ok(commits) = process.receive(done, 10_000)
  assert commits > 0
  assert list.all(reports, fn(found) { found == [#("s", 3072)] })
  runtime.stop(host)
  scratch.remove_database(path)
}

fn move_bytes(
  ledger: store.Store,
  stop: process.Subject(Nil),
  done: process.Subject(Int),
  commits: Int,
) -> Nil {
  case process.receive(stop, 0) {
    Ok(Nil) -> process.send(done, commits)
    Error(Nil) -> {
      let size = case commits % 2 {
        0 -> 1024
        _ -> 2048
      }
      let assert Ok(_) =
        store.query(ledger, fn(db) {
          store.transaction(db, fn() {
            let assert Ok(_) =
              albedo_sqlite.run(
                "UPDATE session_prompts SET context=zeroblob(?) WHERE session='s' AND kind='pinned'",
                on: db,
                with: [sqlight.int(size)],
              )
            albedo_sqlite.run(
              "UPDATE transcript SET payload=zeroblob(?) WHERE session='s'",
              on: db,
              with: [sqlight.int(3072 - size)],
            )
          })
        })
      move_bytes(ledger, stop, done, commits + 1)
    }
  }
}

@external(erlang, "filelib", "ensure_path")
fn ensure_path(path: String) -> dynamic.Dynamic
