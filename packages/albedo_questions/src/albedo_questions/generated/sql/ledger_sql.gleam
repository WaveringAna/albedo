import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_questions/ledger/sql/get_set.sql
///   src/albedo_questions/ledger/sql/insert_set.sql
///   src/albedo_questions/ledger/sql/list_all_user_sets.sql
///   src/albedo_questions/ledger/sql/list_open_user_sets.sql
///   src/albedo_questions/ledger/sql/list_session_sets.sql
///   src/albedo_questions/ledger/sql/promote_blocking.sql
///   src/albedo_questions/ledger/sql/settle_set.sql
///   src/albedo_questions/ledger/sql/update_questions.sql
pub type SetRow {
  SetRow(
    id: String,
    session: String,
    asker_name: String,
    target_session: Option(String),
    target_name: String,
    title: String,
    blocking: Int,
    status: String,
    questions_json: String,
    answers_json: Option(String),
    reason: String,
    revision: Int,
    created_at: Int,
    updated_at: Int,
    settled_at: Option(Int),
    settled_via: String,
  )
}

fn set_row_decoder() -> decode.Decoder(SetRow) {
  use id <- decode.field(0, decode.string)
  use session <- decode.field(1, decode.string)
  use asker_name <- decode.field(2, decode.string)
  use target_session <- decode.field(3, decode.optional(decode.string))
  use target_name <- decode.field(4, decode.string)
  use title <- decode.field(5, decode.string)
  use blocking <- decode.field(6, decode.int)
  use status <- decode.field(7, decode.string)
  use questions_json <- decode.field(8, decode.string)
  use answers_json <- decode.field(9, decode.optional(decode.string))
  use reason <- decode.field(10, decode.string)
  use revision <- decode.field(11, decode.int)
  use created_at <- decode.field(12, decode.int)
  use updated_at <- decode.field(13, decode.int)
  use settled_at <- decode.field(14, decode.optional(decode.int))
  use settled_via <- decode.field(15, decode.string)
  decode.success(SetRow(
    id:,
    session:,
    asker_name:,
    target_session:,
    target_name:,
    title:,
    blocking:,
    status:,
    questions_json:,
    answers_json:,
    reason:,
    revision:,
    created_at:,
    updated_at:,
    settled_at:,
    settled_via:,
  ))
}

