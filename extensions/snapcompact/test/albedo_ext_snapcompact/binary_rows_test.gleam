//// How frames and archive text are stored, and the upgrade of a store that
//// holds both as text.

import albedo_bytes/packed
import albedo_ext_snapcompact/generated/sql/extension_sql
import albedo_ext_snapcompact/migrations/binary
import albedo_ext_snapcompact/rows
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import sqlight

/// The tables as every build before the binary columns created them.
const old_layout =
  "
CREATE TABLE snapcompact_frames(key TEXT PRIMARY KEY,hash TEXT NOT NULL,data TEXT NOT NULL,width INTEGER NOT NULL,height INTEGER NOT NULL,bytes INTEGER NOT NULL,created_at INTEGER NOT NULL);
CREATE TABLE snapcompact_archive(session TEXT PRIMARY KEY,users INTEGER NOT NULL CHECK(users >= 0),fingerprint TEXT NOT NULL,text TEXT NOT NULL,dropped INTEGER NOT NULL CHECK(dropped >= 0));
"

/// More rows than one page of the migration holds.
const saved = 20

fn png(n: Int) -> BitArray {
  bit_array.concat(list.repeat(<<137, "PNG":utf8, n>>, 200 + n))
}

fn base64(n: Int) -> String {
  bit_array.base64_encode(png(n), True)
}

fn archive(n: Int) -> String {
  "¶user: " <> int.to_string(n) <> string.repeat(" some work █", 100)
}

fn numbers() -> List(Int) {
  list.repeat(Nil, saved) |> list.index_map(fn(_, index) { index + 1 })
}

fn write(
  db: sqlight.Connection,
  sql: String,
  values: List(sqlight.Value),
) -> Nil {
  let assert Ok(_) =
    sqlight.query(sql, on: db, with: values, expecting: decode.success(Nil))
  Nil
}

fn count(db: sqlight.Connection, sql: String) -> Int {
  let assert Ok([count]) =
    sqlight.query(
      sql,
      on: db,
      with: [],
      expecting: decode.field(0, decode.int, decode.success),
    )
  count
}

fn new_store() -> sqlight.Connection {
  let assert Ok(db) = sqlight.open(":memory:")
  let assert Ok(Nil) = extension_sql.initialise_schema(db:)
  db
}

fn save_old_frame(
  db: sqlight.Connection,
  key: String,
  data: String,
  bytes: Int,
) -> Nil {
  write(db, "INSERT INTO snapcompact_frames VALUES (?,?,?,4,3,?,7)", [
    sqlight.text(key),
    sqlight.text(rows.text_hash(data)),
    sqlight.text(data),
    sqlight.int(bytes),
  ])
}

fn save_old_archive(
  db: sqlight.Connection,
  session: String,
  text: String,
) -> Nil {
  write(db, "INSERT INTO snapcompact_archive VALUES (?,2,'cut',?,5)", [
    sqlight.text(session),
    sqlight.text(text),
  ])
}

fn old_store() -> sqlight.Connection {
  let assert Ok(db) = sqlight.open(":memory:")
  let assert Ok(Nil) = sqlight.exec(old_layout, on: db)
  list.each(numbers(), fn(n) {
    let name = int.to_string(n)
    save_old_frame(db, name, base64(n), bit_array.byte_size(png(n)))
    save_old_archive(db, name, archive(n))
  })
  db
}

fn assert_readable(db: sqlight.Connection) -> Nil {
  use n <- list.each(numbers())
  let name = int.to_string(n)
  assert rows.frame_data(db, name) == Ok(base64(n))
  assert rows.load_archive(db, name)
    == Ok([extension_sql.LoadArchiveRow(2, "cut", archive(n), 5, None)])
}

pub fn an_old_store_reads_the_same_before_and_after_packing_test() -> Nil {
  let db = old_store()
  let assert Ok(Nil) = binary.add_columns(db)
  let assert Ok(Nil) = binary.add_columns(db)
  assert_readable(db)
  let keys = "[\"1\",\"17\"]"
  let assert Ok(known) = extension_sql.known_rows(db:, keys:)

  assert binary.run(fn(page) { page(db) }) == Ok(2 * saved)

  assert_readable(db)
  assert extension_sql.known_rows(db:, keys:) == Ok(known)
  assert count(
      db,
      "SELECT count(*) FROM snapcompact_frames WHERE data='' AND length(png)=bytes AND created_at=7",
    )
    == saved
  assert count(
      db,
      "SELECT count(*) FROM snapcompact_archive WHERE text='' AND packed IS NOT NULL",
    )
    == saved
  assert binary.run(fn(page) { page(db) }) == Ok(0)
}

