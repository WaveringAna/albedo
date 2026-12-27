import albedo_sqlite
import albedo_sqlite/template
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/sessions/session_rows/info/sql/info.sql
///   src/albedo/records/storage/sessions/session_rows/info/sql/list_sessions.sql
///   src/albedo/records/storage/sessions/session_rows/info/sql/listing.sql
pub type InfoRow {
  InfoRow(
    id: String,
    title: String,
    cwd: String,
    provider: String,
    model: String,
    protocol: String,
    stage: String,
    last_assistant_at: Option(Int),
    effort: Option(String),
    tier: Option(String),
    fast: Int,
    cyber_access: Option(String),
    persona_metadata: Option(String),
    has_legacy_compaction: Int,
    family_name: String,
  )
}

fn info_row_decoder() -> decode.Decoder(InfoRow) {
  use id <- decode.field(0, decode.string)
  use title <- decode.field(1, decode.string)
  use cwd <- decode.field(2, decode.string)
  use provider <- decode.field(3, decode.string)
  use model <- decode.field(4, decode.string)
  use protocol <- decode.field(5, decode.string)
  use stage <- decode.field(6, decode.string)
  use last_assistant_at <- decode.field(7, decode.optional(decode.int))
  use effort <- decode.field(8, decode.optional(decode.string))
  use tier <- decode.field(9, decode.optional(decode.string))
  use fast <- decode.field(10, decode.int)
  use cyber_access <- decode.field(11, decode.optional(decode.string))
  use persona_metadata <- decode.field(12, decode.optional(decode.string))
  use has_legacy_compaction <- decode.field(13, decode.int)
  use family_name <- decode.field(14, decode.string)
  decode.success(InfoRow(
    id:,
    title:,
    cwd:,
    provider:,
    model:,
    protocol:,
    stage:,
    last_assistant_at:,
    effort:,
    tier:,
    fast:,
    cyber_access:,
    persona_metadata:,
    has_legacy_compaction:,
    family_name:,
  ))
}

/// Generated from src/albedo/records/storage/sessions/session_rows/info/sql/info.sql
pub fn info(
  db db: sqlight.Connection,
  id id: String,
  importing importing: String,
) -> Result(List(InfoRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, COALESCE(NULLIF(name, ''), NULLIF(title, ''), 'new session') AS title, cwd, COALESCE(provider, '') AS provider, model, protocol, stage, last_assistant_at, effort, tier, fast, cyber_access, persona_metadata, CAST(CASE WHEN json_valid(persona_metadata) AND json_type(persona_metadata, '$.id') = 'text' AND json_valid(persona_snapshot) AND json_type(persona_snapshot, '$.compaction') = 'object' THEN 1 ELSE 0 END AS INTEGER) AS has_legacy_compaction, '' AS family_name FROM sessions WHERE id = @id AND stage != @importing",
    on: db,
    with: [sqlight.text(id), sqlight.text(importing)],
    expecting: info_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/info/sql/list_sessions.sql
pub fn list_sessions(
  db db: sqlight.Connection,
  importing importing: String,
) -> Result(List(InfoRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, COALESCE(NULLIF(name, ''), NULLIF(title, ''), 'new session') AS title, cwd, COALESCE(provider, '') AS provider, model, protocol, stage, last_assistant_at, effort, tier, fast, cyber_access, persona_metadata, CAST(CASE WHEN json_valid(persona_metadata) AND json_type(persona_metadata, '$.id') = 'text' AND json_valid(persona_snapshot) AND json_type(persona_snapshot, '$.compaction') = 'object' THEN 1 ELSE 0 END AS INTEGER) AS has_legacy_compaction, '' AS family_name FROM sessions WHERE stage!=@importing ORDER BY activity_seq DESC,rowid DESC",
    on: db,
    with: [sqlight.text(importing)],
    expecting: info_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/info/sql/listing.sql
pub fn listing(
  db db: sqlight.Connection,
  predicates predicates: List(template.Predicate),
  importing importing: String,
  workspace workspace: String,
) -> Result(List(InfoRow), String) {
  albedo_sqlite.rows(
    template.predicates(
      "SELECT id AS id, COALESCE(NULLIF(name, ''), NULLIF(title, ''), 'new session') AS title, cwd, COALESCE(provider, '') AS provider, model, protocol, stage, last_assistant_at, effort, tier, fast, cyber_access, persona_metadata, CAST(CASE WHEN json_valid(persona_metadata) AND json_type(persona_metadata, '$.id') = 'text' AND json_valid(persona_snapshot) AND json_type(persona_snapshot, '$.compaction') = 'object' THEN 1 ELSE 0 END AS INTEGER) AS has_legacy_compaction, COALESCE((SELECT name FROM session_family WHERE session = sessions.id), '') AS family_name FROM sessions WHERE 1",
      " AND stage != @importing AND (@workspace = '' OR cwd = @workspace) ORDER BY activity_seq DESC, rowid DESC",
      predicates,
    ),
    on: db,
    with: template.bindings(predicates, then: [
      sqlight.text(importing),
      sqlight.text(workspace),
    ]),
    expecting: info_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/info/sql/open_only.sql
pub const open_only =
  "AND COALESCE((SELECT closed_at IS NULL FROM session_family WHERE session = sessions.id), peer_closed_at IS NULL)"

/// Generated from src/albedo/records/storage/sessions/session_rows/info/sql/roots_only.sql
pub const roots_only =
  "AND NOT EXISTS (SELECT 1 FROM session_family WHERE session = sessions.id)"
