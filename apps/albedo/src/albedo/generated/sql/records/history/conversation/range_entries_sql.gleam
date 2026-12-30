import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/history/conversation/range_entries/sql/after.sql
///   src/albedo/records/history/conversation/range_entries/sql/before.sql
pub type RangeEntryRow {
  RangeEntryRow(
    seq: Int,
    payload: BitArray,
    timestamp: Option(Int),
    provider: Option(String),
    thought_ms: Option(Int),
    phase: Option(String),
    stamped: Int,
    turn_id: Option(String),
    input_id: Option(String),
    display: Option(BitArray),
    row_kind: Option(String),
    speaker_metadata: Option(String),
  )
}

fn range_entry_row_decoder() -> decode.Decoder(RangeEntryRow) {
  use seq <- decode.field(0, decode.int)
  use payload <- decode.field(1, decode.bit_array)
  use timestamp <- decode.field(2, decode.optional(decode.int))
  use provider <- decode.field(3, decode.optional(decode.string))
  use thought_ms <- decode.field(4, decode.optional(decode.int))
  use phase <- decode.field(5, decode.optional(decode.string))
  use stamped <- decode.field(6, decode.int)
  use turn_id <- decode.field(7, decode.optional(decode.string))
  use input_id <- decode.field(8, decode.optional(decode.string))
  use display <- decode.field(9, decode.optional(decode.bit_array))
  use row_kind <- decode.field(10, decode.optional(decode.string))
  use speaker_metadata <- decode.field(11, decode.optional(decode.string))
  decode.success(RangeEntryRow(
    seq:,
    payload:,
    timestamp:,
    provider:,
    thought_ms:,
    phase:,
    stamped:,
    turn_id:,
    input_id:,
    display:,
    row_kind:,
    speaker_metadata:,
  ))
}

/// Generated from src/albedo/records/history/conversation/range_entries/sql/after.sql
pub fn after(
  db db: sqlight.Connection,
  session session: String,
  upper upper: Int,
  boundary boundary: Int,
  page_size page_size: Int,
) -> Result(List(RangeEntryRow), String) {
  albedo_sqlite.rows(
    "SELECT t.seq,CAST(t.body AS BLOB) AS payload,t.timestamp,t.provider,t.thought_ms,t.phase,t.stamped,t.turn_id, s.operation_id AS input_id, s.payload AS display, row_kind, CASE WHEN EXISTS(SELECT 1 FROM session_personas p WHERE p.session=t.session) THEN (SELECT p.metadata FROM session_personas p WHERE p.session=t.session AND p.seq<=t.seq ORDER BY p.seq DESC LIMIT 1) ELSE (SELECT persona_metadata FROM sessions WHERE id=t.session) END AS speaker_metadata FROM transcript_contents t LEFT JOIN submission_events s ON s.rowid=(SELECT e.rowid FROM submission_events e WHERE e.session=t.session AND e.seq=t.seq LIMIT 1) WHERE t.session=@session AND t.seq<=@upper AND t.seq>@boundary ORDER BY t.seq ASC LIMIT @page_size",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(upper),
      sqlight.int(boundary),
      sqlight.int(page_size),
    ],
    expecting: range_entry_row_decoder(),
  )
}

/// Generated from src/albedo/records/history/conversation/range_entries/sql/before.sql
pub fn before(
  db db: sqlight.Connection,
  session session: String,
  upper upper: Int,
  boundary boundary: Int,
  page_size page_size: Int,
) -> Result(List(RangeEntryRow), String) {
  albedo_sqlite.rows(
    "SELECT t.seq,CAST(t.body AS BLOB) AS payload,t.timestamp,t.provider,t.thought_ms,t.phase,t.stamped,t.turn_id, s.operation_id AS input_id, s.payload AS display, row_kind, CASE WHEN EXISTS(SELECT 1 FROM session_personas p WHERE p.session=t.session) THEN (SELECT p.metadata FROM session_personas p WHERE p.session=t.session AND p.seq<=t.seq ORDER BY p.seq DESC LIMIT 1) ELSE (SELECT persona_metadata FROM sessions WHERE id=t.session) END AS speaker_metadata FROM transcript_contents t LEFT JOIN submission_events s ON s.rowid=(SELECT e.rowid FROM submission_events e WHERE e.session=t.session AND e.seq=t.seq LIMIT 1) WHERE t.session=@session AND t.seq<=@upper AND t.seq<@boundary ORDER BY t.seq DESC LIMIT @page_size",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(upper),
      sqlight.int(boundary),
      sqlight.int(page_size),
    ],
    expecting: range_entry_row_decoder(),
  )
}
