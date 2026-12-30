import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/sessions/session_bytes/sql/packed_prompt_sizes.sql
///   src/albedo/records/storage/sessions/session_bytes/sql/prompt_sizes.sql
///   src/albedo/records/storage/sessions/session_bytes/sql/shared_body_sizes.sql
///   src/albedo/records/storage/sessions/session_bytes/sql/trace_sizes.sql
///   src/albedo/records/storage/sessions/session_bytes/sql/transcript_sizes.sql
pub type SessionSizeRow {
  SessionSizeRow(session: Option(String), bytes: Int)
}

fn session_size_row_decoder() -> decode.Decoder(SessionSizeRow) {
  use session <- decode.field(0, decode.optional(decode.string))
  use bytes <- decode.field(1, decode.int)
  decode.success(SessionSizeRow(session:, bytes:))
}

/// Generated from src/albedo/records/storage/sessions/session_bytes/sql/packed_prompt_sizes.sql
pub fn packed_prompt_sizes(
  db db: sqlight.Connection,
) -> Result(List(SessionSizeRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session, COALESCE(SUM(octet_length(context) + COALESCE(octet_length(context_packed), 0)), 0) AS bytes FROM session_prompts WHERE kind = 'pinned' GROUP BY session",
    on: db,
    with: [],
    expecting: session_size_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_bytes/sql/prompt_sizes.sql
pub fn prompt_sizes(
  db db: sqlight.Connection,
) -> Result(List(SessionSizeRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session, COALESCE(SUM(octet_length(context)), 0) AS bytes FROM session_prompts WHERE kind = 'pinned' GROUP BY session",
    on: db,
    with: [],
    expecting: session_size_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_bytes/sql/session_identities.sql
pub fn session_identities(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM sessions ORDER BY id",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_bytes/sql/shared_body_sizes.sql
pub fn shared_body_sizes(
  db db: sqlight.Connection,
) -> Result(List(SessionSizeRow), String) {
  albedo_sqlite.rows(
    "SELECT t.session AS session, COALESCE(SUM(octet_length(b.payload)),0) AS bytes FROM transcript_bodies b JOIN transcript t ON t.seq=( SELECT MIN(seq) FROM transcript WHERE payload_id=b.id ) GROUP BY t.session",
    on: db,
    with: [],
    expecting: session_size_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_bytes/sql/trace_sizes.sql
pub fn trace_sizes(
  db db: sqlight.Connection,
) -> Result(List(SessionSizeRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session, COALESCE(SUM(octet_length(payload)), 0) AS bytes FROM transcript_traces GROUP BY session",
    on: db,
    with: [],
    expecting: session_size_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_bytes/sql/transcript_sizes.sql
pub fn transcript_sizes(
  db db: sqlight.Connection,
) -> Result(List(SessionSizeRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session, COALESCE(SUM(octet_length(payload)), 0) AS bytes FROM transcript GROUP BY session",
    on: db,
    with: [],
    expecting: session_size_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_bytes/sql/visible_sessions.sql
pub type VisibleSessionsRow {
  VisibleSessionsRow(
    id: String,
    title: String,
    workspace: String,
    created_at: Option(Int),
    activity_at: Option(Int),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_bytes/sql/visible_sessions.sql
pub fn visible_sessions(
  db db: sqlight.Connection,
) -> Result(List(VisibleSessionsRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, COALESCE(NULLIF(name,''),title) AS title, cwd AS workspace, created_at, activity_at FROM sessions ORDER BY id",
    on: db,
    with: [],
    expecting: {
      use id <- decode.field(0, decode.string)
      use title <- decode.field(1, decode.string)
      use workspace <- decode.field(2, decode.string)
      use created_at <- decode.field(3, decode.optional(decode.int))
      use activity_at <- decode.field(4, decode.optional(decode.int))
      decode.success(VisibleSessionsRow(
        id:,
        title:,
        workspace:,
        created_at:,
        activity_at:,
      ))
    },
  )
}
