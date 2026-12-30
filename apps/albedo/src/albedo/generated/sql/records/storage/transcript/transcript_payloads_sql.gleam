import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/applied.sql
pub fn applied(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM migrations WHERE name='transcript_sharing'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/candidates.sql
pub type CandidatesRow {
  CandidatesRow(seq: Int, payload: BitArray)
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/candidates.sql
pub fn candidates(
  db db: sqlight.Connection,
  after after: Int,
  limit limit: Int,
  bytes bytes: Int,
) -> Result(List(CandidatesRow), String) {
  albedo_sqlite.rows(
    "SELECT seq, payload FROM transcript WHERE seq IN ( SELECT seq FROM ( SELECT seq, size, SUM(size) OVER (ORDER BY seq) AS through FROM ( SELECT seq, COALESCE(raw_bytes,length(payload)) AS size FROM transcript WHERE seq > @after AND payload_id IS NULL AND typeof(payload) = 'blob' AND COALESCE(raw_bytes,length(payload)) >= 64 ORDER BY seq LIMIT @limit ) ) WHERE through - size < @bytes ) ORDER BY seq",
    on: db,
    with: [sqlight.int(after), sqlight.int(limit), sqlight.int(bytes)],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(CandidatesRow(seq:, payload:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/compress_row.sql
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

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/copies.sql
pub type CopiesRow {
  CopiesRow(seq: Int, original: Option(Int))
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/copies.sql
pub fn copies(
  db db: sqlight.Connection,
  after after: Int,
  limit limit: Int,
  bytes bytes: Int,
) -> Result(List(CopiesRow), String) {
  albedo_sqlite.rows(
    "SELECT t.seq, ( SELECT COALESCE(s.payload_id, s.seq) FROM transcript_contents s WHERE s.timestamp=t.timestamp AND s.raw_bytes=t.raw_bytes AND s.seq<t.seq AND s.body=t.payload ORDER BY s.seq LIMIT 1 ) AS original FROM transcript t WHERE t.seq IN ( SELECT seq FROM ( SELECT seq, size, SUM(size) OVER (ORDER BY seq) AS through FROM ( SELECT seq, raw_bytes AS size FROM transcript WHERE seq>@after AND raw_bytes IS NOT NULL AND timestamp IS NOT NULL AND payload_id IS NULL AND length(payload)>=128 ORDER BY seq LIMIT @limit ) ) WHERE through - size < @bytes ) ORDER BY t.seq",
    on: db,
    with: [sqlight.int(after), sqlight.int(limit), sqlight.int(bytes)],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use original <- decode.field(1, decode.optional(decode.int))
      decode.success(CopiesRow(seq:, original:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/finish_copies.sql
pub fn finish_copies(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/transcript/transcript_payloads/sql/finish_copies.sql",
      "DROP INDEX IF EXISTS transcript_copy_candidates;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/index_copies.sql
pub fn index_copies(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/transcript/transcript_payloads/sql/index_copies.sql",
      "CREATE INDEX IF NOT EXISTS transcript_copy_candidates ON transcript(timestamp,raw_bytes)\nWHERE raw_bytes IS NOT NULL;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/link_copies.sql
pub fn link_copies(
  db db: sqlight.Connection,
  original original: Int,
  copy copy: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "UPDATE transcript SET payload_id=@original, payload=X'' WHERE seq IN (@original,@copy) AND payload_id IS NULL AND payload=(SELECT payload FROM transcript_bodies WHERE id=@original) RETURNING seq",
    on: db,
    with: [sqlight.int(original), sqlight.int(copy)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/mark_applied.sql
pub fn mark_applied(
  db db: sqlight.Connection,
  applied_at applied_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO migrations(name, applied_at) VALUES ('transcript_sharing', @applied_at)",
    on: db,
    with: [sqlight.int(applied_at)],
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/output_trigger.sql
pub fn output_trigger(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS present FROM sqlite_schema WHERE type='trigger' AND name='cells_keep_replaced_output'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/pause_rewrite_triggers.sql
pub fn pause_rewrite_triggers(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/transcript/transcript_payloads/sql/pause_rewrite_triggers.sql",
      "DROP TRIGGER transcript_rewrite_update;\nDROP TRIGGER transcript_text_update;\nDROP TRIGGER IF EXISTS cells_keep_replaced_output;\nDROP TRIGGER IF EXISTS cells_keep_deleted_output;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/save_copy.sql
pub fn save_copy(
  db db: sqlight.Connection,
  original original: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO transcript_bodies(id,payload) SELECT seq, payload FROM transcript WHERE seq=@original AND payload_id IS NULL",
    on: db,
    with: [sqlight.int(original)],
  )
}
