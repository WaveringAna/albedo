import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/usage/wrapped/sql/snapshot.sql
pub type SnapshotRow {
  SnapshotRow(
    utc_offset_minutes: Int,
    computed_at: Option(Int),
    report: Option(String),
    kaomoji: Option(String),
    job_offset: Option(Int),
    job_started_at: Option(Int),
    failed_at: Option(Int),
    failure: Option(String),
    job_done: Option(Int),
    job_total: Option(Int),
  )
}

/// Shared return type for queries in this directory:
///   src/albedo/records/usage/wrapped/sql/assistant_rows.sql
pub type TextRow {
  TextRow(seq: Int, payload: Option(BitArray))
}

fn snapshot_row_decoder() -> decode.Decoder(SnapshotRow) {
  use utc_offset_minutes <- decode.field(0, decode.int)
  use computed_at <- decode.field(1, decode.optional(decode.int))
  use report <- decode.field(2, decode.optional(decode.string))
  use kaomoji <- decode.field(3, decode.optional(decode.string))
  use job_offset <- decode.field(4, decode.optional(decode.int))
  use job_started_at <- decode.field(5, decode.optional(decode.int))
  use failed_at <- decode.field(6, decode.optional(decode.int))
  use failure <- decode.field(7, decode.optional(decode.string))
  use job_done <- decode.field(8, decode.optional(decode.int))
  use job_total <- decode.field(9, decode.optional(decode.int))
  decode.success(SnapshotRow(
    utc_offset_minutes:,
    computed_at:,
    report:,
    kaomoji:,
    job_offset:,
    job_started_at:,
    failed_at:,
    failure:,
    job_done:,
    job_total:,
  ))
}

fn text_row_decoder() -> decode.Decoder(TextRow) {
  use seq <- decode.field(0, decode.int)
  use payload <- decode.field(1, decode.optional(decode.bit_array))
  decode.success(TextRow(seq:, payload:))
}

/// Generated from src/albedo/records/usage/wrapped/sql/assistant_rows.sql
pub fn assistant_rows(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
  after after: Int,
  last last: Int,
  limit limit: Int,
) -> Result(List(TextRow), String) {
  albedo_sqlite.rows(
    "SELECT t.seq, CASE WHEN t.row_class = 'other' AND t.timestamp >= @since AND t.timestamp < @until AND t.timestamp >= COALESCE(s.created_at, 0) AND (t.raw_bytes IS NOT NULL OR instr(substr(t.payload, 1, 32), CAST('tool_output' AS BLOB)) = 0) THEN t.body END AS payload FROM transcript_contents t JOIN sessions s ON s.id = t.session WHERE t.seq > @after AND t.seq <= @last ORDER BY t.seq LIMIT @limit",
    on: db,
    with: [
      sqlight.int(since),
      sqlight.int(until),
      sqlight.int(after),
      sqlight.int(last),
      sqlight.int(limit),
    ],
    expecting: text_row_decoder(),
  )
}

/// Generated from src/albedo/records/usage/wrapped/sql/claim.sql
pub fn claim(
  db db: sqlight.Connection,
  year year: Int,
  offset offset: Int,
  now now: Int,
  expired expired: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO wrapped_snapshots(year, job_offset, job_started_at) VALUES(@year, @offset, @now) ON CONFLICT(year) DO UPDATE SET job_offset = excluded.job_offset, job_started_at = excluded.job_started_at, job_done = NULL, job_total = NULL WHERE wrapped_snapshots.job_started_at IS NULL OR wrapped_snapshots.job_started_at < @expired RETURNING year",
    on: db,
    with: [
      sqlight.int(year),
      sqlight.int(offset),
      sqlight.int(now),
      sqlight.int(expired),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/usage/wrapped/sql/clear_seen.sql
pub fn clear_seen(
  db db: sqlight.Connection,
  year year: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM wrapped_seen WHERE year = @year",
    on: db,
    with: [sqlight.int(year)],
  )
}

/// Generated from src/albedo/records/usage/wrapped/sql/count_rows.sql
pub fn count_rows(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) FROM transcript",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/usage/wrapped/sql/fail.sql
pub fn fail(
  db db: sqlight.Connection,
  now now: Int,
  failure failure: String,
  year year: Int,
  started started: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE wrapped_snapshots SET job_started_at = NULL, job_done = NULL, job_total = NULL, failed_at = @now, failure = @failure WHERE year = @year AND job_started_at = @started",
    on: db,
    with: [
      sqlight.int(now),
      sqlight.text(failure),
      sqlight.int(year),
      sqlight.int(started),
    ],
  )
}

/// Generated from src/albedo/records/usage/wrapped/sql/finish.sql
pub fn finish(
  db db: sqlight.Connection,
  offset offset: Int,
  now now: Int,
  report report: String,
  kaomoji kaomoji: String,
  year year: Int,
  started started: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE wrapped_snapshots SET utc_offset_minutes = @offset, computed_at = @now, report = @report, kaomoji = @kaomoji, job_offset = NULL, job_started_at = NULL, job_done = NULL, job_total = NULL, failed_at = NULL, failure = NULL WHERE year = @year AND job_started_at = @started",
    on: db,
    with: [
      sqlight.int(offset),
      sqlight.int(now),
      sqlight.text(report),
      sqlight.text(kaomoji),
      sqlight.int(year),
      sqlight.int(started),
    ],
  )
}

/// Generated from src/albedo/records/usage/wrapped/sql/last_seq.sql
pub fn last_seq(
  db db: sqlight.Connection,
) -> Result(List(Option(Int)), String) {
  albedo_sqlite.rows(
    "SELECT MAX(seq) AS seq FROM transcript",
    on: db,
    with: [],
    expecting: decode.field(0, decode.optional(decode.int), decode.success),
  )
}

/// Generated from src/albedo/records/usage/wrapped/sql/mark_seen.sql
pub fn mark_seen(
  db db: sqlight.Connection,
  year year: Int,
  now now: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO wrapped_seen(year, seen_at) VALUES(@year, @now) ON CONFLICT(year) DO NOTHING",
    on: db,
    with: [sqlight.int(year), sqlight.int(now)],
  )
}

/// Generated from src/albedo/records/usage/wrapped/sql/record_progress.sql
pub fn record_progress(
  db db: sqlight.Connection,
  done done: Int,
  total total: Int,
  year year: Int,
  started started: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE wrapped_snapshots SET job_done = @done, job_total = @total WHERE year = @year AND job_started_at = @started",
    on: db,
    with: [
      sqlight.int(done),
      sqlight.int(total),
      sqlight.int(year),
      sqlight.int(started),
    ],
  )
}

/// Generated from src/albedo/records/usage/wrapped/sql/release_jobs.sql
pub fn release_jobs(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE wrapped_snapshots SET job_started_at = NULL, job_done = NULL, job_total = NULL WHERE job_started_at IS NOT NULL",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/usage/wrapped/sql/seen.sql
pub fn seen(
  db db: sqlight.Connection,
  year year: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT seen_at FROM wrapped_seen WHERE year = @year",
    on: db,
    with: [sqlight.int(year)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/usage/wrapped/sql/snapshot.sql
pub fn snapshot(
  db db: sqlight.Connection,
  year year: Int,
) -> Result(List(SnapshotRow), String) {
  albedo_sqlite.rows(
    "SELECT utc_offset_minutes, computed_at, report, kaomoji, job_offset, job_started_at, failed_at, failure, job_done, job_total FROM wrapped_snapshots WHERE year = @year",
    on: db,
    with: [sqlight.int(year)],
    expecting: snapshot_row_decoder(),
  )
}
