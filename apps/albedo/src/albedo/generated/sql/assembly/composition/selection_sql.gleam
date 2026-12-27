import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/assembly/composition/selection/sql/advance_config_revision.sql
pub fn advance_config_revision(
  db db: sqlight.Connection,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET config_revision=config_revision+1 WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
  )
}

/// Generated from src/albedo/assembly/composition/selection/sql/overrides.sql
pub type OverridesRow {
  OverridesRow(name: String, enabled: Int)
}

/// Generated from src/albedo/assembly/composition/selection/sql/overrides.sql
pub fn overrides(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(OverridesRow), String) {
  albedo_sqlite.rows(
    "SELECT name,enabled FROM session_extensions WHERE session=?",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use name <- decode.field(0, decode.string)
      use enabled <- decode.field(1, decode.int)
      decode.success(OverridesRow(name:, enabled:))
    },
  )
}

/// Generated from src/albedo/assembly/composition/selection/sql/record.sql
pub fn record(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_extensions WHERE session=? AND name=?",
    on: db,
    with: [sqlight.text(session), sqlight.text(name)],
  )
}

/// Generated from src/albedo/assembly/composition/selection/sql/set_extension_enabled.sql
pub fn set_extension_enabled(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
  enabled enabled: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_extensions(session,name,enabled) VALUES(?,?,?) ON CONFLICT(session,name) DO UPDATE SET enabled=excluded.enabled",
    on: db,
    with: [sqlight.text(session), sqlight.text(name), sqlight.int(enabled)],
  )
}
