import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/records/storage/migrations/session_titles/sql/applied.sql
pub fn applied(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM migrations WHERE name='session_titles'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/migrations/session_titles/sql/mark_applied.sql
pub fn mark_applied(
  db db: sqlight.Connection,
  applied_at applied_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO migrations(name, applied_at) VALUES ('session_titles', @applied_at)",
    on: db,
    with: [sqlight.int(applied_at)],
  )
}

/// Generated from src/albedo/records/storage/migrations/session_titles/sql/mark_existing.sql
pub fn mark_existing(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET auto_title_attempted=1 WHERE auto_title_attempted=0 AND (EXISTS(SELECT 1 FROM transcript WHERE session=sessions.id) OR EXISTS(SELECT 1 FROM submission_events WHERE session=sessions.id) OR EXISTS(SELECT 1 FROM pending_inputs WHERE session=sessions.id))",
    on: db,
    with: [],
  )
}
