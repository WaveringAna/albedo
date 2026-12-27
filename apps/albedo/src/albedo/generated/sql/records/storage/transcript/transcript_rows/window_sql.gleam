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
  )
}

fn search_window_row_decoder() -> decode.Decoder(SearchWindowRow) {
  use last <- decode.field(0, decode.int)
  use hit_seq <- decode.field(1, decode.optional(decode.int))
  use hit_payload <- decode.field(2, decode.optional(decode.bit_array))
  decode.success(SearchWindowRow(last:, hit_seq:, hit_payload:))
}

/// Generated from src/albedo/records/storage/transcript/transcript_rows/window/sql/window_ascending.sql
pub fn window_ascending(
  db db: sqlight.Connection,
  session session: String,
  low low: Int,
  high high: Int,
  cursor cursor: Int,
  page_rows page_rows: Int,
  probe probe: String,
) -> Result(List(SearchWindowRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(page_last AS INTEGER) AS last, CAST(hit_seq AS INTEGER) AS hit_seq, CAST(CASE WHEN typeof(hit_payload) IN ('blob', 'text') THEN hit_payload END AS BLOB) AS hit_payload FROM ( WITH page AS MATERIALIZED ( SELECT seq FROM transcript WHERE session = @session AND seq >= @low AND seq <= @high AND seq > @cursor ORDER BY seq ASC LIMIT @page_rows ), hits AS ( SELECT seq, payload FROM transcript WHERE seq IN page AND instr(lower(payload), @probe) > 0 ) SELECT (SELECT COALESCE(MAX(seq), -1) FROM page) AS page_last, hits.seq AS hit_seq, hits.payload AS hit_payload FROM (SELECT 1) LEFT JOIN hits ON 1 ) ORDER BY hit_seq ASC",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(low),
      sqlight.int(high),
      sqlight.int(cursor),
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
  high high: Int,
  cursor cursor: Int,
  page_rows page_rows: Int,
  probe probe: String,
) -> Result(List(SearchWindowRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(page_last AS INTEGER) AS last, CAST(hit_seq AS INTEGER) AS hit_seq, CAST(CASE WHEN typeof(hit_payload) IN ('blob', 'text') THEN hit_payload END AS BLOB) AS hit_payload FROM ( WITH page AS MATERIALIZED ( SELECT seq FROM transcript WHERE session = @session AND seq >= @low AND seq <= @high AND seq < @cursor ORDER BY seq DESC LIMIT @page_rows ), hits AS ( SELECT seq, payload FROM transcript WHERE seq IN page AND instr(lower(payload), @probe) > 0 ) SELECT (SELECT COALESCE(MIN(seq), -1) FROM page) AS page_last, hits.seq AS hit_seq, hits.payload AS hit_payload FROM (SELECT 1) LEFT JOIN hits ON 1 ) ORDER BY hit_seq DESC",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(low),
      sqlight.int(high),
      sqlight.int(cursor),
      sqlight.int(page_rows),
      sqlight.text(probe),
    ],
    expecting: search_window_row_decoder(),
  )
}
