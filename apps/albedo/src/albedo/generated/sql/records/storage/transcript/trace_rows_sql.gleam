import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/transcript/trace_rows/sql/boundary.sql
pub type BoundaryRow {
  BoundaryRow(upper: Int, request_upper: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/transcript/trace_rows/sql/rows.sql
pub type HistoryRow {
  HistoryRow(
    seq: Int,
    payload: BitArray,
    timestamp: Option(Int),
    thought_ms: Option(Int),
    phase: Option(String),
    row_kind: Option(String),
    tool_title: Option(String),
    tool_failed: Int,
    turn_id: Option(String),
    produced_by: Option(Int),
    first_sent_by: Option(Int),
    input_id: Option(String),
    display: Option(BitArray),
  )
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/transcript/trace_rows/sql/requests.sql
pub type RequestRow {
  RequestRow(
    id: Int,
    seq: Option(Int),
    kind: String,
    profile: String,
    provider: String,
    model: String,
    effort: Option(String),
    started_ms: Int,
    finished_ms: Int,
    outcome: String,
    status: Option(Int),
    input_tokens: Option(Int),
    cached_input_tokens: Option(Int),
    cache_creation_tokens: Option(Int),
    output_tokens: Option(Int),
    reasoning_tokens: Option(Int),
    total_tokens: Option(Int),
  )
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/transcript/trace_rows/sql/sizes.sql
pub type SizeRow {
  SizeRow(seq: Int, bytes: Int)
}

fn boundary_row_decoder() -> decode.Decoder(BoundaryRow) {
  use upper <- decode.field(0, decode.int)
  use request_upper <- decode.field(1, decode.int)
  decode.success(BoundaryRow(upper:, request_upper:))
}

fn history_row_decoder() -> decode.Decoder(HistoryRow) {
  use seq <- decode.field(0, decode.int)
  use payload <- decode.field(1, decode.bit_array)
  use timestamp <- decode.field(2, decode.optional(decode.int))
  use thought_ms <- decode.field(3, decode.optional(decode.int))
  use phase <- decode.field(4, decode.optional(decode.string))
  use row_kind <- decode.field(5, decode.optional(decode.string))
  use tool_title <- decode.field(6, decode.optional(decode.string))
  use tool_failed <- decode.field(7, decode.int)
  use turn_id <- decode.field(8, decode.optional(decode.string))
  use produced_by <- decode.field(9, decode.optional(decode.int))
  use first_sent_by <- decode.field(10, decode.optional(decode.int))
  use input_id <- decode.field(11, decode.optional(decode.string))
  use display <- decode.field(12, decode.optional(decode.bit_array))
  decode.success(HistoryRow(
    seq:,
    payload:,
    timestamp:,
    thought_ms:,
    phase:,
    row_kind:,
    tool_title:,
    tool_failed:,
    turn_id:,
    produced_by:,
    first_sent_by:,
    input_id:,
    display:,
  ))
}

fn request_row_decoder() -> decode.Decoder(RequestRow) {
  use id <- decode.field(0, decode.int)
  use seq <- decode.field(1, decode.optional(decode.int))
  use kind <- decode.field(2, decode.string)
  use profile <- decode.field(3, decode.string)
  use provider <- decode.field(4, decode.string)
  use model <- decode.field(5, decode.string)
  use effort <- decode.field(6, decode.optional(decode.string))
  use started_ms <- decode.field(7, decode.int)
  use finished_ms <- decode.field(8, decode.int)
  use outcome <- decode.field(9, decode.string)
  use status <- decode.field(10, decode.optional(decode.int))
  use input_tokens <- decode.field(11, decode.optional(decode.int))
  use cached_input_tokens <- decode.field(12, decode.optional(decode.int))
  use cache_creation_tokens <- decode.field(13, decode.optional(decode.int))
  use output_tokens <- decode.field(14, decode.optional(decode.int))
  use reasoning_tokens <- decode.field(15, decode.optional(decode.int))
  use total_tokens <- decode.field(16, decode.optional(decode.int))
  decode.success(RequestRow(
    id:,
    seq:,
    kind:,
    profile:,
    provider:,
    model:,
    effort:,
    started_ms:,
    finished_ms:,
    outcome:,
    status:,
    input_tokens:,
    cached_input_tokens:,
    cache_creation_tokens:,
    output_tokens:,
    reasoning_tokens:,
    total_tokens:,
  ))
}

fn size_row_decoder() -> decode.Decoder(SizeRow) {
  use seq <- decode.field(0, decode.int)
  use bytes <- decode.field(1, decode.int)
  decode.success(SizeRow(seq:, bytes:))
}

/// Generated from src/albedo/records/storage/transcript/trace_rows/sql/boundary.sql
pub fn boundary(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(BoundaryRow), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE((SELECT MAX(seq) FROM transcript WHERE session=@session),0) AS upper, COALESCE((SELECT MAX(id) FROM provider_requests WHERE session=@session),0) AS request_upper",
    on: db,
    with: [sqlight.text(session)],
    expecting: boundary_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/transcript/trace_rows/sql/newest_user.sql
pub fn newest_user(
  db db: sqlight.Connection,
  session session: String,
  upper upper: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT seq FROM transcript WHERE session=@session AND seq<=@upper AND row_class='user' ORDER BY seq DESC LIMIT 1",
    on: db,
    with: [sqlight.text(session), sqlight.int(upper)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/trace_rows/sql/requests.sql
pub fn requests(
  db db: sqlight.Connection,
  upper upper: Int,
  session session: String,
  after after: Int,
  request_upper request_upper: Int,
  first first: Int,
  limit limit: Int,
) -> Result(List(RequestRow), String) {
  albedo_sqlite.rows(
    "SELECT id,CAST(CASE WHEN seq<=@upper THEN seq END AS INTEGER) AS seq,kind,profile,provider,model,effort, started_ms,finished_ms AS finished_ms,outcome,status,input_tokens,cached_input_tokens,cache_creation_tokens, output_tokens,reasoning_tokens,total_tokens FROM provider_requests WHERE session=@session AND id>@after AND id<=@request_upper AND ((seq>=@first AND seq<=@upper) OR ((seq IS NULL OR seq>@upper) AND id>(SELECT COALESCE(MAX(id),0) FROM provider_requests WHERE session=@session AND seq IS NOT NULL AND seq<@first AND id<=@request_upper))) ORDER BY id LIMIT @limit",
    on: db,
    with: [
      sqlight.int(upper),
      sqlight.text(session),
      sqlight.int(after),
      sqlight.int(request_upper),
      sqlight.int(first),
      sqlight.int(limit),
    ],
    expecting: request_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/transcript/trace_rows/sql/rows.sql
pub fn rows(
  db db: sqlight.Connection,
  session session: String,
  after after: Int,
  upper upper: Int,
) -> Result(List(HistoryRow), String) {
  albedo_sqlite.rows(
    "SELECT t.seq,CAST(t.body AS BLOB) AS payload,t.timestamp,t.thought_ms,t.phase,t.row_kind,t.tool_title, COALESCE(t.tool_failed,0) AS tool_failed,t.turn_id,t.produced_by,t.first_sent_by, (SELECT e.operation_id FROM submission_events e WHERE e.session=t.session AND e.seq=t.seq LIMIT 1) AS input_id, CAST((SELECT e.payload FROM submission_events e WHERE e.session=t.session AND e.seq=t.seq LIMIT 1) AS BLOB) AS display FROM transcript_contents t WHERE t.session=@session AND t.seq>@after AND t.seq<=@upper ORDER BY t.seq",
    on: db,
    with: [sqlight.text(session), sqlight.int(after), sqlight.int(upper)],
    expecting: history_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/transcript/trace_rows/sql/sizes.sql
pub fn sizes(
  db db: sqlight.Connection,
  session session: String,
  after after: Int,
  upper upper: Int,
  limit limit: Int,
) -> Result(List(SizeRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,CAST(COALESCE(raw_bytes,length(payload)) AS INTEGER) AS bytes FROM transcript WHERE session=@session AND seq>@after AND seq<=@upper ORDER BY seq LIMIT @limit",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(after),
      sqlight.int(upper),
      sqlight.int(limit),
    ],
    expecting: size_row_decoder(),
  )
}
