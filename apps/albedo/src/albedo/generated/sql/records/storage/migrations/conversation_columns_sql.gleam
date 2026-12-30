import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import sqlight

/// Generated from src/albedo/records/storage/migrations/conversation_columns/sql/create_payload_pool.sql
pub fn create_payload_pool(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/conversation_columns/sql/create_payload_pool.sql",
      "CREATE TABLE IF NOT EXISTS transcript_bodies(id INTEGER PRIMARY KEY, payload BLOB NOT NULL);\nCREATE TABLE IF NOT EXISTS replay_expiry(\n  session TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,\n  through INTEGER NOT NULL, pending_from INTEGER NOT NULL\n) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/conversation_columns/sql/install_payload_pool.sql
pub fn install_payload_pool(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/conversation_columns/sql/install_payload_pool.sql",
      "CREATE INDEX IF NOT EXISTS transcript_body_refs ON transcript(payload_id) WHERE payload_id IS NOT NULL;\nCREATE VIEW IF NOT EXISTS transcript_contents AS\nSELECT t.*, CASE WHEN payload_id IS NULL THEN t.payload\n                 ELSE (SELECT payload FROM transcript_bodies WHERE id=t.payload_id)\n            END AS body\nFROM transcript t;\nCREATE TRIGGER IF NOT EXISTS transcript_body_delete AFTER DELETE ON transcript\nWHEN OLD.payload_id IS NOT NULL BEGIN\n  DELETE FROM transcript_bodies WHERE id=OLD.payload_id\n    AND NOT EXISTS(SELECT 1 FROM transcript WHERE payload_id=OLD.payload_id);\nEND;\nCREATE TRIGGER IF NOT EXISTS transcript_body_replace AFTER UPDATE OF payload_id ON transcript\nWHEN OLD.payload_id IS NOT NULL AND OLD.payload_id IS NOT NEW.payload_id BEGIN\n  DELETE FROM transcript_bodies WHERE id=OLD.payload_id\n    AND NOT EXISTS(SELECT 1 FROM transcript WHERE payload_id=OLD.payload_id);\nEND;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/conversation_columns/sql/upgrade_provider_requests.sql
pub fn upgrade_provider_requests(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/migrations/conversation_columns/sql/upgrade_provider_requests.sql",
      #("provider_requests", [
        #("run_id", "ALTER TABLE provider_requests ADD COLUMN run_id TEXT;"),
        #(
          "input_chain",
          "ALTER TABLE provider_requests ADD COLUMN input_chain TEXT;",
        ),
        #(
          "first_event_ms",
          "ALTER TABLE provider_requests ADD COLUMN first_event_ms INTEGER;",
        ),
        #(
          "streamed_events",
          "ALTER TABLE provider_requests ADD COLUMN streamed_events INTEGER;",
        ),
        #(
          "streamed_thinking_bytes",
          "ALTER TABLE provider_requests ADD COLUMN streamed_thinking_bytes INTEGER;",
        ),
        #(
          "streamed_output_bytes",
          "ALTER TABLE provider_requests ADD COLUMN streamed_output_bytes INTEGER;",
        ),
        #(
          "first_byte_ms",
          "ALTER TABLE provider_requests ADD COLUMN first_byte_ms INTEGER;",
        ),
        #(
          "total_tokens",
          "ALTER TABLE provider_requests ADD COLUMN total_tokens INTEGER;",
        ),
        #(
          "response_id",
          "ALTER TABLE provider_requests ADD COLUMN response_id TEXT;",
        ),
        #(
          "model_version",
          "ALTER TABLE provider_requests ADD COLUMN model_version TEXT;",
        ),
        #("trace_id", "ALTER TABLE provider_requests ADD COLUMN trace_id TEXT;"),
        #("effort", "ALTER TABLE provider_requests ADD COLUMN effort TEXT;"),
        #("cost", "ALTER TABLE provider_requests ADD COLUMN cost TEXT;"),
        #(
          "max_output_tokens",
          "ALTER TABLE provider_requests ADD COLUMN max_output_tokens INTEGER;",
        ),
        #(
          "output_room",
          "ALTER TABLE provider_requests ADD COLUMN output_room INTEGER;",
        ),
        #("thread", "ALTER TABLE provider_requests ADD COLUMN thread TEXT;"),
        #(
          "thread_inputs",
          "ALTER TABLE provider_requests ADD COLUMN thread_inputs INTEGER;",
        ),
        #(
          "thread_hash",
          "ALTER TABLE provider_requests ADD COLUMN thread_hash TEXT;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/storage/migrations/conversation_columns/sql/upgrade_sessions.sql