/// Generated from src/albedo_questions/ledger/sql/count_asked.sql
pub fn count_asked(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) AS asked FROM question_sets WHERE created_at >= @since AND created_at < @until",
    on: db,
    with: [sqlight.int(since), sqlight.int(until)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_questions/ledger/sql/count_open_sets.sql
pub fn count_open_sets(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(count(*) AS INTEGER) AS \"total!\" FROM question_sets WHERE session = @session AND status = 'open'",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_questions/ledger/sql/delete_session.sql
pub fn delete_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM question_sets WHERE session = @session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_questions/ledger/sql/get_set.sql
pub fn get_set(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(SetRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, session, asker_name, target_session, target_name, title, blocking, status, questions_json, answers_json, reason, revision, created_at, updated_at, settled_at, settled_via FROM question_sets WHERE id = @id",
    on: db,
    with: [sqlight.text(id)],
    expecting: set_row_decoder(),
  )
}

/// Generated from src/albedo_questions/ledger/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_questions/ledger/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS question_sets (\n  id TEXT PRIMARY KEY NOT NULL,\n  session TEXT NOT NULL,\n  asker_name TEXT NOT NULL DEFAULT '',\n  target_session TEXT,\n  target_name TEXT NOT NULL DEFAULT '',\n  title TEXT NOT NULL DEFAULT '',\n  blocking INTEGER NOT NULL DEFAULT 1 CHECK(blocking IN (0, 1)),\n  status TEXT NOT NULL DEFAULT 'open' CHECK(status IN ('open', 'answered', 'dismissed', 'withdrawn')),\n  questions_json TEXT NOT NULL,\n  answers_json TEXT,\n  reason TEXT NOT NULL DEFAULT '',\n  revision INTEGER NOT NULL DEFAULT 1,\n  created_at INTEGER NOT NULL,\n  updated_at INTEGER NOT NULL,\n  settled_at INTEGER,\n  settled_via TEXT NOT NULL DEFAULT ''\n);\nCREATE INDEX IF NOT EXISTS question_sets_session_status\n  ON question_sets(session, status, created_at);\nCREATE INDEX IF NOT EXISTS question_sets_target_status\n  ON question_sets(target_session, status, created_at)\n  WHERE target_session IS NOT NULL;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_questions/ledger/sql/insert_set.sql
pub fn insert_set(
  db db: sqlight.Connection,
  id id: String,
  session session: String,
  asker_name asker_name: String,
  target_session target_session: Option(String),
  target_name target_name: String,
  title title: String,
  blocking blocking: Int,
  questions_json questions_json: String,
  now now: Int,
) -> Result(List(SetRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO question_sets( id, session, asker_name, target_session, target_name, title, blocking, status, questions_json, answers_json, reason, revision, created_at, updated_at, settled_at ) VALUES( @id, @session, @asker_name, @target_session, @target_name, @title, @blocking, 'open', @questions_json, NULL, '', 1, @now, @now, NULL ) RETURNING id AS id, session, asker_name, target_session, target_name, title, blocking, status, questions_json, answers_json, reason, revision, created_at, updated_at, settled_at, settled_via",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.text(session),
      sqlight.text(asker_name),
      sqlight.nullable(sqlight.text, target_session),
      sqlight.text(target_name),
      sqlight.text(title),
      sqlight.int(blocking),
      sqlight.text(questions_json),
      sqlight.int(now),
    ],
    expecting: set_row_decoder(),
  )
}

/// Generated from src/albedo_questions/ledger/sql/list_all_user_sets.sql
pub fn list_all_user_sets(
  db db: sqlight.Connection,
  session session: String,
  limit limit: Int,
) -> Result(List(SetRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, session, asker_name, target_session, target_name, title, blocking, status, questions_json, answers_json, reason, revision, created_at, updated_at, settled_at, settled_via FROM question_sets WHERE session = @session AND target_session IS NULL ORDER BY CASE WHEN status = 'open' THEN 0 ELSE 1 END ASC, blocking DESC, created_at DESC, id DESC LIMIT @limit",
    on: db,
    with: [sqlight.text(session), sqlight.int(limit)],
    expecting: set_row_decoder(),
  )
}

/// Generated from src/albedo_questions/ledger/sql/list_open_user_sets.sql
pub fn list_open_user_sets(
  db db: sqlight.Connection,
  session session: String,
  limit limit: Int,
) -> Result(List(SetRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, session, asker_name, target_session, target_name, title, blocking, status, questions_json, answers_json, reason, revision, created_at, updated_at, settled_at, settled_via FROM question_sets WHERE session = @session AND target_session IS NULL AND status = 'open' ORDER BY blocking DESC, created_at ASC, id ASC LIMIT @limit",
    on: db,
    with: [sqlight.text(session), sqlight.int(limit)],
    expecting: set_row_decoder(),
  )
}

/// Generated from src/albedo_questions/ledger/sql/list_session_sets.sql
pub fn list_session_sets(
  db db: sqlight.Connection,
  session session: String,
  limit limit: Int,
) -> Result(List(SetRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, session, asker_name, target_session, target_name, title, blocking, status, questions_json, answers_json, reason, revision, created_at, updated_at, settled_at, settled_via FROM question_sets WHERE session = @session OR target_session = @session ORDER BY CASE WHEN status = 'open' THEN 0 ELSE 1 END ASC, created_at DESC, id DESC LIMIT @limit",
    on: db,
    with: [sqlight.text(session), sqlight.int(limit)],
    expecting: set_row_decoder(),
  )
}

/// Generated from src/albedo_questions/ledger/sql/promote_blocking.sql
pub fn promote_blocking(
  db db: sqlight.Connection,
  now now: Int,
  id id: String,
  session session: String,
) -> Result(List(SetRow), String) {
  albedo_sqlite.rows(
    "UPDATE question_sets SET blocking = 1, revision = revision + 1, updated_at = @now WHERE id = @id AND session = @session AND status = 'open' RETURNING id AS id, session, asker_name, target_session, target_name, title, blocking, status, questions_json, answers_json, reason, revision, created_at, updated_at, settled_at, settled_via",
    on: db,
    with: [sqlight.int(now), sqlight.text(id), sqlight.text(session)],
    expecting: set_row_decoder(),
  )
}

/// Generated from src/albedo_questions/ledger/sql/settle_set.sql
pub fn settle_set(
  db db: sqlight.Connection,
  status status: String,
  answers_json answers_json: Option(String),
  reason reason: String,
  now now: Int,
  via via: String,
  id id: String,
  expected_revision expected_revision: Int,
) -> Result(List(SetRow), String) {
  albedo_sqlite.rows(
    "UPDATE question_sets SET status = @status, answers_json = @answers_json, reason = @reason, revision = revision + 1, updated_at = @now, settled_at = @now, settled_via = @via WHERE id = @id AND status = 'open' AND (@expected_revision <= 0 OR revision = @expected_revision) RETURNING id AS id, session, asker_name, target_session, target_name, title, blocking, status, questions_json, answers_json, reason, revision, created_at, updated_at, settled_at, settled_via",
    on: db,
    with: [
      sqlight.text(status),
      sqlight.nullable(sqlight.text, answers_json),
      sqlight.text(reason),
      sqlight.int(now),
      sqlight.text(via),
      sqlight.text(id),
      sqlight.int(expected_revision),
    ],
    expecting: set_row_decoder(),
  )
}

/// Generated from src/albedo_questions/ledger/sql/update_questions.sql
pub fn update_questions(
  db db: sqlight.Connection,
  questions_json questions_json: String,
  now now: Int,
  id id: String,
) -> Result(List(SetRow), String) {
  albedo_sqlite.rows(
    "UPDATE question_sets SET questions_json = @questions_json, revision = revision + 1, updated_at = @now WHERE id = @id RETURNING id AS id, session, asker_name, target_session, target_name, title, blocking, status, questions_json, answers_json, reason, revision, created_at, updated_at, settled_at, settled_via",
    on: db,
    with: [sqlight.text(questions_json), sqlight.int(now), sqlight.text(id)],
    expecting: set_row_decoder(),
  )
}
