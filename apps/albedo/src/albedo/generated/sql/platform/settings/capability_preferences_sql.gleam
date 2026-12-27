import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/platform/settings/capability_preferences/sql/load.sql
pub type LoadRow {
  LoadRow(kind: String, preference_key: String, enabled: Int)
}

/// Generated from src/albedo/platform/settings/capability_preferences/sql/load.sql
pub fn load(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(LoadRow), String) {
  albedo_sqlite.rows(
    "SELECT kind,preference_key,enabled FROM session_selection WHERE session=?",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use kind <- decode.field(0, decode.string)
      use preference_key <- decode.field(1, decode.string)
      use enabled <- decode.field(2, decode.int)
      decode.success(LoadRow(kind:, preference_key:, enabled:))
    },
  )
}
