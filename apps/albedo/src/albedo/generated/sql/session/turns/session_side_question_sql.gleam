import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/session/turns/session_side_question/sql/has.sql
pub fn has(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS present FROM session_side_questions WHERE session=?",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/session/turns/session_side_question/sql/load.sql
pub type LoadRow {
  LoadRow(
    id: String,
    question: String,
    asked_at: Int,
    dismissed: Int,
    status: String,
    answer: Option(String),
    checkpoint: Option(Int),
    failure: Option(String),
    continuation_status: Option(String),
    continuation_session: Option(String),
    exists: Int,
  )
}

/// Generated from src/albedo/session/turns/session_side_question/sql/load.sql
pub fn load(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(LoadRow), String) {
  albedo_sqlite.rows(
    "SELECT q.id,q.question,q.asked_at,q.dismissed,q.status,q.answer,q.checkpoint,q.failure,q.continuation_status,q.continuation_session,EXISTS(SELECT 1 FROM sessions s WHERE s.id=q.continuation_session) FROM session_side_questions q WHERE q.session=?",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use question <- decode.field(1, decode.string)
      use asked_at <- decode.field(2, decode.int)
      use dismissed <- decode.field(3, decode.int)
      use status <- decode.field(4, decode.string)
      use answer <- decode.field(5, decode.optional(decode.string))
      use checkpoint <- decode.field(6, decode.optional(decode.int))
      use failure <- decode.field(7, decode.optional(decode.string))
      use continuation_status <- decode.field(8, decode.optional(decode.string))
      use continuation_session <- decode.field(
        9,
        decode.optional(decode.string),
      )
      use exists <- decode.field(10, decode.int)
      decode.success(LoadRow(
        id:,
        question:,
        asked_at:,
        dismissed:,
        status:,
        answer:,
        checkpoint:,
        failure:,
        continuation_status:,
        continuation_session:,
        exists:,
      ))
    },
  )
}

/// Generated from src/albedo/session/turns/session_side_question/sql/save.sql
pub fn save(
  db db: sqlight.Connection,
  session session: Option(String),
  id id: String,
  question question: String,
  asked_at asked_at: Int,
  dismissed dismissed: Int,
  status status: String,
  answer answer: Option(String),
  checkpoint checkpoint: Option(Int),
  failure failure: Option(String),
  continuation_status continuation_status: Option(String),
  continuation_session continuation_session: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_side_questions(session,id,question,asked_at,dismissed,status,answer,checkpoint,failure,continuation_status,continuation_session) VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(session) DO UPDATE SET id=excluded.id,question=excluded.question,asked_at=excluded.asked_at,dismissed=excluded.dismissed,status=excluded.status,answer=excluded.answer,checkpoint=excluded.checkpoint,failure=excluded.failure,continuation_status=excluded.continuation_status,continuation_session=excluded.continuation_session",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, session),
      sqlight.text(id),
      sqlight.text(question),
      sqlight.int(asked_at),
      sqlight.int(dismissed),
      sqlight.text(status),
      sqlight.nullable(sqlight.text, answer),
      sqlight.nullable(sqlight.int, checkpoint),
      sqlight.nullable(sqlight.text, failure),
      sqlight.nullable(sqlight.text, continuation_status),
      sqlight.nullable(sqlight.text, continuation_session),
    ],
  )
}
