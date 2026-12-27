import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/sessions/session_workspace/sql/pending_after.sql
///   src/albedo/records/storage/sessions/session_workspace/sql/pending_first.sql
pub type MemberRow {
  MemberRow(id: String)
}

fn member_row_decoder() -> decode.Decoder(MemberRow) {
  use id <- decode.field(0, decode.string)
  decode.success(MemberRow(id:))
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/applied.sql
pub fn applied(
  db db: sqlight.Connection,
  id id: String,
  workspace_revision workspace_revision: Int,
  desired_workspace desired_workspace: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE sessions SET cwd=desired_workspace,desired_workspace=NULL WHERE id=? AND workspace_revision=? AND desired_workspace=? RETURNING id AS id",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.int(workspace_revision),
      sqlight.text(desired_workspace),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/applied_member_ids.sql
pub fn applied_member_ids(
  db db: sqlight.Connection,
  workspace_move_id workspace_move_id: String,
  cwd cwd: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM sessions WHERE workspace_move_id=? AND desired_workspace IS NULL AND cwd=? ORDER BY id LIMIT 200",
    on: db,
    with: [sqlight.text(workspace_move_id), sqlight.text(cwd)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/count_matching.sql
pub fn count_matching(
  db db: sqlight.Connection,
  root root: String,
  workspace workspace: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(COUNT(*) AS INTEGER) AS matched FROM sessions WHERE (id = @root OR COALESCE(desired_workspace, cwd) = @workspace) AND id IN ( WITH RECURSIVE descendants(id) AS ( SELECT @root UNION SELECT f.session FROM session_family f JOIN descendants d ON f.parent = d.id ) SELECT id FROM descendants )",
    on: db,
    with: [sqlight.text(root), sqlight.text(workspace)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/deferred_member_ids.sql
pub fn deferred_member_ids(
  db db: sqlight.Connection,
  workspace_move_id workspace_move_id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM sessions WHERE workspace_move_id=? AND desired_workspace IS NOT NULL ORDER BY id LIMIT 200",
    on: db,
    with: [sqlight.text(workspace_move_id)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/list_matching.sql
pub fn list_matching(
  db db: sqlight.Connection,
  root root: String,
  workspace workspace: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM sessions WHERE (id = @root OR COALESCE(desired_workspace, cwd) = @workspace) AND id IN ( WITH RECURSIVE descendants(id) AS ( SELECT @root UNION SELECT f.session FROM session_family f JOIN descendants d ON f.parent = d.id ) SELECT id FROM descendants ) ORDER BY id LIMIT 200",
    on: db,
    with: [sqlight.text(root), sqlight.text(workspace)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/pending_after.sql
pub fn pending_after(
  db db: sqlight.Connection,
  move_id move_id: String,
  after_id after_id: String,
  page_size page_size: Int,
) -> Result(List(MemberRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM sessions WHERE workspace_move_id = @move_id AND desired_workspace IS NOT NULL AND id > @after_id ORDER BY id LIMIT @page_size",
    on: db,
    with: [
      sqlight.text(move_id),
      sqlight.text(after_id),
      sqlight.int(page_size),
    ],
    expecting: member_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/pending_first.sql
pub fn pending_first(
  db db: sqlight.Connection,
  move_id move_id: String,
  page_size page_size: Int,
) -> Result(List(MemberRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM sessions WHERE workspace_move_id = @move_id AND desired_workspace IS NOT NULL ORDER BY id LIMIT @page_size",
    on: db,
    with: [sqlight.text(move_id), sqlight.int(page_size)],
    expecting: member_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/pending_in.sql
pub type PendingInRow {
  PendingInRow(active: String, desired: String, revision: Int)
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/pending_in.sql
pub fn pending_in(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(PendingInRow), String) {
  albedo_sqlite.rows(
    "SELECT cwd AS active, desired_workspace AS desired, workspace_revision AS revision FROM sessions WHERE id=? AND desired_workspace IS NOT NULL",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use active <- decode.field(0, decode.string)
      use desired <- decode.field(1, decode.string)
      use revision <- decode.field(2, decode.int)
      decode.success(PendingInRow(active:, desired:, revision:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/record_matching.sql
pub fn record_matching(
  db db: sqlight.Connection,
  destination destination: Option(String),
  move_id move_id: Option(String),
  root root: String,
  workspace workspace: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET desired_workspace = @destination, workspace_move_id = @move_id, workspace_revision = workspace_revision + 1, config_revision = config_revision + 1 WHERE (id = @root OR COALESCE(desired_workspace, cwd) = @workspace) AND id IN ( WITH RECURSIVE descendants(id) AS ( SELECT @root UNION SELECT f.session FROM session_family f JOIN descendants d ON f.parent = d.id ) SELECT id FROM descendants )",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, destination),
      sqlight.nullable(sqlight.text, move_id),
      sqlight.text(root),
      sqlight.text(workspace),
    ],
  )
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/report.sql
pub type ReportRow {
  ReportRow(matched: Int, applied: Int, deferred: Int)
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/report.sql
pub fn report(
  db db: sqlight.Connection,
  cwd cwd: String,
  workspace_move_id workspace_move_id: String,
) -> Result(List(ReportRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(COUNT(*) AS INTEGER) AS matched, CAST(COALESCE(SUM(desired_workspace IS NULL AND cwd=?),0) AS INTEGER) AS applied, CAST(COALESCE(SUM(desired_workspace IS NOT NULL),0) AS INTEGER) AS deferred FROM sessions WHERE workspace_move_id=?",
    on: db,
    with: [sqlight.text(cwd), sqlight.text(workspace_move_id)],
    expecting: {
      use matched <- decode.field(0, decode.int)
      use applied <- decode.field(1, decode.int)
      use deferred <- decode.field(2, decode.int)
      decode.success(ReportRow(matched:, applied:, deferred:))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/session_workspace/sql/upgrade_sessions.sql
pub fn upgrade_sessions(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/sessions/session_workspace/sql/upgrade_sessions.sql",
      #("sessions", [
        #(
          "desired_workspace",
          "ALTER TABLE sessions ADD COLUMN desired_workspace TEXT;",
        ),
        #(
          "workspace_revision",
          "ALTER TABLE sessions ADD COLUMN workspace_revision INTEGER NOT NULL DEFAULT 0;",
        ),
        #(
          "workspace_move_id",
          "ALTER TABLE sessions ADD COLUMN workspace_move_id TEXT;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
