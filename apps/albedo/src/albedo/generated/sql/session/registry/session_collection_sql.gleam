import albedo_sqlite
import albedo_sqlite/template
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/session/registry/session_collection/sql/filtered_frequent.sql
///   src/albedo/session/registry/session_collection/sql/filtered_recent.sql
pub type CollectionPageRow {
  CollectionPageRow(id: String, opens: Int, activity: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/session/registry/session_collection/sql/page_blocking.sql
pub type PageBlockingRow {
  PageBlockingRow(session: String, blocking_reason: Option(String))
}

/// Shared return type for queries in this directory:
///   src/albedo/session/registry/session_collection/sql/page_parent_requests.sql
pub type PageParentRequestRow {
  PageParentRequestRow(session: String, id: String, preview: String)
}

/// Shared return type for queries in this directory:
///   src/albedo/session/registry/session_collection/sql/page_pending_moves.sql
pub type PagePendingMoveRow {
  PagePendingMoveRow(session: String, id: String, target: String)
}

/// Shared return type for queries in this directory:
///   src/albedo/session/registry/session_collection/sql/page_roots.sql
pub type PageRootRow {
  PageRootRow(session: String, root_id: String, family_revision: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/session/registry/session_collection/sql/page_selection.sql
pub type PageSelectionRow {
  PageSelectionRow(
    session: String,
    kind: String,
    candidate: String,
    enabled: Int,
  )
}

/// Shared return type for queries in this directory:
///   src/albedo/session/registry/session_collection/sql/page_rows.sql
pub type PageSessionRow {
  PageSessionRow(
    id: String,
    info_title: String,
    name: Option(String),
    automatic_name: String,
    cwd: String,
    workspace: String,
    provider: String,
    model: String,
    protocol: String,
    stage: String,
    last_assistant_at: Option(Int),
    effort: Option(String),
    tier: Option(String),
    fast: Int,
    cyber_access: Option(String),
    context_window: Option(Int),
    live_output: Option(String),
    revision: Int,
    family_revision: Int,
    pinned: Int,
    pin_order: Option(Int),
    archived: Int,
    opens: Int,
    created: Option(Int),
    activity: Option(Int),
    preview_text: String,
    transcript_count: Int,
    preview_truncated: Int,
    persona_metadata: Option(String),
    has_legacy_compaction: Int,
    acp: Int,
    moved: Option(String),
    role: String,
    started_by: Option(String),
    peer_closed_at: Option(Int),
    parent: Option(String),
    family_name: Option(String),
    family_depth: Option(Int),
    family_closed_at: Option(Int),
  )
}

fn collection_page_row_decoder() -> decode.Decoder(CollectionPageRow) {
  use id <- decode.field(0, decode.string)
  use opens <- decode.field(1, decode.int)
  use activity <- decode.field(2, decode.int)
  decode.success(CollectionPageRow(id:, opens:, activity:))
}

fn page_blocking_row_decoder() -> decode.Decoder(PageBlockingRow) {
  use session <- decode.field(0, decode.string)
  use blocking_reason <- decode.field(1, decode.optional(decode.string))
  decode.success(PageBlockingRow(session:, blocking_reason:))
}

fn page_parent_request_row_decoder() -> decode.Decoder(PageParentRequestRow) {
  use session <- decode.field(0, decode.string)
  use id <- decode.field(1, decode.string)
  use preview <- decode.field(2, decode.string)
  decode.success(PageParentRequestRow(session:, id:, preview:))
}

fn page_pending_move_row_decoder() -> decode.Decoder(PagePendingMoveRow) {
  use session <- decode.field(0, decode.string)
  use id <- decode.field(1, decode.string)
  use target <- decode.field(2, decode.string)
  decode.success(PagePendingMoveRow(session:, id:, target:))
}

fn page_root_row_decoder() -> decode.Decoder(PageRootRow) {
  use session <- decode.field(0, decode.string)
  use root_id <- decode.field(1, decode.string)
  use family_revision <- decode.field(2, decode.int)
  decode.success(PageRootRow(session:, root_id:, family_revision:))
}

fn page_selection_row_decoder() -> decode.Decoder(PageSelectionRow) {
  use session <- decode.field(0, decode.string)
  use kind <- decode.field(1, decode.string)
  use candidate <- decode.field(2, decode.string)
  use enabled <- decode.field(3, decode.int)
  decode.success(PageSelectionRow(session:, kind:, candidate:, enabled:))
}

fn page_session_row_decoder() -> decode.Decoder(PageSessionRow) {
  use id <- decode.field(0, decode.string)
  use info_title <- decode.field(1, decode.string)
  use name <- decode.field(2, decode.optional(decode.string))
  use automatic_name <- decode.field(3, decode.string)
  use cwd <- decode.field(4, decode.string)
  use workspace <- decode.field(5, decode.string)
  use provider <- decode.field(6, decode.string)
  use model <- decode.field(7, decode.string)
  use protocol <- decode.field(8, decode.string)
  use stage <- decode.field(9, decode.string)
  use last_assistant_at <- decode.field(10, decode.optional(decode.int))
  use effort <- decode.field(11, decode.optional(decode.string))
  use tier <- decode.field(12, decode.optional(decode.string))
  use fast <- decode.field(13, decode.int)
  use cyber_access <- decode.field(14, decode.optional(decode.string))
  use context_window <- decode.field(15, decode.optional(decode.int))
  use live_output <- decode.field(16, decode.optional(decode.string))
  use revision <- decode.field(17, decode.int)
  use family_revision <- decode.field(18, decode.int)
  use pinned <- decode.field(19, decode.int)
  use pin_order <- decode.field(20, decode.optional(decode.int))
  use archived <- decode.field(21, decode.int)
  use opens <- decode.field(22, decode.int)
  use created <- decode.field(23, decode.optional(decode.int))
  use activity <- decode.field(24, decode.optional(decode.int))
  use preview_text <- decode.field(25, decode.string)
  use transcript_count <- decode.field(26, decode.int)
  use preview_truncated <- decode.field(27, decode.int)
  use persona_metadata <- decode.field(28, decode.optional(decode.string))
  use has_legacy_compaction <- decode.field(29, decode.int)
  use acp <- decode.field(30, decode.int)
  use moved <- decode.field(31, decode.optional(decode.string))
  use role <- decode.field(32, decode.string)
  use started_by <- decode.field(33, decode.optional(decode.string))
  use peer_closed_at <- decode.field(34, decode.optional(decode.int))
  use parent <- decode.field(35, decode.optional(decode.string))
  use family_name <- decode.field(36, decode.optional(decode.string))
  use family_depth <- decode.field(37, decode.optional(decode.int))
  use family_closed_at <- decode.field(38, decode.optional(decode.int))
  decode.success(PageSessionRow(
    id:,
    info_title:,
    name:,
    automatic_name:,
    cwd:,
    workspace:,
    provider:,
    model:,
    protocol:,
    stage:,
    last_assistant_at:,
    effort:,
    tier:,
    fast:,
    cyber_access:,
    context_window:,
    live_output:,
    revision:,
    family_revision:,
    pinned:,
    pin_order:,
    archived:,
    opens:,
    created:,
    activity:,
    preview_text:,
    transcript_count:,
    preview_truncated:,
    persona_metadata:,
    has_legacy_compaction:,
    acp:,
    moved:,
    role:,
    started_by:,
    peer_closed_at:,
    parent:,
    family_name:,
    family_depth:,
    family_closed_at:,
  ))
}

/// Generated from src/albedo/session/registry/session_collection/sql/acp_predicate.sql
pub const acp_predicate = "AND s.acp=?"

/// Generated from src/albedo/session/registry/session_collection/sql/archived_predicate.sql
pub const archived_predicate = "AND s.archived=?"

/// Generated from src/albedo/session/registry/session_collection/sql/children_predicate.sql
pub const children_predicate = "AND (f.parent IS NOT NULL)=?"

/// Generated from src/albedo/session/registry/session_collection/sql/empty_predicate.sql
pub const empty_predicate = "AND (COALESCE(s.transcript_count,0)=0)=?"

/// Generated from src/albedo/session/registry/session_collection/sql/exclude_predicate.sql
pub const exclude_predicate = "AND s.id NOT IN (SELECT value FROM json_each(?))"

/// Generated from src/albedo/session/registry/session_collection/sql/family_predicate.sql
pub const family_predicate =
  "AND s.id IN (WITH RECURSIVE members(id) AS (SELECT ? UNION SELECT f.session FROM session_family f JOIN members m ON f.parent=m.id) SELECT id FROM members)"

/// Generated from src/albedo/session/registry/session_collection/sql/filtered_frequent.sql
pub fn filtered_frequent(
  db db: sqlight.Connection,
  predicates predicates: List(template.Predicate),
  limit limit: Int,
) -> Result(List(CollectionPageRow), String) {
  albedo_sqlite.rows(
    template.predicates(
      "SELECT s.id AS id, s.opens, COALESCE(s.activity_at,0) AS activity FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE 1",
      " ORDER BY s.opens DESC,activity DESC,s.id ASC LIMIT @limit",
      predicates,
    ),
    on: db,
    with: template.bindings(predicates, then: [sqlight.int(limit)]),
    expecting: collection_page_row_decoder(),
  )
}

/// Generated from src/albedo/session/registry/session_collection/sql/filtered_ids.sql
pub fn filtered_ids(
  db db: sqlight.Connection,
  predicates predicates: List(template.Predicate),
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    template.predicates(
      "SELECT s.id AS id FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE 1",
      " ",
      predicates,
    ),
    on: db,
    with: template.bindings(predicates, then: []),
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/session/registry/session_collection/sql/filtered_recent.sql
pub fn filtered_recent(
  db db: sqlight.Connection,
  predicates predicates: List(template.Predicate),
  limit limit: Int,
) -> Result(List(CollectionPageRow), String) {
  albedo_sqlite.rows(
    template.predicates(
      "SELECT s.id AS id, s.opens, COALESCE(s.activity_at,0) AS activity FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE 1",
      " ORDER BY activity DESC,s.id ASC LIMIT @limit",
      predicates,
    ),
    on: db,
    with: template.bindings(predicates, then: [sqlight.int(limit)]),
    expecting: collection_page_row_decoder(),
  )
}

/// Generated from src/albedo/session/registry/session_collection/sql/frequent_cursor.sql
pub const frequent_cursor =
  "AND (s.opens<? OR (s.opens=? AND (COALESCE(s.activity_at,0)<? OR (COALESCE(s.activity_at,0)=? AND s.id>?))))"

/// Generated from src/albedo/session/registry/session_collection/sql/include_predicate.sql
pub const include_predicate = "AND s.id IN (SELECT value FROM json_each(?))"

/// Generated from src/albedo/session/registry/session_collection/sql/page_blocking.sql
pub fn page_blocking(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(PageBlockingRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session, blocking_reason AS blocking_reason FROM ( SELECT m.recipient AS session, o.blocking_reason, ROW_NUMBER() OVER (PARTITION BY m.recipient ORDER BY m.position, m.created_at) AS rn FROM mail m JOIN operations o ON o.id = m.id JOIN json_each(@ids) wanted ON wanted.value = m.recipient WHERE m.delivered_at IS NULL AND m.dropped_at IS NULL AND m.payload IS NOT NULL AND o.delivery = 'pending' ) WHERE rn = 1",
    on: db,
    with: [sqlight.text(ids)],
    expecting: page_blocking_row_decoder(),
  )
}

/// Generated from src/albedo/session/registry/session_collection/sql/page_parent_requests.sql
pub fn page_parent_requests(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(PageParentRequestRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session, id AS id, preview AS preview FROM ( SELECT m.recipient AS session, m.id AS id, CAST(substr(m.body, 1, 512) AS TEXT) AS preview, ROW_NUMBER() OVER (PARTITION BY m.recipient ORDER BY m.created_at DESC, m.id DESC) AS rn FROM mail m JOIN session_family f ON f.session = m.recipient AND f.parent = m.sender JOIN json_each(@ids) wanted ON wanted.value = m.recipient WHERE m.kind IN ('task', 'request', 'message') AND m.delivered_at IS NOT NULL ) WHERE rn = 1",
    on: db,
    with: [sqlight.text(ids)],
    expecting: page_parent_request_row_decoder(),
  )
}

/// Generated from src/albedo/session/registry/session_collection/sql/page_pending_moves.sql
pub fn page_pending_moves(
  db db: sqlight.Connection,
  checklist_state checklist_state: String,
  ids ids: String,
) -> Result(List(PagePendingMoveRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(s.value AS TEXT) AS session, m.id AS id, m.target AS target FROM moves m, json_each(m.sessions) s WHERE m.state = @checklist_state AND s.value IN (SELECT value FROM json_each(@ids))",
    on: db,
    with: [sqlight.text(checklist_state), sqlight.text(ids)],
    expecting: page_pending_move_row_decoder(),
  )
}

/// Generated from src/albedo/session/registry/session_collection/sql/page_roots.sql
pub fn page_roots(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(PageRootRow), String) {
  albedo_sqlite.rows(
    "WITH RECURSIVE lineage(session, id) AS ( SELECT CAST(value AS TEXT), CAST(value AS TEXT) FROM json_each(@ids) UNION SELECT l.session, f.parent FROM session_family f JOIN lineage l ON f.session = l.id ) SELECT l.session AS session, l.id AS root_id, s.family_revision AS family_revision FROM lineage l JOIN sessions s ON s.id = l.id WHERE NOT EXISTS (SELECT 1 FROM session_family f WHERE f.session = l.id)",
    on: db,
    with: [sqlight.text(ids)],
    expecting: page_root_row_decoder(),
  )
}

/// Generated from src/albedo/session/registry/session_collection/sql/page_rows.sql
pub fn page_rows(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(PageSessionRow), String) {
  albedo_sqlite.rows(
    "SELECT s.id AS id, COALESCE(NULLIF(s.name, ''), NULLIF(s.title, ''), 'new session') AS info_title, s.name AS name, s.title AS automatic_name, s.cwd AS cwd, COALESCE(s.desired_workspace, s.cwd) AS workspace, COALESCE(s.provider, '') AS provider, s.model AS model, s.protocol AS protocol, s.stage AS stage, s.last_assistant_at AS last_assistant_at, s.effort AS effort, s.tier AS tier, s.fast AS fast, s.cyber_access AS cyber_access, s.context_window AS context_window, s.live_output AS live_output, s.config_revision AS revision, s.family_revision AS family_revision, s.pinned AS pinned, s.pin_order AS pin_order, s.archived AS archived, s.opens AS opens, s.created_at AS created, s.activity_at AS activity, s.preview_text AS preview_text, COALESCE(s.transcript_count, 0) AS transcript_count, s.preview_truncated AS preview_truncated, s.persona_metadata AS persona_metadata, CAST(CASE WHEN json_valid(s.persona_metadata) AND json_type(s.persona_metadata, '$.id') = 'text' AND json_valid(s.persona_snapshot) AND json_type(s.persona_snapshot, '$.compaction') = 'object' THEN 1 ELSE 0 END AS INTEGER) AS has_legacy_compaction, s.acp AS acp, s.moved AS moved, s.role AS role, s.started_by AS started_by, s.peer_closed_at AS peer_closed_at, f.parent AS parent, f.name AS family_name, f.depth AS family_depth, f.closed_at AS family_closed_at FROM json_each(@ids) wanted JOIN sessions s ON s.id = wanted.value LEFT JOIN session_family f ON f.session = s.id ORDER BY wanted.key ASC",
    on: db,
    with: [sqlight.text(ids)],
    expecting: page_session_row_decoder(),
  )
}

/// Generated from src/albedo/session/registry/session_collection/sql/page_selection.sql
pub fn page_selection(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(PageSelectionRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session, kind AS kind, candidate AS candidate, CAST(enabled AS INTEGER) AS enabled FROM ( SELECT s.session, s.kind, s.candidate, s.enabled, 0 AS legacy FROM session_selection s JOIN json_each(@ids) wanted ON wanted.value = s.session UNION ALL SELECT e.session, 'extensions', e.name, e.enabled, 1 AS legacy FROM session_extensions e JOIN json_each(@ids) wanted ON wanted.value = e.session ) ORDER BY legacy ASC",
    on: db,
    with: [sqlight.text(ids)],
    expecting: page_selection_row_decoder(),
  )
}

/// Generated from src/albedo/session/registry/session_collection/sql/parent_predicate.sql
pub const parent_predicate = "AND f.parent=?"

/// Generated from src/albedo/session/registry/session_collection/sql/pinned_predicate.sql
pub const pinned_predicate = "AND s.pinned=?"

/// Generated from src/albedo/session/registry/session_collection/sql/recent_cursor.sql
pub const recent_cursor =
  "AND (COALESCE(s.activity_at,0)<? OR (COALESCE(s.activity_at,0)=? AND s.id>?))"

/// Generated from src/albedo/session/registry/session_collection/sql/search_predicate.sql
pub const search_predicate =
  "-- A session matches when its title, its id prefix, or its working directory's\n-- last segment (the basename) holds the text. The path check runs first so the\n-- segment walk only runs on a candidate row.\nAND (\n  instr(lower(COALESCE(s.name,f.name,s.title)),lower(?))>0\n  OR instr(lower(s.id),lower(?))=1\n  OR (\n    instr(lower(COALESCE(s.cwd,'')),lower(?))>0\n    AND instr(lower(COALESCE((\n      WITH RECURSIVE remaining(path) AS (\n        SELECT s.cwd\n        UNION ALL\n        SELECT substr(path,instr(path,'/')+1) FROM remaining WHERE instr(path,'/')>0\n      )\n      SELECT path FROM remaining ORDER BY length(path) LIMIT 1\n    ),'')),lower(?))>0\n  )\n)"

/// Generated from src/albedo/session/registry/session_collection/sql/started_by_predicate.sql
pub const started_by_predicate =
  "AND s.id IN (SELECT session FROM session_family WHERE parent=? UNION ALL SELECT id FROM sessions WHERE started_by=?)"

/// Generated from src/albedo/session/registry/session_collection/sql/visible_stage_predicate.sql
pub const visible_stage_predicate = "AND s.stage!=?"

/// Generated from src/albedo/session/registry/session_collection/sql/workspace_predicate.sql
pub const workspace_predicate = "AND s.cwd=?"

/// Generated from src/albedo/session/registry/session_collection/sql/workspaces.sql
pub type WorkspacesRow {
  WorkspacesRow(location: String, use_count: Int, activity_at: Option(Int))
}

/// Generated from src/albedo/session/registry/session_collection/sql/workspaces.sql
pub fn workspaces(
  db db: sqlight.Connection,
  predicates predicates: List(template.Predicate),
  importing importing: String,
) -> Result(List(WorkspacesRow), String) {
  albedo_sqlite.rows(
    template.predicates(
      "SELECT s.cwd AS location, CAST(COUNT(*) AS INTEGER) AS use_count, CAST(MAX(s.last_assistant_at) AS INTEGER) AS activity_at FROM sessions s WHERE 1",
      " AND s.stage != @importing GROUP BY s.cwd ORDER BY s.cwd",
      predicates,
    ),
    on: db,
    with: template.bindings(predicates, then: [sqlight.text(importing)]),
    expecting: {
      use location <- decode.field(0, decode.string)
      use use_count <- decode.field(1, decode.int)
      use activity_at <- decode.field(2, decode.optional(decode.int))
      decode.success(WorkspacesRow(location:, use_count:, activity_at:))
    },
  )
}

/// Generated from src/albedo/session/registry/session_collection/sql/worktree_predicate.sql
pub const worktree_predicate =
  "AND (\n  (\n    instr(s.cwd, ?) = 1\n    AND instr(trim(substr(s.cwd, length(?) + 1), '/'), '/') > 0\n  )\n  OR EXISTS (\n    SELECT 1 FROM worktrees\n    WHERE workspace = s.cwd OR path = s.cwd OR instr(s.cwd, path || '/') = 1\n  )\n) = ?"
