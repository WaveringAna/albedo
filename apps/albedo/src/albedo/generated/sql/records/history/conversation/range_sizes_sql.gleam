import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/history/conversation/range_sizes/sql/after.sql
///   src/albedo/records/history/conversation/range_sizes/sql/before.sql
pub type RangeSizeRow {
  RangeSizeRow(seq: Int, bytes: Int)
}

fn range_size_row_decoder() -> decode.Decoder(RangeSizeRow) {
  use seq <- decode.field(0, decode.int)
  use bytes <- decode.field(1, decode.int)
  decode.success(RangeSizeRow(seq:, bytes:))
}

/// Generated from src/albedo/records/history/conversation/range_sizes/sql/after.sql
pub fn after(
  db db: sqlight.Connection,
  session session: String,
  upper upper: Int,
  boundary boundary: Int,
  page_size page_size: Int,
) -> Result(List(RangeSizeRow), String) {
  albedo_sqlite.rows(
    "SELECT seq, CAST(COALESCE(raw_bytes,length(payload))+COALESCE((SELECT length(payload) FROM submission_events WHERE session=transcript.session AND seq=transcript.seq LIMIT 1),0) AS INTEGER) AS bytes FROM transcript WHERE session=@session AND seq<=@upper AND seq>@boundary ORDER BY seq ASC LIMIT @page_size",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(upper),
      sqlight.int(boundary),
      sqlight.int(page_size),
    ],
    expecting: range_size_row_decoder(),
  )
}

/// Generated from src/albedo/records/history/conversation/range_sizes/sql/before.sql
pub fn before(
  db db: sqlight.Connection,
  session session: String,
  upper upper: Int,
  boundary boundary: Int,
  page_size page_size: Int,
) -> Result(List(RangeSizeRow), String) {
  albedo_sqlite.rows(
    "SELECT seq, CAST(COALESCE(raw_bytes,length(payload))+COALESCE((SELECT length(payload) FROM submission_events WHERE session=transcript.session AND seq=transcript.seq LIMIT 1),0) AS INTEGER) AS bytes FROM transcript WHERE session=@session AND seq<=@upper AND seq<@boundary ORDER BY seq DESC LIMIT @page_size",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(upper),
      sqlight.int(boundary),
      sqlight.int(page_size),
    ],
    expecting: range_size_row_decoder(),
  )
}
