import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_work/ledger/sql/active.sql
///   src/albedo_ext_work/ledger/sql/active_in_workspace.sql
///   src/albedo_ext_work/ledger/sql/create_assigned.sql
///   src/albedo_ext_work/ledger/sql/find.sql
///   src/albedo_ext_work/ledger/sql/list.sql
///   src/albedo_ext_work/ledger/sql/list_in_workspace.sql
///   src/albedo_ext_work/ledger/sql/update.sql
pub type ItemRow {
  ItemRow(
    id: Int,
    title: String,
    notes: String,
    status: String,
    parent: Option(Int),
    session: Option(String),
    run: Option(String),
    revision: Int,
    cwd: String,
    created_at: String,
    updated_at: String,
  )
}

fn item_row_decoder() -> decode.Decoder(ItemRow) {
  use id <- decode.field(0, decode.int)
  use title <- decode.field(1, decode.string)
  use notes <- decode.field(2, decode.string)
  use status <- decode.field(3, decode.string)
  use parent <- decode.field(4, decode.optional(decode.int))
  use session <- decode.field(5, decode.optional(decode.string))
  use run <- decode.field(6, decode.optional(decode.string))
  use revision <- decode.field(7, decode.int)
  use cwd <- decode.field(8, decode.string)
  use created_at <- decode.field(9, decode.string)
  use updated_at <- decode.field(10, decode.string)
  decode.success(ItemRow(
    id:,
    title:,
    notes:,
    status:,
    parent:,
    session:,
    run:,
    revision:,
    cwd:,
    created_at:,
    updated_at:,
  ))
}

