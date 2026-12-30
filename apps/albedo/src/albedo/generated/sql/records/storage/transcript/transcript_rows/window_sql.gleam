import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/transcript/transcript_rows/window/sql/window_ascending.sql
///   src/albedo/records/storage/transcript/transcript_rows/window/sql/window_descending.sql
pub type SearchWindowRow {
  SearchWindowRow(
    last: Int,
    hit_seq: Option(Int),
    hit_payload: Option(BitArray),
    hit_raw_bytes: Option(Int),
  )
}

fn search_window_row_decoder() -> decode.Decoder(SearchWindowRow) {
  use last <- decode.field(0, decode.int)
  use hit_seq <- decode.field(1, decode.optional(decode.int))
  use hit_payload <- decode.field(2, decode.optional(decode.bit_array))
  use hit_raw_bytes <- decode.field(3, decode.optional(decode.int))
  decode.success(SearchWindowRow(last:, hit_seq:, hit_payload:, hit_raw_bytes:))
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/window/sql/window_ascending.sql
pub fn window_ascending(
  db db: sqlight.Connection,
  session session: String,
  low low: Int,
  cursor cursor: Int,
  high high: Int,
  page_rows page_rows: Int,
  probe probe: String,
) -> Result(List(SearchWindowRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(page_last AS INTEGER) AS last, CAST(hit_seq AS INTEGER) AS hit_seq, CAST(CASE WHEN typeof(hit_payload) IN ('blob', 'text') THEN hit_payload END AS BLOB) AS hit_payload, CAST(hit_raw_bytes AS INTEGER) AS hit_raw_bytes FROM ( WITH page AS MATERIALIZED ( SELECT seq FROM ( SELECT seq, size, sum(size) OVER (ORDER BY seq ASC) AS through FROM ( SELECT seq, COALESCE(raw_bytes, length(payload)) AS size FROM transcript WHERE session = @session AND seq > max(@low - 1, @cursor) AND seq <= @high ORDER BY seq ASC LIMIT @page_rows ) ) WHERE through - size < 8388608 ), hits AS ( SELECT seq, body AS payload, raw_bytes FROM transcript_contents WHERE seq IN page AND (raw_bytes IS NOT NULL OR instr(lower(payload), @probe) > 0) ) SELECT (SELECT COALESCE(MAX(seq), -1) FROM page) AS page_last, hits.seq AS hit_seq, hits.payload AS hit_payload, hits.raw_bytes AS hit_raw_bytes FROM (SELECT 1) LEFT JOIN hits ON 1 ) ORDER BY hit_seq ASC",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(low),
      sqlight.int(cursor),
      sqlight.int(high),
      sqlight.int(page_rows),
      sqlight.text(probe),
    ],
    expecting: search_window_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/window/sql/window_descending.sql
pub fn window_descending(
  db db: sqlight.Connection,
  session session: String,
  low low: Int,
  cursor cursor: Int,
  high high: Int,
  page_rows page_rows: Int,
  probe probe: String,
) -> Result(List(SearchWindowRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(page_last AS INTEGER) AS last, CAST(hit_seq AS INTEGER) AS hit_seq, CAST(CASE WHEN typeof(hit_payload) IN ('blob', 'text') THEN hit_payload END AS BLOB) AS hit_payload, CAST(hit_raw_bytes AS INTEGER) AS hit_raw_bytes FROM ( WITH page AS MATERIALIZED ( SELECT seq FROM ( SELECT seq, size, sum(size) OVER (ORDER BY seq DESC) AS through FROM ( SELECT seq, COALESCE(raw_bytes, length(payload)) AS size FROM transcript WHERE session = @session AND seq >= @low AND seq < min(@cursor, @high + 1) ORDER BY seq DESC LIMIT @page_rows ) ) WHERE through - size < 8388608 ), hits AS ( SELECT seq, body AS payload, raw_bytes FROM transcript_contents WHERE seq IN page AND (raw_bytes IS NOT NULL OR instr(lower(payload), @probe) > 0) ) SELECT (SELECT COALESCE(MIN(seq), -1) FROM page) AS page_last, hits.seq AS hit_seq, hits.payload AS hit_payload, hits.raw_bytes AS hit_raw_bytes FROM (SELECT 1) LEFT JOIN hits ON 1 ) ORDER BY hit_seq DESC",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(low),
      sqlight.int(cursor),
      sqlight.int(high),
      sqlight.int(page_rows),
      sqlight.text(probe),
    ],
    expecting: search_window_row_decoder(),
  )
}
