import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/records/storage/migrations/effort_names/sql/applied.sql
pub fn applied(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM migrations WHERE name='effort_names'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/migrations/effort_names/sql/mark_applied.sql
pub fn mark_applied(
  db db: sqlight.Connection,
  applied_at applied_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO migrations(name, applied_at) VALUES ('effort_names', @applied_at)",
    on: db,
    with: [sqlight.int(applied_at)],
  )
}

/// Generated from src/albedo/records/storage/migrations/effort_names/sql/rename_effort.sql
pub fn rename_effort(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET effort='minimal' WHERE effort='extra-low'",
    on: db,
    with: [],
  )
}
