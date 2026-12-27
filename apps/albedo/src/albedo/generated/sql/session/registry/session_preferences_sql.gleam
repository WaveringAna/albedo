import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/session/registry/session_preferences/sql/bump_imported_revisions.sql
pub fn bump_imported_revisions(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET config_revision=config_revision+1 WHERE pinned=1 OR archived=1 OR EXISTS(SELECT 1 FROM session_selection WHERE session=sessions.id)",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/session/registry/session_preferences/sql/create_import_marker.sql
pub fn create_import_marker(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/session/registry/session_preferences/sql/create_import_marker.sql",
      "CREATE TABLE IF NOT EXISTS session_preferences_import(version INTEGER PRIMARY KEY CHECK(version=1))",
    ),
    on: db,
  )
}

/// Generated from src/albedo/session/registry/session_preferences/sql/import_archive.sql
pub fn import_archive(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET archived=1 WHERE id=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/session/registry/session_preferences/sql/import_open_count.sql
pub fn import_open_count(
  db db: sqlight.Connection,
  opens opens: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET opens=@opens WHERE id=@session",
    on: db,
    with: [sqlight.int(opens), sqlight.text(session)],
  )
}

/// Generated from src/albedo/session/registry/session_preferences/sql/import_pin.sql
pub fn import_pin(
  db db: sqlight.Connection,
  pin_order pin_order: Option(Int),
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET pinned=1,pin_order=@pin_order WHERE id=@session",
    on: db,
    with: [sqlight.nullable(sqlight.int, pin_order), sqlight.text(session)],
  )
}

/// Generated from src/albedo/session/registry/session_preferences/sql/import_version.sql
pub fn import_version(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT version FROM session_preferences_import",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/session/registry/session_preferences/sql/mark_imported.sql
pub fn mark_imported(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_preferences_import(version) VALUES(1)",
    on: db,
    with: [],
  )
}