/// Generated from src/albedo_ext_work/ledger/sql/active.sql
pub fn active(
  db db: sqlight.Connection,
  workspaces workspaces: String,
) -> Result(List(ItemRow), String) {
  albedo_sqlite.rows(
    "SELECT id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at FROM work WHERE cwd IN (SELECT value FROM json_each(@workspaces)) AND status='active' ORDER BY id LIMIT 12",
    on: db,
    with: [sqlight.text(workspaces)],
    expecting: item_row_decoder(),
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/active_in_workspace.sql
pub fn active_in_workspace(
  db db: sqlight.Connection,
  workspace workspace: String,
) -> Result(List(ItemRow), String) {
  albedo_sqlite.rows(
    "SELECT id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at FROM work WHERE cwd = @workspace AND status='active' ORDER BY id LIMIT 12",
    on: db,
    with: [sqlight.text(workspace)],
    expecting: item_row_decoder(),
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/add_links.sql
pub fn add_links(
  db db: sqlight.Connection,
  id id: Int,
  sessions sessions: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO work_sessions(work_id,session,position) SELECT @id, value, key+1 FROM json_each(@sessions)",
    on: db,
    with: [sqlight.int(id), sqlight.text(sessions)],
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/child_exists.sql
pub fn child_exists(
  db db: sqlight.Connection,
  id id: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS \"present!\" FROM work WHERE parent=@id LIMIT 1",
    on: db,
    with: [sqlight.int(id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/create_assigned.sql
pub fn create_assigned(
  db db: sqlight.Connection,
  cwd cwd: String,
  title title: String,
  notes notes: String,
  parent parent: Option(Int),
  session session: Option(String),
  run run: Option(String),
) -> Result(List(ItemRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO work(cwd,title,notes,parent,session,run) VALUES(@cwd,@title,@notes,@parent,@session,@run) RETURNING id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at",
    on: db,
    with: [
      sqlight.text(cwd),
      sqlight.text(title),
      sqlight.text(notes),
      sqlight.nullable(sqlight.int, parent),
      sqlight.nullable(sqlight.text, session),
      sqlight.nullable(sqlight.text, run),
    ],
    expecting: item_row_decoder(),
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/delete_item_at_revision.sql
pub fn delete_item_at_revision(
  db db: sqlight.Connection,
  workspace workspace: String,
  id id: Int,
  revision revision: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "DELETE FROM work WHERE cwd=@workspace AND id=@id AND revision=@revision RETURNING id",
    on: db,
    with: [sqlight.text(workspace), sqlight.int(id), sqlight.int(revision)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/delete_session_items.sql
pub fn delete_session_items(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM work WHERE session=@session", on: db, with: [
    sqlight.text(session),
  ])
}

/// Generated from src/albedo_ext_work/ledger/sql/delete_session_links.sql
pub fn delete_session_links(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM work_sessions WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/find.sql
pub fn find(
  db db: sqlight.Connection,
  workspaces workspaces: String,
  id id: Int,
) -> Result(List(ItemRow), String) {
  albedo_sqlite.rows(
    "SELECT id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at FROM work WHERE cwd IN (SELECT value FROM json_each(@workspaces)) AND id=@id",
    on: db,
    with: [sqlight.text(workspaces), sqlight.int(id)],
    expecting: item_row_decoder(),
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/find_work_table.sql
pub fn find_work_table(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM sqlite_master WHERE type='table' AND name='work'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/forget_session.sql
pub fn forget_session(
  db db: sqlight.Connection,
  session session: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "WITH gone AS MATERIALIZED ( SELECT id FROM work WHERE session=@session AND NOT EXISTS (SELECT 1 FROM work_sessions WHERE work_id=work.id) ) UPDATE work SET parent=CASE WHEN parent IN gone THEN NULL ELSE parent END, session=CASE WHEN session=@session THEN ( SELECT session FROM work_sessions WHERE work_id=work.id ORDER BY position LIMIT 1 ) ELSE session END, run=CASE WHEN session=@session THEN NULL ELSE run END, revision=revision+1, updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE (parent IN gone OR session=@session OR id IN (SELECT work_id FROM work_sessions WHERE session=@session)) AND id NOT IN gone",
    on: db,
    with: [sqlight.nullable(sqlight.text, session)],
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_work/ledger/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS work (\n id INTEGER PRIMARY KEY AUTOINCREMENT,\n title TEXT NOT NULL CHECK(length(trim(title)) > 0),\n notes TEXT NOT NULL DEFAULT '',\n status TEXT NOT NULL DEFAULT 'open' CHECK(status IN ('open','active','blocked','done','cancelled')),\n parent INTEGER REFERENCES work(id),\n session TEXT,\n run TEXT CHECK(run IS NULL OR session IS NOT NULL),\n cwd TEXT NOT NULL DEFAULT '__albedo_legacy__',\n revision INTEGER NOT NULL DEFAULT 1,\n created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),\n updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))\n);\nCREATE INDEX IF NOT EXISTS work_parent ON work(parent);\nCREATE INDEX IF NOT EXISTS work_session ON work(session);\n\nCREATE TABLE IF NOT EXISTS work_sessions (\n work_id INTEGER NOT NULL REFERENCES work(id),\n session TEXT NOT NULL,\n position INTEGER NOT NULL CHECK(position > 0),\n PRIMARY KEY(work_id, position),\n UNIQUE(session, work_id)\n);\n\n-- older writers only update work.session\nCREATE TRIGGER IF NOT EXISTS work_primary_changed\nAFTER UPDATE OF session ON work WHEN NEW.session IS NOT OLD.session\nBEGIN\n DELETE FROM work_sessions\n WHERE work_id=NEW.id AND (session=NEW.session OR NEW.session IS NULL);\nEND;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/links_for_items.sql
pub type LinksForItemsRow {
  LinksForItemsRow(work_id: Int, session: String)
}

/// Generated from src/albedo_ext_work/ledger/sql/links_for_items.sql
pub fn links_for_items(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(LinksForItemsRow), String) {
  albedo_sqlite.rows(
    "SELECT work_id, session FROM work_sessions WHERE work_id IN (SELECT value FROM json_each(@ids)) ORDER BY work_id, position",
    on: db,
    with: [sqlight.text(ids)],
    expecting: {
      use work_id <- decode.field(0, decode.int)
      use session <- decode.field(1, decode.string)
      decode.success(LinksForItemsRow(work_id:, session:))
    },
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/list.sql
pub fn list(
  db db: sqlight.Connection,
  workspaces workspaces: String,
  after after: Int,
  limit limit: Int,
) -> Result(List(ItemRow), String) {
  albedo_sqlite.rows(
    "SELECT id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at FROM work WHERE cwd IN (SELECT value FROM json_each(@workspaces)) AND id > @after ORDER BY id LIMIT @limit",
    on: db,
    with: [sqlight.text(workspaces), sqlight.int(after), sqlight.int(limit)],
    expecting: item_row_decoder(),
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/list_in_workspace.sql
pub fn list_in_workspace(
  db db: sqlight.Connection,
  workspace workspace: String,
  after after: Int,
  limit limit: Int,
) -> Result(List(ItemRow), String) {
  albedo_sqlite.rows(
    "SELECT id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at FROM work WHERE cwd = @workspace AND id > @after ORDER BY id LIMIT @limit",
    on: db,
    with: [sqlight.text(workspace), sqlight.int(after), sqlight.int(limit)],
    expecting: item_row_decoder(),
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/remove_links.sql
pub fn remove_links(
  db db: sqlight.Connection,
  id id: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM work_sessions WHERE work_id=@id",
    on: db,
    with: [sqlight.int(id)],
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/update.sql
pub fn update(
  db db: sqlight.Connection,
  title title: String,
  notes notes: String,
  status status: String,
  session session: Option(String),
  run run: Option(String),
  workspace workspace: String,
  id id: Int,
  revision revision: Int,
) -> Result(List(ItemRow), String) {
  albedo_sqlite.rows(
    "UPDATE work SET title=@title,notes=@notes,status=@status,session=@session,run=@run,revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE cwd=@workspace AND id=@id AND revision=@revision RETURNING id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at",
    on: db,
    with: [
      sqlight.text(title),
      sqlight.text(notes),
      sqlight.text(status),
      sqlight.nullable(sqlight.text, session),
      sqlight.nullable(sqlight.text, run),
      sqlight.text(workspace),
      sqlight.int(id),
      sqlight.int(revision),
    ],
    expecting: item_row_decoder(),
  )
}

/// Generated from src/albedo_ext_work/ledger/sql/update_workspace_origin.sql
pub fn update_workspace_origin(
  db db: sqlight.Connection,
  to_origin to_origin: String,
  from_workspace from_workspace: String,
  from_path from_path: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE work SET cwd=@to_origin WHERE cwd=@from_workspace OR cwd=@from_path",
    on: db,
    with: [
      sqlight.text(to_origin),
      sqlight.text(from_workspace),
      sqlight.text(from_path),
    ],
  )
}
