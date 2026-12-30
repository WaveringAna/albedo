import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/storage/transcript/replay_expiry/sql/due.sql
pub type DueRow {
  DueRow(session: String, through: Int)
}

/// Generated from src/albedo/records/storage/transcript/replay_expiry/sql/due.sql
pub fn due(
  db db: sqlight.Connection,
  cutoff cutoff: Int,
) -> Result(List(DueRow), String) {
  albedo_sqlite.rows(
    "SELECT s.id AS session, COALESCE(e.through, 0) AS through FROM sessions s LEFT JOIN replay_expiry e ON e.session = s.id WHERE COALESCE(e.pending_from, 0) <= @cutoff AND s.stage <> 'importing' AND s.deletion_id IS NULL AND NOT EXISTS (SELECT 1 FROM session_family f WHERE f.session = s.id AND f.handoff_pending = 1) ORDER BY COALESCE(e.pending_from, 0)",
    on: db,
    with: [sqlight.int(cutoff)],
    expecting: {
      use session <- decode.field(0, decode.string)
      use through <- decode.field(1, decode.int)
      decode.success(DueRow(session:, through:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/replay_expiry/sql/expire_row.sql
pub fn expire_row(
  db db: sqlight.Connection,
  payload payload: BitArray,
  raw_bytes raw_bytes: Option(Int),
  seq seq: Int,
  session session: String,
  expected expected: BitArray,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "UPDATE transcript SET payload_id = NULL, payload = @payload, raw_bytes = @raw_bytes WHERE seq = @seq AND session = @session AND (SELECT CAST(body AS BLOB) FROM transcript_contents WHERE seq = @seq) = @expected RETURNING seq AS seq",
    on: db,
    with: [
      sqlight.blob(payload),
      sqlight.nullable(sqlight.int, raw_bytes),
      sqlight.int(seq),
      sqlight.text(session),
      sqlight.blob(expected),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/replay_expiry/sql/page.sql
pub type PageRow {
  PageRow(seq: Int, timestamp: Option(Int), payload: Option(BitArray))
}

/// Generated from src/albedo/records/storage/transcript/replay_expiry/sql/page.sql
pub fn page(
  db db: sqlight.Connection,
  cutoff cutoff: Int,
  session session: String,
  after after: Int,
  limit limit: Int,
  bytes bytes: Int,
) -> Result(List(PageRow), String) {
  albedo_sqlite.rows(
    "SELECT seq, timestamp, CASE WHEN timestamp <= @cutoff THEN CAST(body AS BLOB) END AS payload FROM transcript_contents WHERE seq IN ( SELECT seq FROM ( SELECT seq, size, SUM(size) OVER (ORDER BY seq) AS through FROM ( SELECT seq, COALESCE(raw_bytes, length(body)) AS size FROM transcript_contents WHERE session = @session AND seq > @after AND row_class = 'other' ORDER BY seq LIMIT @limit ) ) WHERE through - size < @bytes ) ORDER BY seq",
    on: db,
    with: [
      sqlight.int(cutoff),
      sqlight.text(session),
      sqlight.int(after),
      sqlight.int(limit),
      sqlight.int(bytes),
    ],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use timestamp <- decode.field(1, decode.optional(decode.int))
      use payload <- decode.field(2, decode.optional(decode.bit_array))
      decode.success(PageRow(seq:, timestamp:, payload:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/replay_expiry/sql/save_progress.sql
pub fn save_progress(
  db db: sqlight.Connection,
  through through: Int,
  pending_from pending_from: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO replay_expiry(session, through, pending_from) SELECT id, @through, @pending_from FROM sessions WHERE id = @session ON CONFLICT(session) DO UPDATE SET through = excluded.through, pending_from = excluded.pending_from",
    on: db,
    with: [
      sqlight.int(through),
      sqlight.int(pending_from),
      sqlight.text(session),
    ],
  )
}
