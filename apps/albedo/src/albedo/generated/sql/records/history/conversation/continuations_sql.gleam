import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/history/conversation/continuations/sql/continuation_by_operation.sql
///   src/albedo/records/history/conversation/continuations/sql/continuation_page.sql
pub type ContinuationRow {
  ContinuationRow(
    operation_id: String,
    seq: Int,
    payload: BitArray,
    timestamp: Option(Int),
    turn_id: Option(String),
    marker_order: Int,
  )
}

fn continuation_row_decoder() -> decode.Decoder(ContinuationRow) {
  use operation_id <- decode.field(0, decode.string)
  use seq <- decode.field(1, decode.int)
  use payload <- decode.field(2, decode.bit_array)
  use timestamp <- decode.field(3, decode.optional(decode.int))
  use turn_id <- decode.field(4, decode.optional(decode.string))
  use marker_order <- decode.field(5, decode.int)
  decode.success(ContinuationRow(
    operation_id:,
    seq:,
    payload:,
    timestamp:,
    turn_id:,
    marker_order:,
  ))
}

/// Generated from src/albedo/records/history/conversation/continuations/sql/continuation_by_operation.sql
pub fn continuation_by_operation(
  db db: sqlight.Connection,
  session session: String,
  operation operation: String,
) -> Result(List(ContinuationRow), String) {
  albedo_sqlite.rows(
    "SELECT operation_id, seq,payload,timestamp,turn_id,CAST(rowid AS INTEGER) AS marker_order FROM continuation_markers WHERE session=@session AND operation_id=@operation",
    on: db,
    with: [sqlight.text(session), sqlight.text(operation)],
    expecting: continuation_row_decoder(),
  )
}

/// Generated from src/albedo/records/history/conversation/continuations/sql/continuation_page.sql
pub fn continuation_page(
  db db: sqlight.Connection,
  session session: String,
  lower lower: Int,
  upper upper: Int,
  marker_after marker_after: Int,
  marker_upper marker_upper: Int,
  page_size page_size: Int,
) -> Result(List(ContinuationRow), String) {
  albedo_sqlite.rows(
    "SELECT operation_id, seq,payload,timestamp,turn_id,CAST(rowid AS INTEGER) AS marker_order FROM continuation_markers WHERE session=@session AND seq>=@lower AND seq<=@upper AND rowid>CAST(@marker_after AS INTEGER) AND rowid<=CAST(@marker_upper AS INTEGER) ORDER BY rowid LIMIT @page_size",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(lower),
      sqlight.int(upper),
      sqlight.int(marker_after),
      sqlight.int(marker_upper),
      sqlight.int(page_size),
    ],
    expecting: continuation_row_decoder(),
  )
}
