import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/storage/migrations/transcript_payloads/sql/applied.sql
pub fn applied(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM migrations WHERE name='transcript_payloads'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/migrations/transcript_payloads/sql/compress_row.sql
pub fn compress_row(
  db db: sqlight.Connection,
  payload payload: BitArray,
  raw_bytes raw_bytes: Option(Int),
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript SET payload=@payload,raw_bytes=@raw_bytes WHERE seq=@seq",
    on: db,
    with: [
      sqlight.blob(payload),
      sqlight.nullable(sqlight.int, raw_bytes),
      sqlight.int(seq),
    ],
  )
}

/// Generated from src/albedo/records/storage/migrations/transcript_payloads/sql/mark_applied.sql
pub fn mark_applied(
  db db: sqlight.Connection,
  applied_at applied_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO migrations(name, applied_at) VALUES ('transcript_payloads', @applied_at)",
    on: db,
    with: [sqlight.int(applied_at)],
  )
}

/// Generated from src/albedo/records/storage/migrations/transcript_payloads/sql/output_trigger.sql
pub fn output_trigger(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS present FROM sqlite_schema WHERE type='trigger' AND name='cells_keep_replaced_output'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/migrations/transcript_payloads/sql/pause_rewrite_triggers.sql
pub fn pause_rewrite_triggers(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/transcript_payloads/sql/pause_rewrite_triggers.sql",
      "DROP TRIGGER transcript_rewrite_update;\nDROP TRIGGER transcript_text_update;\nDROP TRIGGER IF EXISTS cells_keep_replaced_output;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/transcript_payloads/sql/uncompressed.sql
pub type UncompressedRow {
  UncompressedRow(seq: Int, payload: BitArray)
}

/// Generated from src/albedo/records/storage/migrations/transcript_payloads/sql/uncompressed.sql
pub fn uncompressed(
  db db: sqlight.Connection,
  after after: Int,
  limit limit: Int,
  bytes bytes: Int,
) -> Result(List(UncompressedRow), String) {
  albedo_sqlite.rows(
    "SELECT seq, payload FROM transcript WHERE seq IN ( SELECT seq FROM ( SELECT seq, size, SUM(size) OVER (ORDER BY seq) AS through FROM ( SELECT seq, length(payload) AS size FROM transcript WHERE seq > @after AND raw_bytes IS NULL AND typeof(payload) = 'blob' AND length(payload) >= 512 ORDER BY seq LIMIT @limit ) ) WHERE through - size < @bytes ) ORDER BY seq",
    on: db,
    with: [sqlight.int(after), sqlight.int(limit), sqlight.int(bytes)],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(UncompressedRow(seq:, payload:))
    },
  )
}
