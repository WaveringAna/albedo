//// Checks the transfer wire format at byte level: framing, hash and type
//// violations an export never writes, which E2E cannot produce on purpose;
//// and the import's cell rules (sentinels, overflow, references, a batch
//// cursor resumed mid-segment), which E2E reaches only by chance.

import albedo/records/transfer/codec
import albedo/support/scratch
import albedo_bytes/digest
import albedo_file
import albedo_protect
import albedo_sdk/credentials
import albedo_sdk/transfer.{Segment, Table}
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import sqlight

const chunk = 524_288

const unlimited = 1_099_511_627_776

/// Segments written before the codec moved from Erlang to Gleam must stay
/// byte-identical: these bytes and digest come from that Erlang encoder.
pub fn golden_test() -> Nil {
  use db, dir <- fixture
  exec(db, "CREATE TABLE g (session_id TEXT, n, r, t, b)")
  exec(
    db,
    "INSERT INTO g VALUES ('s1', 0, -0.25, '', x''), ('s1', -1, 1e300, 'café ✓', x'deadbeef'), ('s2', 9223372036854775807, NULL, NULL, NULL), ('s1', 42, 3.0, 'line' || char(10) || 'next', zeroblob(3)), ('s3', 1, 1.0, 'out', x'00')",
  )
  let path = albedo_file.join(dir, "seg")
  let digest =
    "f2363bc8f5330d267c59396dc5e34f6f9026b4ed9cff95e1977db08c5b0dfe6c"
  let assert Ok(golden) =
    bit_array.base16_decode(
      "000000230300000002733101000000000000000002bfd000000000000003000000000400000000000000300300000002733101ffffffffffffffff027e37e43c8800759c0300000009636166c3a920e29c930400000004deadbeef0000001303000000027332017fffffffffffffff0000000000002f0300000002733101000000000000002a02400800000000000003000000096c696e650a6e6578740400000003000000",
    )
  let assert Ok(segment) =
    codec.export(
      Table("g", 1, "session_id IN (SELECT id FROM transfer_scope)"),
      "owner",
      db,
      ["s1", "s2"],
      "/w",
      [],
      path,
      unlimited,
    )
  assert segment
    == Segment(
      "owner",
      "g",
      1,
      ["session_id", "n", "r", "t", "b"],
      4,
      165,
      digest,
    )
  assert albedo_file.read(path) == Ok(golden)
  assert codec.verify(path, segment) == Ok(Nil)
}

pub fn scope_test() -> Nil {
  use db, dir <- fixture
  exec(db, "CREATE TABLE t (session_id TEXT, ws TEXT)")
  exec(
    db,
    "INSERT INTO t VALUES ('a', '/x'), ('b', '/w'), ('c', '/x'), ('a''); --', '/x')",
  )
  let filter =
    "session_id IN (SELECT id FROM transfer_scope) OR ws = (SELECT path FROM transfer_workspace)"
  let path = albedo_file.join(dir, "seg")
  let assert Ok(Segment(rows: 2, ..)) =
    codec.export(
      Table("t", 1, filter),
      "owner",
      db,
      ["a"],
      "/w",
      [],
      path,
      unlimited,
    )
  let assert Ok(bin) = albedo_file.read(path)
  assert !contains(bin, <<"c">>)
  assert !contains(bin, <<"--">>)
}

pub fn wire_names_must_use_the_transfer_identifier_grammar_test() -> Nil {
  use db, dir <- fixture
  exec(
    db,
    "CREATE TABLE \"wire name\" (id INTEGER); CREATE TABLE t (\"quoted id\" INTEGER)",
  )
  let path = albedo_file.join(dir, "invalid")
  let invalid = Error("invalid transfer SQL identifier")
  assert codec.shape(Table("wire name", 1, "1"), "owner", db) == invalid
  assert export(db, "1", path, "t") == invalid
  assert codec.verify(path, Segment("owner", "t", 1, ["quoted id"], 0, 0, ""))
    == Error("invalid transfer SQL identifier")
}

