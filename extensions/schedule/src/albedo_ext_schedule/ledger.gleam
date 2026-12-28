import albedo_clock
import albedo_ext_schedule/generated/sql/ledger_sql
import albedo_sdk/session_info
import albedo_sdk/sessions
import albedo_sdk/storage
import albedo_sqlite
import gleam/bool
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import sqlight

pub type Error {
  NotFound
  SessionNotFound
  Changed
  Invalid(String)
  Storage(String)
}

pub fn error_text(error: Error) -> String {
  case error {
    NotFound -> "schedule not found"
    SessionNotFound -> "session not found"
    Changed -> "schedule changed"
    Invalid(message) | Storage(message) -> message
  }
}

pub type Job =
  ledger_sql.JobRow

/// The session's jobs, soonest first, at most `limit` of them.
pub fn list(
  db: storage.Storage,
  session: String,
  limit: Int,
) -> Result(List(Job), String) {
  storage.reading(db, ledger_sql.list(db: _, session: session, limit: limit))
}

pub fn get(
  db: storage.Storage,
  session: String,
  id: Int,
) -> Result(Job, Error) {
  storage.reading(db, ledger_sql.get(db: _, id: id, session: session))
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: NotFound)
}

/// Every job of `sessions`, oldest first.
pub fn for_sessions(
  db: storage.Storage,
  sessions: List(String),
) -> Result(List(Job), String) {
  storage.reading(db, ledger_sql.for_sessions(
    db: _,
    sessions_json: json.to_string(json.array(sessions, json.string)),
  ))
}

/// Every due job, leaving out sessions a transfer is still importing. The
/// dispatcher leaves a job due when its session cannot be reached or its
/// inbox is full, so a page of the oldest would let such jobs crowd out every
/// later one.
pub fn due(db: storage.Storage, time: Int) -> Result(List(Job), String) {
  use jobs <- result.try(storage.reading(db, ledger_sql.due(db: _, time: time)))
  use importing <- result.map(sessions.importing(
    db,
    list.map(jobs, fn(job) { job.session }) |> list.unique,
  ))
  list.filter(jobs, fn(job) { !set.contains(importing, job.session) })
}

/// Validate text and repetition, plus a relative delay when supplied.
fn validate(
  kind: String,
  prompt: String,
  delay: Option(Int),
  every: Option(Int),
) -> Result(Nil, Error) {
  let valid_delay = case delay {
    None -> True
    Some(seconds) -> seconds >= 0 && seconds <= 31_536_000
  }
  use <- bool.guard(
    string.trim(prompt) == ""
      || string.code_unit_size(prompt) > 4096
      || !valid_delay,
    Error(Invalid("prompt must be 1–4096 bytes and delay 0–31536000 seconds")),
  )
  case kind, every {
    "once", None -> Ok(Nil)
    "recurring", Some(seconds)
    | "heartbeat", Some(seconds)
      if seconds >= 60 && seconds <= 31_536_000
    -> Ok(Nil)
    _, _ -> Error(Invalid("invalid schedule repetition"))
  }
}

pub fn save(
  db: storage.Storage,
  session: String,
  id: Option(Int),
  kind: String,
  prompt: String,
  delay: Int,
  every: Option(Int),
) -> Result(Job, Error) {
  use _ <- result.try(validate(kind, prompt, Some(delay), every))
  let next = albedo_clock.system_seconds() + delay
  storage.query(db, fn(connection) {
    case id {
      None -> {
        use standing <- result.try(
          sessions.standing_in(db, connection, session)
          |> result.map_error(Storage),
        )
        case standing {
          Some(session_info.Standing(importing: False, moved: False)) ->
            ledger_sql.create(
              db: connection,
              session: session,
              kind: kind,
              prompt: prompt,
              next_at: next,
              every: every,
            )
            |> result.map_error(Storage)
            |> albedo_sqlite.first(missing: NotFound)
          _ -> Error(SessionNotFound)
        }
      }
      Some(id) ->
        ledger_sql.reschedule(
          db: connection,
          id: id,
          session: session,
          kind: kind,
          prompt: prompt,
          next_at: next,
          every: every,
        )
        |> result.map_error(Storage)
        |> albedo_sqlite.first(missing: NotFound)
    }
  })
}

pub fn delete(
  db: storage.Storage,
  session: String,
  id: Int,
) -> Result(Bool, String) {
  storage.query(db, ledger_sql.delete(db: _, id: id, session: session))
  |> result.map(fn(found) { !list.is_empty(found) })
}

/// Advance only the delivered occurrence, skipping missed intervals.
/// Returns False if another caller advanced or changed the occurrence.
pub fn advance_in(
  connection: sqlight.Connection,
  job: Job,
  time: Int,
) -> Result(Bool, String) {
  case job.every {
    None ->
      ledger_sql.complete_occurrence(
        db: connection,
        id: job.id,
        due_at: job.next_at,
        revision: job.revision,
      )
      |> result.map(fn(rows) { rows != [] })
    Some(seconds) -> {
      let elapsed = int.max(time - job.next_at, 0)
      let next = job.next_at + { elapsed / seconds + 1 } * seconds
      ledger_sql.advance_occurrence(
        db: connection,
        id: job.id,
        due_at: job.next_at,
        revision: job.revision,
        next_at: next,
      )
      |> result.map(fn(rows) { rows != [] })
    }
  }
}

pub fn to_json(job: Job) -> json.Json {
  json.object([
    #("id", json.int(job.id)),
    #("kind", json.string(job.kind)),
    #("prompt", json.string(job.prompt)),
    #("next_at", json.int(job.next_at)),
    #("every_seconds", json.nullable(job.every, json.int)),
  ])
}

pub fn find(db: storage.Storage, id: Int) -> Result(Job, Error) {
  storage.reading(db, ledger_sql.find(db: _, id: id))
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: NotFound)
}

pub fn page(
  db: storage.Storage,
  session: String,
  after: Int,
  limit: Int,
) -> Result(List(Job), String) {
  storage.reading(db, ledger_sql.page(
    db: _,
    session: session,
    after: after,
    limit: limit,
  ))
}

pub fn update_observed(
  db: storage.Storage,
  candidate: Job,
) -> Result(Job, Error) {
  use _ <- result.try(validate(
    candidate.kind,
    candidate.prompt,
    None,
    candidate.every,
  ))
  storage.query(db, ledger_sql.update_observed(
    db: _,
    kind: candidate.kind,
    prompt: candidate.prompt,
    next_at: candidate.next_at,
    every: candidate.every,
    id: candidate.id,
    revision: candidate.revision,
  ))
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: Changed)
}

pub fn delete_observed(
  db: storage.Storage,
  id: Int,
  revision: Int,
) -> Result(Job, Error) {
  storage.query(db, ledger_sql.delete_observed(
    db: _,
    id: id,
    revision: revision,
  ))
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: Changed)
}
