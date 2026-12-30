import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/transcript/transcript_rows/sql/image_fits.sql
///   src/albedo/records/storage/transcript/transcript_rows/sql/newest.sql
pub type PayloadRow {
  PayloadRow(seq: Int, payload: BitArray)
}

fn payload_row_decoder() -> decode.Decoder(PayloadRow) {
  use seq <- decode.field(0, decode.int)
  use payload <- decode.field(1, decode.bit_array)
  decode.success(PayloadRow(seq:, payload:))
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/bounds.sql
pub type BoundsRow {
  BoundsRow(low: Int, high: Int)
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/bounds.sql
pub fn bounds(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(BoundsRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST((SELECT COALESCE(MIN(seq), 1) FROM transcript WHERE session = @session) AS INTEGER) AS low, CAST((SELECT COALESCE(MAX(seq), 0) FROM transcript WHERE session = @session) AS INTEGER) AS high",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use low <- decode.field(0, decode.int)
      use high <- decode.field(1, decode.int)
      decode.success(BoundsRow(low:, high:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/candidate_count.sql
pub fn candidate_count(
  db db: sqlight.Connection,
  query query: String,
  candidate_limit candidate_limit: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) AS count FROM ( SELECT rowid FROM transcript_text WHERE transcript_text MATCH (@query || '') UNION ALL SELECT seq FROM transcript_text_pending LIMIT @candidate_limit )",
    on: db,
    with: [sqlight.text(query), sqlight.int(candidate_limit)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/candidate_sessions.sql
pub fn candidate_sessions(
  db db: sqlight.Connection,
  query query: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT session FROM transcript INDEXED BY transcript_session WHERE seq IN ( SELECT rowid FROM transcript_text WHERE transcript_text MATCH (@query || '') UNION ALL SELECT seq FROM transcript_text_pending )",
    on: db,
    with: [sqlight.text(query)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/covered_users.sql
pub fn covered_users(
  db db: sqlight.Connection,
  session session: String,
  after after: Int,
  upper upper: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(COUNT(*) AS INTEGER) AS count FROM transcript WHERE session=@session AND seq>@after AND seq<=@upper AND row_class IN ('user','image_fit')",
    on: db,
    with: [sqlight.text(session), sqlight.int(after), sqlight.int(upper)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/has_uncovered.sql
pub fn has_uncovered(
  db db: sqlight.Connection,
  session session: String,
  after after: Int,
  upper upper: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS(SELECT 1 FROM transcript WHERE session=@session AND seq>@after AND seq<=@upper) AS INTEGER) AS uncovered",
    on: db,
    with: [sqlight.text(session), sqlight.int(after), sqlight.int(upper)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/heal_in.sql
pub fn heal_in(
  db db: sqlight.Connection,
  seq seq: Option(Int),
  session session: String,
  payload payload: BitArray,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO transcript_quarantine(seq,session,payload,healed_at) VALUES(?,?,?,unixepoch())",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, seq),
      sqlight.text(session),
      sqlight.blob(payload),
    ],
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/holding.sql
pub fn holding(
  db db: sqlight.Connection,
  query query: String,
  session session: String,
  limit limit: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT t.seq FROM transcript_text CROSS JOIN transcript t ON t.seq = transcript_text.rowid WHERE transcript_text MATCH (@query || '') AND t.session = @session AND transcript_text.rowid BETWEEN (SELECT min(seq) FROM transcript WHERE session = @session) AND (SELECT max(seq) FROM transcript WHERE session = @session) ORDER BY t.seq DESC LIMIT @limit",
    on: db,
    with: [sqlight.text(query), sqlight.text(session), sqlight.int(limit)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/image_fits.sql
pub fn image_fits(
  db db: sqlight.Connection,
  session session: String,
  first first: Int,
  upper upper: Int,
) -> Result(List(PayloadRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,CAST(body AS BLOB) AS payload FROM transcript_contents WHERE session=@session AND seq>=@first AND seq<=@upper AND row_class='image_fit' ORDER BY seq DESC",
    on: db,
    with: [sqlight.text(session), sqlight.int(first), sqlight.int(upper)],
    expecting: payload_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/latest_covered.sql
pub fn latest_covered(
  db db: sqlight.Connection,
  session session: String,
  upper upper: Int,
) -> Result(List(Option(Int)), String) {
  albedo_sqlite.rows(
    "SELECT CAST(MAX(seq) AS INTEGER) AS latest FROM transcript WHERE session=@session AND seq<=@upper AND row_class IN ('user','image_fit')",
    on: db,
    with: [sqlight.text(session), sqlight.int(upper)],
    expecting: decode.field(0, decode.optional(decode.int), decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/latest_user.sql
pub fn latest_user(
  db db: sqlight.Connection,
  session session: String,
  upper upper: Int,
  offset offset: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT seq FROM transcript WHERE session=@session AND seq<=@upper AND row_class IN ('user','image_fit') ORDER BY seq DESC LIMIT 1 OFFSET @offset",
    on: db,
    with: [sqlight.text(session), sqlight.int(upper), sqlight.int(offset)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/newest.sql
pub fn newest(
  db db: sqlight.Connection,
  session session: String,
  limit limit: Int,
) -> Result(List(PayloadRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,CAST(body AS BLOB) AS payload FROM transcript_contents WHERE session=@session ORDER BY seq DESC LIMIT @limit",
    on: db,
    with: [sqlight.text(session), sqlight.int(limit)],
    expecting: payload_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/range_before.sql
pub type RangeBeforeRow {
  RangeBeforeRow(first: Option(Int), last: Option(Int))
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/range_before.sql
pub fn range_before(
  db db: sqlight.Connection,
  session session: String,
  before before: Int,
) -> Result(List(RangeBeforeRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(MIN(seq) AS INTEGER) AS first, CAST(MAX(seq) AS INTEGER) AS last FROM transcript WHERE session=@session AND seq<@before",
    on: db,
    with: [sqlight.text(session), sqlight.int(before)],
    expecting: {
      use first <- decode.field(0, decode.optional(decode.int))
      use last <- decode.field(1, decode.optional(decode.int))
      decode.success(RangeBeforeRow(first:, last:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/replace_quarantined_entry.sql
pub fn replace_quarantined_entry(
  db db: sqlight.Connection,
  payload payload: BitArray,
  row_class row_class: Option(String),
  row_kind row_kind: Option(String),
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript SET payload_id=NULL,payload=?,raw_bytes=NULL,row_class=?,row_kind=? WHERE seq=?",
    on: db,
    with: [
      sqlight.blob(payload),
      sqlight.nullable(sqlight.text, row_class),
      sqlight.nullable(sqlight.text, row_kind),
      sqlight.int(seq),
    ],
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/search_payloads.sql
pub type SearchPayloadsRow {
  SearchPayloadsRow(session: String, seq: Int, payload: BitArray)
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/search_payloads.sql
pub fn search_payloads(
  db db: sqlight.Connection,
  seqs seqs: String,
  bytes bytes: Int,
) -> Result(List(SearchPayloadsRow), String) {
  albedo_sqlite.rows(
    "SELECT session, seq, CAST(body AS BLOB) AS payload FROM transcript_contents WHERE seq IN ( SELECT seq FROM ( SELECT t.seq, COALESCE(t.raw_bytes, length(t.payload)) AS size, SUM(COALESCE(t.raw_bytes, length(t.payload))) OVER (ORDER BY wanted.key) AS total FROM json_each(@seqs) wanted CROSS JOIN transcript t ON t.seq = wanted.value ) WHERE total - size < @bytes ) ORDER BY seq DESC",
    on: db,
    with: [sqlight.text(seqs), sqlight.int(bytes)],
    expecting: {
      use session <- decode.field(0, decode.string)
      use seq <- decode.field(1, decode.int)
      use payload <- decode.field(2, decode.bit_array)
      decode.success(SearchPayloadsRow(session:, seq:, payload:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/search_rows.sql
pub type SearchRowsRow {
  SearchRowsRow(session: String, seq: Int)
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/search_rows.sql
pub fn search_rows(
  db db: sqlight.Connection,
  query query: String,
  before before: Int,
  limit limit: Int,
) -> Result(List(SearchRowsRow), String) {
  albedo_sqlite.rows(
    "SELECT t.session, t.seq FROM ( SELECT rowid AS seq FROM transcript_text WHERE transcript_text MATCH (@query || '') AND rowid <= @before UNION ALL SELECT seq FROM transcript_text_pending WHERE seq <= @before ORDER BY seq DESC LIMIT @limit ) AS hits CROSS JOIN transcript t ON t.seq = hits.seq ORDER BY hits.seq DESC",
    on: db,
    with: [sqlight.text(query), sqlight.int(before), sqlight.int(limit)],
    expecting: {
      use session <- decode.field(0, decode.string)
      use seq <- decode.field(1, decode.int)
      decode.success(SearchRowsRow(session:, seq:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/seqs.sql
pub fn seqs(
  db db: sqlight.Connection,
  session session: String,
  after after: Int,
  limit limit: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT seq FROM transcript WHERE session=@session AND seq>@after ORDER BY seq LIMIT @limit",
    on: db,
    with: [sqlight.text(session), sqlight.int(after), sqlight.int(limit)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/snapshot.sql
pub type SnapshotRow {
  SnapshotRow(upper: Int, continuation_upper: Int)
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/snapshot.sql
pub fn snapshot(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(SnapshotRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(COALESCE((SELECT MAX(seq) FROM transcript WHERE session = @session), 0) AS INTEGER) AS upper, CAST(COALESCE((SELECT MAX(rowid) FROM continuation_markers WHERE session = @session), 0) AS INTEGER) AS continuation_upper",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use upper <- decode.field(0, decode.int)
      use continuation_upper <- decode.field(1, decode.int)
      decode.success(SnapshotRow(upper:, continuation_upper:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/sources.sql
pub type SourcesRow {
  SourcesRow(
    seq: Int,
    payload: BitArray,
    timestamp: Option(Int),
    provider: Option(String),
    thought_ms: Option(Int),
    phase: Option(String),
    stamped: Int,
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/sources.sql
pub fn sources(
  db db: sqlight.Connection,
  session session: String,
  after after: Int,
  upper upper: Int,
  limit limit: Int,
) -> Result(List(SourcesRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,CAST(body AS BLOB) AS payload,timestamp,provider,thought_ms,phase,stamped FROM transcript_contents WHERE session=@session AND seq>@after AND seq<=@upper ORDER BY seq LIMIT @limit",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(after),
      sqlight.int(upper),
      sqlight.int(limit),
    ],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use payload <- decode.field(1, decode.bit_array)
      use timestamp <- decode.field(2, decode.optional(decode.int))
      use provider <- decode.field(3, decode.optional(decode.string))
      use thought_ms <- decode.field(4, decode.optional(decode.int))
      use phase <- decode.field(5, decode.optional(decode.string))
      use stamped <- decode.field(6, decode.int)
      decode.success(SourcesRow(
        seq:,
        payload:,
        timestamp:,
        provider:,
        thought_ms:,
        phase:,
        stamped:,
      ))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/span.sql
pub type SpanRow {
  SpanRow(first: Option(Int), last: Option(Int))
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/span.sql
pub fn span(
  db db: sqlight.Connection,
  session session: String,
  low low: Int,
  high high: Int,
) -> Result(List(SpanRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST((SELECT timestamp FROM transcript WHERE session = @session AND seq >= @low ORDER BY seq LIMIT 1) AS INTEGER) AS first, CAST((SELECT timestamp FROM transcript WHERE session = @session AND seq <= @high ORDER BY seq DESC LIMIT 1) AS INTEGER) AS last",
    on: db,
    with: [sqlight.text(session), sqlight.int(low), sqlight.int(high)],
    expecting: {
      use first <- decode.field(0, decode.optional(decode.int))
      use last <- decode.field(1, decode.optional(decode.int))
      decode.success(SpanRow(first:, last:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/sparse_candidate_sessions.sql
pub fn sparse_candidate_sessions(
  db db: sqlight.Connection,
  query query: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT session FROM transcript NOT INDEXED WHERE seq IN ( SELECT rowid FROM transcript_text WHERE transcript_text MATCH (@query || '') UNION ALL SELECT seq FROM transcript_text_pending )",
    on: db,
    with: [sqlight.text(query)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/uploads.sql
pub fn uploads(
  db db: sqlight.Connection,
  session session: String,
  limit limit: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT seq FROM transcript WHERE session = @session AND row_class = 'user' AND instr(payload, CAST('user_image' AS BLOB)) > 0 ORDER BY seq DESC LIMIT @limit",
    on: db,
    with: [sqlight.text(session), sqlight.int(limit)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/uploads_before.sql
pub fn uploads_before(
  db db: sqlight.Connection,
  session session: String,
  before before: Int,
  limit limit: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT seq FROM transcript WHERE session = @session AND row_class = 'user' AND instr(payload, CAST('user_image' AS BLOB)) > 0 AND seq < @before ORDER BY seq DESC LIMIT @limit",
    on: db,
    with: [sqlight.text(session), sqlight.int(before), sqlight.int(limit)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/sql/user_payload.sql
pub fn user_payload(
  db db: sqlight.Connection,
  session session: String,
  seq seq: Int,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT CAST(body AS BLOB) AS payload FROM transcript_contents WHERE session=@session AND seq=@seq AND row_class='user'",
    on: db,
    with: [sqlight.text(session), sqlight.int(seq)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}
