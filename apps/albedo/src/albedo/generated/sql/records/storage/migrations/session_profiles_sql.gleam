import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/records/storage/migrations/session_profiles/sql/backfill_profiles.sql
pub fn backfill_profiles(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO session_profiles(session,provider) SELECT session,provider FROM transcript WHERE provider IS NOT NULL GROUP BY session,provider",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/storage/migrations/session_profiles/sql/has_trigger.sql
pub fn has_trigger(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(COUNT(*) AS INTEGER) AS count FROM sqlite_master WHERE type = 'trigger' AND name = 'transcript_profile_insert'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/migrations/session_profiles/sql/maintain_session_profiles.sql
pub fn maintain_session_profiles(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/session_profiles/sql/maintain_session_profiles.sql",
      "CREATE TRIGGER IF NOT EXISTS transcript_profile_insert AFTER INSERT ON transcript WHEN NEW.provider IS NOT NULL BEGIN INSERT OR IGNORE INTO session_profiles(session,provider) VALUES(NEW.session,NEW.provider); END;CREATE TRIGGER IF NOT EXISTS transcript_profile_update AFTER UPDATE OF provider ON transcript WHEN NEW.provider IS NOT NULL BEGIN INSERT OR IGNORE INTO session_profiles(session,provider) VALUES(NEW.session,NEW.provider); END;",
    ),
    on: db,
  )
}