/// Text the binary form would not give back exactly stays as text.
pub fn rows_that_do_not_pack_exactly_keep_their_text_test() -> Nil {
  let assert Ok(db) = sqlight.open(":memory:")
  let assert Ok(Nil) = sqlight.exec(old_layout, on: db)
  let unpadded = bit_array.base64_encode(<<"four":utf8>>, False)
  save_old_frame(db, "unpadded", unpadded, 4)
  save_old_frame(db, "not base64", "!", 1)
  save_old_archive(db, "short", "¶user: hi")
  write(
    db,
    "INSERT INTO snapcompact_archive VALUES ('invalid',2,'cut',CAST(? AS TEXT),5)",
    [sqlight.blob(bit_array.concat(list.repeat(<<255>>, 600)))],
  )
  let assert Ok(Nil) = binary.add_columns(db)

  assert binary.run(fn(page) { page(db) }) == Ok(0)

  assert count(
      db,
      "SELECT count(*) FROM snapcompact_archive WHERE packed IS NULL",
    )
    == 2
  assert rows.frame_data(db, "unpadded") == Ok(unpadded)
  assert rows.frame_data(db, "not base64") == Ok("!")
  let assert Ok([short]) = rows.load_archive(db, "short")
  assert short.text == "¶user: hi"
}

/// Each page commits alone: what a stopped run packed stays packed, the rest
/// stays readable as text, and the next run packs only that.
pub fn an_interrupted_migration_resumes_test() -> Nil {
  let db = old_store()
  let assert Ok(Nil) = binary.add_columns(db)
  let packed = "SELECT count(*) FROM snapcompact_frames WHERE png IS NOT NULL"
  let assert Error(_) =
    binary.run(fn(page) {
      case count(db, packed) {
        0 -> page(db)
        _ -> Error("stopped")
      }
    })
  let first = count(db, packed)
  assert first > 0 && first < saved
  assert_readable(db)
  assert binary.run(fn(page) { page(db) }) == Ok(2 * saved - first)
  assert_readable(db)
}

pub fn an_archive_replaces_the_one_before_it_test() -> Nil {
  let db = new_store()
  use text <- list.each([archive(1), "short", "", archive(2)])
  let assert Ok(Nil) =
    rows.save_archive(
      db,
      session: "s",
      users: 1,
      fingerprint: "cut",
      text:,
      dropped: 0,
    )
  assert rows.load_archive(db, "s")
    == Ok([extension_sql.LoadArchiveRow(1, "cut", text, 0, None)])
}

pub fn a_damaged_archive_is_an_error_test() -> Nil {
  let db = new_store()
  let assert #("", Some(frame)) = packed.text(archive(1))
  let assert Ok(cut) = bit_array.slice(frame, 0, bit_array.byte_size(frame) - 1)
  use #(text, frame) <- list.each([#("", cut), #("both", frame)])
  let assert Ok(Nil) =
    extension_sql.save_archive(
      db:,
      session: Some("s"),
      users: 1,
      fingerprint: "cut",
      text:,
      dropped: 0,
      packed: Some(frame),
    )
  let assert Error(_) = rows.load_archive(db, "s")
}

pub fn a_frame_that_does_not_match_its_hash_is_an_error_test() -> Nil {
  let db = new_store()
  let save = fn(key, png) {
    extension_sql.frames(
      db:,
      key: Some(key),
      hash: rows.text_hash(base64(1)),
      width: 4,
      height: 3,
      bytes: bit_array.byte_size(png),
      created_at: 7,
      png: Some(png),
    )
  }
  let assert Ok(Nil) = save("whole", png(1))
  let assert Ok(Nil) = save("damaged", png(2))
  assert rows.frame_data(db, "whole") == Ok(base64(1))
  let assert Error(_) = rows.frame_data(db, "damaged")
  let assert Error(_) = rows.frame_data(db, "missing")
  Nil
}
