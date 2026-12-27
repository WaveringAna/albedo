import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/records/storage/migrations/session_prompts/sql/page_end.sql
pub fn page_end(
  db db: sqlight.Connection,
  after after: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS last FROM (SELECT id FROM sessions WHERE id > @after ORDER BY id LIMIT 16) ORDER BY id DESC LIMIT 1",
    on: db,
    with: [sqlight.text(after)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}
