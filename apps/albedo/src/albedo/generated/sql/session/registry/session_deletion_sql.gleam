import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/session/registry/session_deletion/sql/report.sql
pub fn report(
  db db: sqlight.Connection,
  deletion_id deletion_id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) FROM sessions WHERE deletion_id=?",
    on: db,
    with: [sqlight.text(deletion_id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}
