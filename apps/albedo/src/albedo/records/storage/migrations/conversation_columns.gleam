//// Existing session and transcript column additions, before session recovery.

import albedo/generated/sql/records/storage/migrations/conversation_columns_sql
import gleam/result
import sqlight

pub fn apply(db: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(conversation_columns_sql.upgrade_sessions(db: db))
  use _ <- result.try(conversation_columns_sql.upgrade_provider_requests(db: db))
  use _ <- result.try(conversation_columns_sql.create_payload_pool(db:))
  use _ <- result.try(conversation_columns_sql.upgrade_transcript(db:))
  conversation_columns_sql.install_payload_pool(db:)
}
