import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/sessions/session_rows/sql/agent_snapshots.sql
pub type AgentSnapshotRow {
  AgentSnapshotRow(
    id: String,
    name: String,
    cwd: String,
    role: Option(String),
    started_by: Option(String),
    pinned: Int,
    prompt_tokens: Option(Int),
    persona_metadata: Option(String),
    has_legacy_compaction: Int,
    parent: Option(String),
    parent_name: Option(String),
    depth: Option(Int),
    closed: Int,
  )
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/sessions/session_rows/sql/counts_by_cwd.sql
pub type CwdCountRow {
  CwdCountRow(cwd: String, count: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/sessions/session_rows/sql/in_origins.sql
pub type OriginSessionRow {
  OriginSessionRow(id: String, origin: String)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/sessions/session_rows/sql/all_summaries.sql
///   src/albedo/records/storage/sessions/session_rows/sql/find.sql
///   src/albedo/records/storage/sessions/session_rows/sql/summaries.sql
pub type SessionSummaryRow {
  SessionSummaryRow(
    id: String,
    given: String,
    family: Option(String),
    title: String,
    cwd: String,
    workspace: String,
  )
}

fn agent_snapshot_row_decoder() -> decode.Decoder(AgentSnapshotRow) {
  use id <- decode.field(0, decode.string)
  use name <- decode.field(1, decode.string)
  use cwd <- decode.field(2, decode.string)
  use role <- decode.field(3, decode.optional(decode.string))
  use started_by <- decode.field(4, decode.optional(decode.string))
  use pinned <- decode.field(5, decode.int)
  use prompt_tokens <- decode.field(6, decode.optional(decode.int))
  use persona_metadata <- decode.field(7, decode.optional(decode.string))
  use has_legacy_compaction <- decode.field(8, decode.int)
  use parent <- decode.field(9, decode.optional(decode.string))
  use parent_name <- decode.field(10, decode.optional(decode.string))
  use depth <- decode.field(11, decode.optional(decode.int))
  use closed <- decode.field(12, decode.int)
  decode.success(AgentSnapshotRow(
    id:,
    name:,
    cwd:,
    role:,
    started_by:,
    pinned:,
    prompt_tokens:,
    persona_metadata:,
    has_legacy_compaction:,
    parent:,
    parent_name:,
    depth:,
    closed:,
  ))
}

fn cwd_count_row_decoder() -> decode.Decoder(CwdCountRow) {
  use cwd <- decode.field(0, decode.string)
  use count <- decode.field(1, decode.int)
  decode.success(CwdCountRow(cwd:, count:))
}

fn origin_session_row_decoder() -> decode.Decoder(OriginSessionRow) {
  use id <- decode.field(0, decode.string)
  use origin <- decode.field(1, decode.string)
  decode.success(OriginSessionRow(id:, origin:))
}

fn session_summary_row_decoder() -> decode.Decoder(SessionSummaryRow) {
  use id <- decode.field(0, decode.string)
  use given <- decode.field(1, decode.string)
  use family <- decode.field(2, decode.optional(decode.string))
  use title <- decode.field(3, decode.string)
  use cwd <- decode.field(4, decode.string)
  use workspace <- decode.field(5, decode.string)
  decode.success(SessionSummaryRow(
    id:,
    given:,
    family:,
    title:,
    cwd:,
    workspace:,
  ))
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/acp_marker.sql
pub type AcpMarkerRow {
  AcpMarkerRow(acp: Int, acp_overlay_identities: String)
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/acp_marker.sql
pub fn acp_marker(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(AcpMarkerRow), String) {
  albedo_sqlite.rows(
    "SELECT acp AS acp, acp_overlay_identities AS acp_overlay_identities FROM sessions WHERE id = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use acp <- decode.field(0, decode.int)
      use acp_overlay_identities <- decode.field(1, decode.string)
      decode.success(AcpMarkerRow(acp:, acp_overlay_identities:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/agent_snapshots.sql
pub fn agent_snapshots(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(AgentSnapshotRow), String) {
  albedo_sqlite.rows(
    "SELECT s.id AS id, COALESCE(f.name, NULLIF(s.name, ''), s.title) AS name, COALESCE(s.desired_workspace, s.cwd) AS cwd, NULLIF(s.role, '') AS role, s.started_by AS started_by, s.pinned AS pinned, s.usage_prompt_tokens AS prompt_tokens, s.persona_metadata AS persona_metadata, CAST(CASE WHEN json_valid(s.persona_metadata) AND json_type(s.persona_metadata, '$.id') = 'text' AND json_valid(s.persona_snapshot) AND json_type(s.persona_snapshot, '$.compaction') = 'object' THEN 1 ELSE 0 END AS INTEGER) AS has_legacy_compaction, f.parent AS parent, COALESCE(pf.name, NULLIF(p.name, ''), p.title) AS parent_name, f.depth AS depth, CAST(CASE WHEN f.session IS NOT NULL THEN f.closed_at IS NOT NULL ELSE s.peer_closed_at IS NOT NULL END AS INTEGER) AS closed FROM sessions s LEFT JOIN session_family f ON f.session = s.id LEFT JOIN sessions p ON p.id = f.parent LEFT JOIN session_family pf ON pf.session = p.id WHERE s.id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(ids)],
    expecting: agent_snapshot_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/all_summaries.sql
pub fn all_summaries(
  db db: sqlight.Connection,
) -> Result(List(SessionSummaryRow), String) {
  albedo_sqlite.rows(
    "SELECT s.id AS id, COALESCE(s.name, '') AS given, f.name AS family, s.title, s.cwd, COALESCE(s.desired_workspace, s.cwd) AS workspace FROM sessions s LEFT JOIN session_family f ON f.session = s.id",
    on: db,
    with: [],
    expecting: session_summary_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/availability.sql
pub fn availability(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(deletion_id IS NULL AS INTEGER) AS available FROM sessions WHERE id = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/context_use.sql
pub type ContextUseRow {
  ContextUseRow(pinned: Option(Int), usage_prompt_tokens: Option(Int))
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/context_use.sql
pub fn context_use(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ContextUseRow), String) {
  albedo_sqlite.rows(
    "SELECT pinned AS pinned, usage_prompt_tokens FROM sessions WHERE id = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use pinned <- decode.field(0, decode.optional(decode.int))
      use usage_prompt_tokens <- decode.field(1, decode.optional(decode.int))
      decode.success(ContextUseRow(pinned:, usage_prompt_tokens:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/counts_by_cwd.sql
pub fn counts_by_cwd(
  db db: sqlight.Connection,
  workspaces workspaces: String,
) -> Result(List(CwdCountRow), String) {
  albedo_sqlite.rows(
    "SELECT cwd AS cwd, CAST(COUNT(*) AS INTEGER) AS count FROM sessions WHERE stage <> 'importing' AND cwd IN (SELECT value FROM json_each(CAST(@workspaces AS TEXT))) GROUP BY cwd",
    on: db,
    with: [sqlight.text(workspaces)],
    expecting: cwd_count_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/exists.sql
pub fn exists(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS present FROM sessions WHERE id = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/find.sql
pub fn find(
  db db: sqlight.Connection,
  key key: String,
) -> Result(List(SessionSummaryRow), String) {
  albedo_sqlite.rows(
    "SELECT s.id AS id, COALESCE(s.name, '') AS given, f.name AS family, s.title, s.cwd, COALESCE(s.desired_workspace, s.cwd) AS workspace FROM sessions s LEFT JOIN session_family f ON f.session = s.id WHERE s.id = @key OR f.name = @key OR s.name = @key OR s.title = @key ORDER BY s.id = @key DESC, s.activity_seq DESC, s.rowid DESC LIMIT 1",
    on: db,
    with: [sqlight.text(key)],
    expecting: session_summary_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/importing.sql
pub fn importing(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM sessions WHERE stage = 'importing' AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(ids)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/in_origins.sql
pub fn in_origins(
  db db: sqlight.Connection,
  origins origins: String,
) -> Result(List(OriginSessionRow), String) {
  albedo_sqlite.rows(
    "WITH places AS MATERIALIZED ( SELECT d.cwd AS cwd, COALESCE( (SELECT w.origin FROM worktrees w WHERE d.cwd = w.workspace OR d.cwd = w.path OR instr(d.cwd, w.path || '/') = 1 LIMIT 1), d.cwd ) AS origin FROM (SELECT DISTINCT cwd FROM sessions WHERE stage <> 'importing') d ) SELECT s.id AS id, p.origin AS origin FROM sessions s JOIN places p ON p.cwd = s.cwd WHERE s.stage <> 'importing' AND p.origin IN (SELECT value FROM json_each(CAST(@origins AS TEXT))) ORDER BY s.activity_seq DESC, s.rowid DESC",
    on: db,
    with: [sqlight.text(origins)],
    expecting: origin_session_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/names.sql
pub type NamesRow {
  NamesRow(id: String, given: String, family: Option(String), title: String)
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/names.sql
pub fn names(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(NamesRow), String) {
  albedo_sqlite.rows(
    "SELECT s.id AS id, COALESCE(s.name, '') AS given, f.name AS family, s.title FROM sessions s LEFT JOIN session_family f ON f.session = s.id WHERE s.id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(ids)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use given <- decode.field(1, decode.string)
      use family <- decode.field(2, decode.optional(decode.string))
      use title <- decode.field(3, decode.string)
      decode.success(NamesRow(id:, given:, family:, title:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/occupied.sql
pub fn occupied(
  db db: sqlight.Connection,
  workspace workspace: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM sessions WHERE cwd = @workspace OR desired_workspace = @workspace LIMIT 1",
    on: db,
    with: [sqlight.text(workspace)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/standing.sql
pub type StandingRow {
  StandingRow(importing: Int, moved: Int)
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/standing.sql
pub fn standing(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(StandingRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(stage = 'importing' AS INTEGER) AS importing, CAST(moved IS NOT NULL AS INTEGER) AS moved FROM sessions WHERE id = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use importing <- decode.field(0, decode.int)
      use moved <- decode.field(1, decode.int)
      decode.success(StandingRow(importing:, moved:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/session_rows/sql/summaries.sql
pub fn summaries(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(SessionSummaryRow), String) {
  albedo_sqlite.rows(
    "SELECT s.id AS id, COALESCE(s.name, '') AS given, f.name AS family, s.title, s.cwd, COALESCE(s.desired_workspace, s.cwd) AS workspace FROM sessions s LEFT JOIN session_family f ON f.session = s.id WHERE s.id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(ids)],
    expecting: session_summary_row_decoder(),
  )
}