pub fn chunked_test() -> Nil {
  use db, dir <- fixture
  exec(db, "CREATE TABLE t (session_id TEXT, b BLOB)")
  exec(
    db,
    "INSERT INTO t VALUES ('a', randomblob(1500000)), ('a', randomblob(700000))",
  )
  let path = albedo_file.join(dir, "seg")
  let assert Ok(segment) = export(db, "1", path, "t")
  let assert Segment(rows: 2, bytes:, ..) = segment
  assert codec.verify(path, segment) == Ok(Nil)
  let assert Ok(first) = codec.read_chunk(path, 0)
  assert bit_array.byte_size(first) == chunk
  let assert Ok(whole) = albedo_file.read(path)
  assert read_all(path, 0, <<>>) == whole
  assert bit_array.byte_size(whole) == bytes
  assert codec.read_chunk(path, bytes) == Ok(<<>>)
  let assert Error(_) = codec.read_chunk(path, -1)
  Nil
}

pub fn malformed_test() -> Nil {
  use _db, dir <- fixture
  let good = frame([<<3, 2:32, "ok":utf8>>])
  let size = bit_array.byte_size(good)
  let assert Ok(cut) = bit_array.slice(good, 0, size - 1)
  let cases = [
    #(<<good:bits, 0>>, 1),
    #(cut, 1),
    #(<<6:32, 3, 2:32, "o":utf8>>, 1),
    #(<<1:32, 9>>, 1),
    #(frame([<<3, 1:32, 255>>]), 1),
    #(frame([<<0>>, <<0>>]), 1),
    #(good, 2),
    #(frame([<<1, 1:32>>]), 1),
  ]
  let path = albedo_file.join(dir, "seg")
  list.each(cases, fn(c) {
    let #(bin, rows) = c
    scratch.write_bytes(path, bin)
    let assert Error(_) = codec.verify(path, manifest(rows, bin, hex(bin)))
    Nil
  })
  scratch.write_bytes(path, good)
  assert codec.verify(path, manifest(1, good, hex(good))) == Ok(Nil)
  let assert Error(_) = codec.verify(path, manifest(1, good, hex(<<"other">>)))
  let huge = <<33_554_433:32>>
  scratch.write_bytes(path, huge)
  let assert Error(_) =
    codec.verify(
      path,
      Segment("owner", "t", 1, ["v"], 1, 33_554_437, hex(huge)),
    )
  Nil
}

pub fn limits_test() -> Nil {
  use db, dir <- fixture
  exec(db, "CREATE TABLE t (session_id TEXT, b BLOB)")
  exec(db, "INSERT INTO t VALUES ('a', zeroblob(33554432))")
  let path = albedo_file.join(dir, "seg")
  let assert Error(_) = export(db, "1", path, "t")
  assert !albedo_file.is_regular(path)
  exec(db, "DELETE FROM t")
  exec(db, "INSERT INTO t VALUES ('a', zeroblob(100))")
  let assert Error(_) =
    codec.export(Table("t", 1, "1"), "owner", db, [], "/w", [], path, 100)
  assert !albedo_file.is_regular(path)
  let assert Error(_) = export(db, "1", path, "t; DROP TABLE t")
  let assert Error(_) = export(db, "1", path, "t\n")
  scratch.write_bytes(path, <<"keep">>)
  let assert Error(_) = export(db, "1", path, "t")
  assert albedo_file.read(path) == Ok(<<"keep">>)
}

pub fn images_test() -> Nil {
  use db, dir <- fixture
  exec(db, "CREATE TABLE images (hash TEXT, data BLOB)")
  exec(
    db,
    "INSERT INTO images VALUES ('h1', x'01'), ('h2', x'02'), ('h3', x'03')",
  )
  let path = albedo_file.join(dir, "seg")
  let assert Ok(Segment(rows: 2, ..)) =
    codec.export(
      Table("images", 1, "hash IN (SELECT hash FROM transfer_images)"),
      "owner",
      db,
      [],
      "/w",
      ["h1", "h3"],
      path,
      unlimited,
    )
  Nil
}

