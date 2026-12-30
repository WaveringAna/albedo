import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_snapcompact/migrations/binary/sql/add_archive_packed.sql
pub fn add_archive_packed(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_snapcompact/migrations/binary/sql/add_archive_packed.sql",
      #("snapcompact_archive", [
        #("packed", "ALTER TABLE snapcompact_archive ADD COLUMN packed BLOB;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_ext_snapcompact/migrations/binary/sql/add_frame_png.sql
pub fn add_frame_png(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_snapcompact/migrations/binary/sql/add_frame_png.sql",
      #("snapcompact_frames", [
        #("png", "ALTER TABLE snapcompact_frames ADD COLUMN png BLOB;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_ext_snapcompact/migrations/binary/sql/archive_page.sql
pub type ArchivePageRow {
  ArchivePageRow(row_id: Int, text: BitArray)
}

/// Generated from src/albedo_ext_snapcompact/migrations/binary/sql/archive_page.sql
pub fn archive_page(
  db db: sqlight.Connection,
  after after: Int,
) -> Result(List(ArchivePageRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(rowid AS INTEGER) AS row_id, CAST(text AS BLOB) AS text FROM snapcompact_archive WHERE rowid > (@after + 0) AND packed IS NULL ORDER BY rowid LIMIT 16",
    on: db,
    with: [sqlight.int(after)],
    expecting: {
      use row_id <- decode.field(0, decode.int)
      use text <- decode.field(1, decode.bit_array)
      decode.success(ArchivePageRow(row_id:, text:))
    },
  )
}

/// Generated from src/albedo_ext_snapcompact/migrations/binary/sql/frame_page.sql
pub type FramePageRow {
  FramePageRow(row_id: Int, data: BitArray)
}

/// Generated from src/albedo_ext_snapcompact/migrations/binary/sql/frame_page.sql
pub fn frame_page(
  db db: sqlight.Connection,
  after after: Int,
) -> Result(List(FramePageRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(rowid AS INTEGER) AS row_id, CAST(data AS BLOB) AS data FROM snapcompact_frames WHERE rowid > (@after + 0) AND png IS NULL ORDER BY rowid LIMIT 16",
    on: db,
    with: [sqlight.int(after)],
    expecting: {
      use row_id <- decode.field(0, decode.int)
      use data <- decode.field(1, decode.bit_array)
      decode.success(FramePageRow(row_id:, data:))
    },
  )
}

/// Generated from src/albedo_ext_snapcompact/migrations/binary/sql/pack_archive.sql
pub fn pack_archive(
  db db: sqlight.Connection,
  packed packed: Option(BitArray),
  row_id row_id: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE snapcompact_archive SET text = '', packed = @packed WHERE rowid = (@row_id + 0)",
    on: db,
    with: [sqlight.nullable(sqlight.blob, packed), sqlight.int(row_id)],
  )
}

/// Generated from src/albedo_ext_snapcompact/migrations/binary/sql/pack_frame.sql
pub fn pack_frame(
  db db: sqlight.Connection,
  png png: Option(BitArray),
  row_id row_id: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE snapcompact_frames SET data = '', png = @png WHERE rowid = (@row_id + 0)",
    on: db,
    with: [sqlight.nullable(sqlight.blob, png), sqlight.int(row_id)],
  )
}