pub fn upgrade_sessions(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/migrations/conversation_columns/sql/upgrade_sessions.sql",
      #("sessions", [
        #("provider", "ALTER TABLE sessions ADD COLUMN provider TEXT;"),
        #("title", "ALTER TABLE sessions ADD COLUMN title TEXT;"),
        #(
          "activity_seq",
          "ALTER TABLE sessions ADD COLUMN activity_seq INTEGER;",
        ),
        #(
          "last_assistant_at",
          "ALTER TABLE sessions ADD COLUMN last_assistant_at INTEGER;",
        ),
        #("usage_model", "ALTER TABLE sessions ADD COLUMN usage_model TEXT;"),
        #(
          "usage_recorded_at",
          "ALTER TABLE sessions ADD COLUMN usage_recorded_at INTEGER;",
        ),
        #(
          "usage_prompt_tokens",
          "ALTER TABLE sessions ADD COLUMN usage_prompt_tokens INTEGER;",
        ),
        #(
          "usage_completion_tokens",
          "ALTER TABLE sessions ADD COLUMN usage_completion_tokens INTEGER;",
        ),
        #(
          "usage_cached_prompt_tokens",
          "ALTER TABLE sessions ADD COLUMN usage_cached_prompt_tokens INTEGER;",
        ),
        #(
          "usage_cache_creation_tokens",
          "ALTER TABLE sessions ADD COLUMN usage_cache_creation_tokens INTEGER;",
        ),
        #(
          "usage_cache_write_5m_tokens",
          "ALTER TABLE sessions ADD COLUMN usage_cache_write_5m_tokens INTEGER;",
        ),
        #(
          "usage_cache_write_1h_tokens",
          "ALTER TABLE sessions ADD COLUMN usage_cache_write_1h_tokens INTEGER;",
        ),
        #(
          "usage_reasoning_tokens",
          "ALTER TABLE sessions ADD COLUMN usage_reasoning_tokens INTEGER;",
        ),
        #("usage_cache", "ALTER TABLE sessions ADD COLUMN usage_cache TEXT;"),
        #(
          "usage_cache_miss_tokens",
          "ALTER TABLE sessions ADD COLUMN usage_cache_miss_tokens INTEGER;",
        ),
        #(
          "usage_cache_drift_tokens",
          "ALTER TABLE sessions ADD COLUMN usage_cache_drift_tokens INTEGER;",
        ),
        #("usage_spent", "ALTER TABLE sessions ADD COLUMN usage_spent TEXT;"),
        #("effort", "ALTER TABLE sessions ADD COLUMN effort TEXT;"),
        #(
          "prepared_head",
          "ALTER TABLE sessions ADD COLUMN prepared_head INTEGER;",
        ),
        #(
          "prompt_warm_until",
          "ALTER TABLE sessions ADD COLUMN prompt_warm_until INTEGER;",
        ),
        #("name", "ALTER TABLE sessions ADD COLUMN name TEXT;"),
        #(
          "input_order",
          "ALTER TABLE sessions ADD COLUMN input_order INTEGER NOT NULL DEFAULT 0;",
        ),
        #("created_at", "ALTER TABLE sessions ADD COLUMN created_at INTEGER;"),
        #("activity_at", "ALTER TABLE sessions ADD COLUMN activity_at INTEGER;"),
        #(
          "config_revision",
          "ALTER TABLE sessions ADD COLUMN config_revision INTEGER NOT NULL DEFAULT 0;",
        ),
        #(
          "family_revision",
          "ALTER TABLE sessions ADD COLUMN family_revision INTEGER NOT NULL DEFAULT 0;",
        ),
        #("deletion_id", "ALTER TABLE sessions ADD COLUMN deletion_id TEXT;"),
        #(
          "context_window",
          "ALTER TABLE sessions ADD COLUMN context_window INTEGER;",
        ),
        #(
          "fast",
          "ALTER TABLE sessions ADD COLUMN fast INTEGER NOT NULL DEFAULT 0 CHECK(fast IN (0,1));",
        ),
        #(
          "role",
          "ALTER TABLE sessions ADD COLUMN role TEXT NOT NULL DEFAULT '';",
        ),
        #("started_by", "ALTER TABLE sessions ADD COLUMN started_by TEXT;"),
        #(
          "peer_closed_at",
          "ALTER TABLE sessions ADD COLUMN peer_closed_at INTEGER;",
        ),
        #(
          "persona_snapshot",
          "ALTER TABLE sessions ADD COLUMN persona_snapshot TEXT;",
        ),
        #(
          "persona_metadata",
          "ALTER TABLE sessions ADD COLUMN persona_metadata TEXT;",
        ),
        #(
          "pending_switch_caller",
          "ALTER TABLE sessions ADD COLUMN pending_switch_caller TEXT;",
        ),
        #(
          "pending_switch_provider",
          "ALTER TABLE sessions ADD COLUMN pending_switch_provider TEXT;",
        ),
        #(
          "pending_switch_model",
          "ALTER TABLE sessions ADD COLUMN pending_switch_model TEXT;",
        ),
        #(
          "pending_switch_tier",
          "ALTER TABLE sessions ADD COLUMN pending_switch_tier TEXT;",
        ),
        #(
          "pending_switch_tier_caller",
          "ALTER TABLE sessions ADD COLUMN pending_switch_tier_caller TEXT;",
        ),
        #(
          "pending_switch_effort",
          "ALTER TABLE sessions ADD COLUMN pending_switch_effort TEXT;",
        ),
        #(
          "pending_switch_effort_caller",
          "ALTER TABLE sessions ADD COLUMN pending_switch_effort_caller TEXT;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/storage/migrations/conversation_columns/sql/upgrade_transcript.sql