pub fn insert_test() -> Nil {
  use db, dir <- fixture
  exec(
    db,
    "CREATE TABLE \"parent \"\" table\" (\"foreign \"\" key\" TEXT PRIMARY KEY);CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, seq INTEGER, ws TEXT, body TEXT, sender TEXT REFERENCES \"parent \"\" table\"(\"foreign \"\" key\") ON DELETE SET NULL);PRAGMA foreign_keys=ON; INSERT INTO \"parent \"\" table\" VALUES ('kept'), ('gone')",
  )
  exec(
    db,
    "INSERT INTO t(id,seq,ws,body,sender) VALUES (1, 7, '/src', 'at 7', 'kept'), (2, 0, '/src/sub', 'none', 'gone'), (3, NULL, '/srcx', 'other', NULL)",
  )
  let path = albedo_file.join(dir, "seg")
  let assert Ok(segment) = export(db, "1", path, "t")
  exec(
    db,
    "DELETE FROM t; DELETE FROM \"parent \"\" table\" WHERE \"foreign \"\" key\"='gone'",
  )
  let rewrite = fn(body: BitArray) {
    case body {
      <<"at ":utf8, n:bytes>> -> {
        let assert Ok(n) = bit_array.to_string(n)
        let assert Ok(n) = int.parse(n)
        Ok(<<"at ":utf8, int.to_string(n + 100):utf8>>)
      }
      other -> Ok(other)
    }
  }
  let changes =
    codec.Changes(
      shifts: [#("id", 10), #("seq", 100)],
      rewrites: [#("body", rewrite)],
      workspaces: ["ws"],
      source: "/src",
      destination: "/dst",
    )
  let insert = fn(keep, from, max_rows) {
    codec.insert(db, path, segment, changes, keep, from, max_rows, 1_048_576)
  }
  // One row per batch: the cursor carries the byte position between them.
  let assert Ok(c1) = insert(False, codec.Cursor(0, 0), 1)
  let assert codec.Cursor(rows: 1, ..) = c1
  let assert Ok(c2) = insert(False, c1, 1)
  let assert Ok(c3) = insert(False, c2, 1)
  let assert codec.Cursor(rows: 3, ..) = c3
  assert insert(False, c3, 1) == Ok(c3)
  let rows = [
    #(11, Some(107), "/dst", "at 107", Some("kept")),
    #(12, Some(0), "/dst/sub", "none", None),
    #(13, None, "/srcx", "other", None),
  ]
  assert select_t(db) == rows
  // A row already here is an error, unless the table keeps what it has.
  let assert Error(message) = insert(False, codec.Cursor(0, 0), 1)
  assert string.starts_with(message, "t: ")
  let assert Ok(_) = insert(True, codec.Cursor(0, 0), 10)
  assert select_t(db) == rows
  let overflow =
    codec.Changes(..changes, shifts: [#("id", 9_223_372_036_854_775_807)])
  exec(db, "DELETE FROM t")
  let assert Error(_) =
    codec.insert(
      db,
      path,
      segment,
      overflow,
      False,
      codec.Cursor(0, 0),
      10,
      1_048_576,
    )
  Nil
}

pub fn survey_test() -> Nil {
  use db, dir <- fixture
  exec(
    db,
    "CREATE TABLE t (id INTEGER PRIMARY KEY, op TEXT, seq INTEGER); CREATE UNIQUE INDEX \"index \"\" op\" ON t(op)",
  )
  exec(db, "INSERT INTO t VALUES (1, 'a', 4), (2, 'b', 9)")
  let path = albedo_file.join(dir, "seg")
  let assert Ok(segment) = export(db, "1", path, "t")
  let changes = codec.Changes([#("id", 0), #("seq", 0)], [], [], "/w", "/w")
  // Shifted keys never collide; the unshifted unique `op` does.
  assert codec.survey(db, path, segment, changes, True)
    == Ok(#([#("id", 2), #("seq", 9)], True))
  let assert Ok(#(_, False)) = codec.survey(db, path, segment, changes, False)
  exec(db, "DELETE FROM t")
  let assert Ok(#(_, False)) = codec.survey(db, path, segment, changes, True)
  Nil
}

fn exec(db: sqlight.Connection, sql: String) -> Nil {
  let assert Ok(Nil) = sqlight.exec(sql, db)
  Nil
}

fn select_t(
  db: sqlight.Connection,
) -> List(#(Int, Option(Int), String, String, Option(String))) {
  let row = {
    use id <- decode.field(0, decode.int)
    use seq <- decode.field(1, decode.optional(decode.int))
    use ws <- decode.field(2, decode.string)
    use body <- decode.field(3, decode.string)
    use sender <- decode.field(4, decode.optional(decode.string))
    decode.success(#(id, seq, ws, body, sender))
  }
  let assert Ok(rows) =
    sqlight.query(
      "SELECT id,seq,ws,body,sender FROM t ORDER BY id",
      db,
      [],
      row,
    )
  rows
}

fn export(
  db: sqlight.Connection,
  filter: String,
  path: String,
  name: String,
) -> Result(transfer.Segment, String) {
  codec.export(
    Table(name, 1, filter),
    "owner",
    db,
    [],
    "/w",
    [],
    path,
    unlimited,
  )
}

fn manifest(rows: Int, bin: BitArray, digest: String) -> transfer.Segment {
  Segment("owner", "t", 1, ["v"], rows, bit_array.byte_size(bin), digest)
}

fn frame(cells: List(BitArray)) -> BitArray {
  let row = bit_array.concat(cells)
  <<bit_array.byte_size(row):32, row:bits>>
}

fn hex(bin: BitArray) -> String {
  digest.hex(digest.sha256(bin))
}

fn contains(haystack: BitArray, needle: BitArray) -> Bool {
  let size = bit_array.byte_size(needle)
  case haystack {
    <<>> -> False
    <<_, rest:bytes>> ->
      bit_array.slice(haystack, 0, size) == Ok(needle) || contains(rest, needle)
    _ -> False
  }
}

fn read_all(path: String, offset: Int, acc: BitArray) -> BitArray {
  let assert Ok(piece) = codec.read_chunk(path, offset)
  case bit_array.byte_size(piece) {
    0 -> acc
    size if size <= chunk ->
      read_all(path, offset + size, bit_array.append(acc, piece))
    _ -> panic as "a chunk longer than the chunk size"
  }
}

/// Redacted columns leave as a reference to no secret and disabled columns
/// as 0, in a segment with the table's own columns, and the row imports.
pub fn export_redacted_replaces_listed_columns_without_changing_shape_test() -> Nil {
  use db, dir <- fixture
  let schema =
    "CREATE TABLE creds (id TEXT PRIMARY KEY, secret TEXT NOT NULL, enabled INTEGER NOT NULL, note TEXT)"
  exec(db, schema)
  exec(db, "INSERT INTO creds VALUES ('h1', 'live-secret-token', 1, 'keep-me')")
  let path = albedo_file.join(dir, "redacted.seg")
  let assert Ok(segment) =
    codec.export_redacted(
      Table("creds", 1, "1"),
      "owner",
      db,
      [],
      "/w",
      [],
      path,
      unlimited,
      ["secret"],
      ["enabled"],
    )
  assert segment.columns == ["id", "secret", "enabled", "note"]
  assert segment.rows == 1
  let assert Ok(raw) = albedo_file.read(path)
  assert !contains(raw, <<"live-secret-token">>)
  assert contains(raw, <<"keep-me">>)
  assert codec.verify(path, segment) == Ok(Nil)
  use dst, _ <- fixture
  exec(dst, schema)
  let assert Ok(codec.Cursor(rows: 1, ..)) =
    codec.insert(
      dst,
      path,
      segment,
      codec.Changes([], [], [], "/w", "/w"),
      False,
      codec.Cursor(0, 0),
      10,
      1_048_576,
    )
  let assert Ok(rows) =
    sqlight.query("SELECT id, secret, enabled, note FROM creds", dst, [], {
      use id <- decode.field(0, decode.string)
      use secret <- decode.field(1, decode.string)
      use enabled <- decode.field(2, decode.int)
      use note <- decode.field(3, decode.string)
      decode.success(#(id, secret, enabled, note))
    })
  // A build that read the column as the secret would act on the row, so it
  // arrives turned off.
  let assert [#("h1", secret, 0, "keep-me")] = rows
  // Redacted to a reference that names no staged secret: unusable here, and
  // unguessable to an older build that reads the column as the secret.
  assert secret != ""
  assert credentials.resolve(
      Ok(credentials.no_staged()),
      "h1",
      credentials.SecretColumn(secret, Some(secret)),
    )
    == Ok("")
}

fn fixture(run: fn(sqlight.Connection, String) -> Nil) -> Nil {
  let dir = scratch.directory("transfer-codec-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(dir) })
  use db <- sqlight.with_connection(":memory:")
  run(db, dir)
}
