//// The transfer codec carries rows between daemons as segment files
//// (robot-docs/workspaces.md, "Moving a session"). A defect here changes a
//// value's type or bytes on the way, shifts a number it should leave,
//// moves a workspace that only shares a prefix, or crashes on a damaged
//// segment. Generated rows cross two SQLite connections through a real file.
//// The wire-format and multi-chunk checks live in transfer_codec_test.

import albedo/records/transfer/codec
import albedo_property
import albedo_sdk/transfer
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/int
import gleam/list
import qcheck.{type Generator}
import sqlight

/// One row: a scope column, a cell of any type, a number to shift and a
/// workspace path to move.
type Row {
  Row(value: sqlight.Value, n: sqlight.Value, ws: String)
}

const source = "/w"

const destination = "/moved"

pub fn rows_cross_unchanged_except_their_declared_changes_test() -> Nil {
  use #(rows, shift) <- albedo_property.run(
    150,
    qcheck.tuple2(
      qcheck.generic_list(row(), qcheck.bounded_int(0, 8)),
      qcheck.bounded_int(0, 1000),
    ),
  )
  use from <- sqlight.with_connection(":memory:")
  use to <- sqlight.with_connection(":memory:")
  let schema = "CREATE TABLE t (session_id TEXT, v, n INTEGER, ws TEXT)"
  let assert Ok(_) = sqlight.exec(schema, from)
  let assert Ok(_) = sqlight.exec(schema, to)
  list.each(rows, fn(row) {
    let assert Ok(_) =
      sqlight.query(
        "INSERT INTO t VALUES('s', ?, ?, ?)",
        from,
        [row.value, row.n, sqlight.text(row.ws)],
        decode.success(Nil),
      )
  })
  let path = scratch()
  let assert Ok(segment) =
    codec.export(
      transfer.Table("t", 1, "session_id IN (SELECT id FROM transfer_scope)"),
      "owner",
      from,
      ["s"],
      source,
      [],
      path,
      1_000_000,
    )
  assert segment.rows == list.length(rows)
  assert codec.verify(path, segment) == Ok(Nil)
  let changes =
    codec.Changes(
      shifts: [#("n", shift)],
      rewrites: [],
      workspaces: ["ws"],
      source:,
      destination:,
    )
  let assert Ok(_) =
    codec.insert(
      to,
      path,
      segment,
      changes,
      False,
      codec.Cursor(0, 0),
      1000,
      1_000_000,
    )
  let read = "SELECT v, typeof(v), n, ws FROM t ORDER BY rowid"
  let expected =
    list.map(rows, fn(row) {
      let assert Ok([expected]) =
        sqlight.query(
          "SELECT ?1, typeof(?1), ?2, ?3",
          from,
          [row.value, shifted(row.n, shift), sqlight.text(moved(row.ws))],
          decode.dynamic,
        )
      expected
    })
  let assert Ok(arrived) = sqlight.query(read, to, [], decode.dynamic)
  assert arrived == expected
  let _ = delete(path)
  Nil
}

/// A segment file of other bytes, or of the right bytes cut short or with
/// one byte changed, is refused by `verify` and never crashes it.
pub fn damaged_segments_are_refused_test() -> Nil {
  use #(texts, damage, junk) <- albedo_property.run(
    200,
    qcheck.tuple3(
      qcheck.generic_list(qcheck.string(), qcheck.bounded_int(1, 4)),
      qcheck.bounded_int(0, 1000),
      qcheck.byte_aligned_bit_array(),
    ),
  )
  use db <- sqlight.with_connection(":memory:")
  let assert Ok(_) = sqlight.exec("CREATE TABLE t (session_id TEXT, v)", db)
  list.each(texts, fn(text) {
    let assert Ok(_) =
      sqlight.query(
        "INSERT INTO t VALUES('s', ?)",
        db,
        [sqlight.text(text)],
        decode.success(Nil),
      )
  })
  let path = scratch()
  let assert Ok(segment) =
    codec.export(
      transfer.Table("t", 1, "1"),
      "owner",
      db,
      [],
      source,
      [],
      path,
      1_000_000,
    )
  let assert Ok(good) = read_file(path)
  let size = bit_array.byte_size(good)
  let at = damage % size
  let assert Ok(before) = bit_array.slice(good, 0, at)
  let assert Ok(<<byte, after:bits>>) = bit_array.slice(good, at, size - at)
  let flipped = bit_array.concat([before, <<{ { byte + 1 } % 256 }>>, after])
  list.each([flipped, before, junk], fn(bytes) {
    case bytes == good {
      True -> Nil
      False -> {
        let _ = write_file(path, bytes)
        let assert Error(_) = codec.verify(path, segment)
        Nil
      }
    }
  })
  // Arbitrary bytes against arbitrary counts are answered, not crashed on.
  let _ = write_file(path, junk)
  let _ =
    codec.verify(
      path,
      transfer.Segment(
        ..segment,
        rows: damage,
        bytes: bit_array.byte_size(junk),
      ),
    )
  let _ = delete(path)
  Nil
}

/// `n` shifted as a declared shift does: a positive number moves by
/// `shift`, NULL, zero and below stay.
fn shifted(n: sqlight.Value, shift: Int) -> sqlight.Value {
  case decode.run(to_dynamic(n), decode.int) {
    Ok(value) if value > 0 -> sqlight.int(value + shift)
    _ -> n
  }
}

/// A workspace at `source` or under it moves to `destination`; one that
/// only starts with the same characters stays.
fn moved(ws: String) -> String {
  case ws == source, ws {
    True, _ -> destination
    False, "/w/" <> rest -> destination <> "/" <> rest
    False, _ -> ws
  }
}

fn row() -> Generator(Row) {
  qcheck.map3(cell(), number(), workspace(), Row)
}

fn cell() -> Generator(sqlight.Value) {
  qcheck.from_generators(qcheck.return(sqlight.null()), [
    qcheck.map(
      one_of([
        0, -1, 1, 42, -9_223_372_036_854_775_808, 9_223_372_036_854_775_807,
      ]),
      sqlight.int,
    ),
    qcheck.map(
      one_of([0.0, -0.0, 1.5, -2.25, 1.0e300, -1.0e-300]),
      sqlight.float,
    ),
    qcheck.map(
      qcheck.generic_string(
        qcheck.codepoint_from_strings("a", ["é", "🐈", "\n", "'", "\u{0000}"]),
        qcheck.bounded_int(0, 6),
      ),
      sqlight.text,
    ),
    qcheck.map(qcheck.byte_aligned_bit_array(), sqlight.blob),
  ])
}

fn number() -> Generator(sqlight.Value) {
  qcheck.from_generators(qcheck.return(sqlight.null()), [
    qcheck.map(qcheck.bounded_int(-3, 3), sqlight.int),
    qcheck.map(
      one_of([9_223_372_036_854_000_000, -9_223_372_036_854_775_808]),
      sqlight.int,
    ),
  ])
}

fn workspace() -> Generator(String) {
  one_of(["/w", "/w/", "/w/sub", "/w2", "/wx/a", "/other", "", "w"])
}

fn one_of(values: List(a)) -> Generator(a) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

fn scratch() -> String {
  "/tmp/albedo-codec-property-"
  <> charlist.to_string(os_getpid())
  <> "-"
  <> int.to_string(unique_integer([atom.create("positive")]))
}

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(atom.Atom)) -> Int

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "os", "getpid")
fn os_getpid() -> charlist.Charlist