pub fn upgrade_transcript(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/migrations/conversation_columns/sql/upgrade_transcript.sql",
      #("transcript", [
        #("timestamp", "ALTER TABLE transcript ADD COLUMN timestamp INTEGER;"),
        #("provider", "ALTER TABLE transcript ADD COLUMN provider TEXT;"),
        #("thought_ms", "ALTER TABLE transcript ADD COLUMN thought_ms INTEGER;"),
        #(
          "phase",
          "ALTER TABLE transcript ADD COLUMN phase TEXT CHECK(phase IN ('commentary','final'));",
        ),
        #("turn_id", "ALTER TABLE transcript ADD COLUMN turn_id TEXT;"),
        #(
          "calls_indexed",
          "ALTER TABLE transcript ADD COLUMN calls_indexed INTEGER NOT NULL DEFAULT 0 CHECK(calls_indexed IN (0,1));",
        ),
        #(
          "row_class",
          "ALTER TABLE transcript ADD COLUMN row_class TEXT CHECK(row_class IN ('user','image_fit','other'));",
        ),
        #(
          "stamped",
          "ALTER TABLE transcript ADD COLUMN stamped INTEGER NOT NULL DEFAULT 0 CHECK(stamped IN (0,1));",
        ),
        #("row_kind", "ALTER TABLE transcript ADD COLUMN row_kind TEXT;"),
        #("raw_bytes", "ALTER TABLE transcript ADD COLUMN raw_bytes INTEGER;"),
        #(
          "payload_id",
          "ALTER TABLE transcript ADD COLUMN payload_id INTEGER REFERENCES transcript_bodies(id) CHECK(payload_id IS NULL OR payload=X'');",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
