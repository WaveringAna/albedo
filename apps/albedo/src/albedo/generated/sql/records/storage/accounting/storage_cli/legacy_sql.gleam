import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/records/storage/accounting/storage_cli/legacy/sql/pinned_session_sizes.sql
pub type PinnedSessionSizesRow {
  PinnedSessionSizesRow(id: String, bytes: Int)
}

/// Generated from src/albedo/records/storage/accounting/storage_cli/legacy/sql/pinned_session_sizes.sql
pub fn pinned_session_sizes(
  db db: sqlight.Connection,
) -> Result(List(PinnedSessionSizesRow), String) {
  albedo_sqlite.rows(
    "SELECT id, COALESCE(octet_length(pinned_context), 0) AS bytes FROM sessions ORDER BY id",
    on: db,
    with: [],
    expecting: {
      use id <- decode.field(0, decode.string)
      use bytes <- decode.field(1, decode.int)
      decode.success(PinnedSessionSizesRow(id:, bytes:))
    },
  )
}
