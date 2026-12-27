import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/transfer/moves/sql/activate.sql
pub fn activate(
  db db: sqlight.Connection,
  state state: String,
  target_session target_session: Option(String),
  target_home target_home: Option(String),
  lost lost: String,
  bindings bindings: String,
  updated_at updated_at: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE moves SET state=?,reason=NULL,bytes_done=bytes_total,target_session=?,target_home=?,lost=?,bindings=?,updated_at=? WHERE id=?",
    on: db,
    with: [
      sqlight.text(state),
      sqlight.nullable(sqlight.text, target_session),
      sqlight.nullable(sqlight.text, target_home),
      sqlight.text(lost),
      sqlight.text(bindings),
      sqlight.int(updated_at),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/add_sessions_moved.sql
pub fn add_sessions_moved(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/transfer/moves/sql/add_sessions_moved.sql",
      #("sessions", [#("moved", "ALTER TABLE sessions ADD COLUMN moved TEXT;")]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/transfer/moves/sql/advance.sql
pub fn advance(
  db db: sqlight.Connection,
  state state: String,
  sessions sessions: String,
  since since: Option(Int),
  updated_at updated_at: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE moves SET state=?,reason=NULL,sessions=?,since=?,updated_at=? WHERE id=?",
    on: db,
    with: [
      sqlight.text(state),
      sqlight.text(sessions),
      sqlight.nullable(sqlight.int, since),
      sqlight.int(updated_at),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/collect_all.sql
pub fn collect_all(
  db db: sqlight.Connection,
  checklist checklist: String,
  active active: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT target AS target FROM moves WHERE state IN (@checklist,@active)",
    on: db,
    with: [sqlight.text(checklist), sqlight.text(active)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/create_moves.sql
pub fn create_moves(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/transfer/moves/sql/create_moves.sql",
      "CREATE TABLE IF NOT EXISTS moves(id TEXT PRIMARY KEY,session TEXT NOT NULL,target TEXT NOT NULL,state TEXT NOT NULL CHECK(state IN ('checking','exporting','copying','activating','checklist','active','failed')),reason TEXT,error_code TEXT,error_detail TEXT,bytes_done INTEGER NOT NULL DEFAULT 0,bytes_total INTEGER NOT NULL DEFAULT 0,target_session TEXT,target_home TEXT,lost TEXT NOT NULL DEFAULT '[]',created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL);CREATE TABLE IF NOT EXISTS move_occurrences(move TEXT NOT NULL,kind TEXT NOT NULL,origin TEXT NOT NULL,key TEXT NOT NULL,PRIMARY KEY(move,kind,origin,key)) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/delete_session_move_occurrences.sql
pub fn delete_session_move_occurrences(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM move_occurrences WHERE move IN (SELECT id FROM moves WHERE session=@session AND state IN ('active','failed'))",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/delete_session_moves.sql
pub fn delete_session_moves(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM moves WHERE session=@session AND state IN ('active','failed')",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/fail.sql
pub fn fail(
  db db: sqlight.Connection,
  state state: String,
  error_code error_code: Option(String),
  error_detail error_detail: Option(String),
  updated_at updated_at: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE moves SET state=?,reason=NULL,error_code=?,error_detail=?,updated_at=? WHERE id=?",
    on: db,
    with: [
      sqlight.text(state),
      sqlight.nullable(sqlight.text, error_code),
      sqlight.nullable(sqlight.text, error_detail),
      sqlight.int(updated_at),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/finish_with.sql
pub fn finish_with(
  db db: sqlight.Connection,
  error_code error_code: Option(String),
  error_detail error_detail: Option(String),
  updated_at updated_at: Int,
  id id: String,
  state state: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE moves SET error_code=?,error_detail=?,updated_at=? WHERE id=? AND state=?",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, error_code),
      sqlight.nullable(sqlight.text, error_detail),
      sqlight.int(updated_at),
      sqlight.text(id),
      sqlight.text(state),
    ],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/finished.sql
pub fn finished(
  db db: sqlight.Connection,
  bindings bindings: String,
  updated_at updated_at: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE moves SET bindings=?,updated_at=? WHERE id=?",
    on: db,
    with: [sqlight.text(bindings), sqlight.int(updated_at), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/insert_move.sql
pub fn insert_move(
  db db: sqlight.Connection,
  id id: Option(String),
  session session: String,
  target target: String,
  state state: String,
  profiles profiles: String,
  created_at created_at: Int,
  updated_at updated_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO moves(id,session,target,state,profiles,created_at,updated_at) VALUES(?,?,?,?,?,?,?)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, id),
      sqlight.text(session),
      sqlight.text(target),
      sqlight.text(state),
      sqlight.text(profiles),
      sqlight.int(created_at),
      sqlight.int(updated_at),
    ],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/mark_moved.sql
pub fn mark_moved(
  db db: sqlight.Connection,
  moved moved: Option(String),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("UPDATE sessions SET moved=? WHERE id=?", on: db, with: [
    sqlight.nullable(sqlight.text, moved),
    sqlight.text(id),
  ])
}

/// Generated from src/albedo/records/transfer/moves/sql/mark_moved_query.sql
pub fn mark_moved_query(
  db db: sqlight.Connection,
  state state: String,
  updated_at updated_at: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE moves SET state=?,reason=NULL,error_code=NULL,error_detail=NULL,updated_at=? WHERE id=?",
    on: db,
    with: [sqlight.text(state), sqlight.int(updated_at), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/moved.sql
pub fn moved(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT moved AS moved FROM sessions WHERE id=? AND moved IS NOT NULL",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/note.sql
pub fn note(
  db db: sqlight.Connection,
  reason reason: Option(String),
  updated_at updated_at: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE moves SET reason=?,updated_at=? WHERE id=?",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, reason),
      sqlight.int(updated_at),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/occurrence_cutoff.sql
pub fn occurrence_cutoff(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE(since, created_at, 0) AS cutoff FROM moves WHERE id = @id",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/pending_checklist.sql
pub type PendingChecklistRow {
  PendingChecklistRow(id: String, target: String)
}

/// Generated from src/albedo/records/transfer/moves/sql/pending_checklist.sql
pub fn pending_checklist(
  db db: sqlight.Connection,
  checklist_state checklist_state: String,
  session session: String,
) -> Result(List(PendingChecklistRow), String) {
  albedo_sqlite.rows(
    "SELECT m.id AS id, m.target FROM moves m, json_each(m.sessions) s WHERE m.state = @checklist_state AND value = @session",
    on: db,
    with: [sqlight.text(checklist_state), sqlight.text(session)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use target <- decode.field(1, decode.string)
      decode.success(PendingChecklistRow(id:, target:))
    },
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/read_move.sql
pub type ReadMoveRow {
  ReadMoveRow(
    id: String,
    session: String,
    target: String,
    state: String,
    reason: Option(String),
    error_code: Option(String),
    error_detail: Option(String),
    bytes_done: Int,
    bytes_total: Int,
    target_session: Option(String),
    target_home: Option(String),
    lost: String,
    bindings: String,
    profiles: String,
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/read_move.sql
pub fn read_move(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(ReadMoveRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, session, target, state, reason, error_code, error_detail, bytes_done, bytes_total, target_session, target_home, lost, bindings, profiles FROM moves WHERE id = @id",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use session <- decode.field(1, decode.string)
      use target <- decode.field(2, decode.string)
      use state <- decode.field(3, decode.string)
      use reason <- decode.field(4, decode.optional(decode.string))
      use error_code <- decode.field(5, decode.optional(decode.string))
      use error_detail <- decode.field(6, decode.optional(decode.string))
      use bytes_done <- decode.field(7, decode.int)
      use bytes_total <- decode.field(8, decode.int)
      use target_session <- decode.field(9, decode.optional(decode.string))
      use target_home <- decode.field(10, decode.optional(decode.string))
      use lost <- decode.field(11, decode.string)
      use bindings <- decode.field(12, decode.string)
      use profiles <- decode.field(13, decode.string)
      decode.success(ReadMoveRow(
        id:,
        session:,
        target:,
        state:,
        reason:,
        error_code:,
        error_detail:,
        bytes_done:,
        bytes_total:,
        target_session:,
        target_home:,
        lost:,
        bindings:,
        profiles:,
      ))
    },
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/recent_event_letters.sql
pub fn recent_event_letters(
  db db: sqlight.Connection,
  since since: Int,
  sessions_json sessions_json: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM mail WHERE kind = 'event' AND created_at >= @since AND recipient IN (SELECT value FROM json_each(@sessions_json))",
    on: db,
    with: [sqlight.int(since), sqlight.text(sessions_json)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/record_relatives.sql
pub type RecordRelativesRow {
  RecordRelativesRow(
    session: String,
    member: String,
    relation: String,
    name: Option(String),
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/record_relatives.sql
pub fn record_relatives(
  db db: sqlight.Connection,
  param param: String,
) -> Result(List(RecordRelativesRow), String) {
  albedo_sqlite.rows(
    "SELECT f.session AS session, f.parent AS member, 'parent' AS relation, NULL AS name FROM session_family f WHERE f.session IN (SELECT value FROM json_each(?1)) AND f.parent NOT IN (SELECT value FROM json_each(?1)) UNION ALL SELECT f.parent,f.session,'child',f.name FROM session_family f WHERE f.parent IN (SELECT value FROM json_each(?1)) AND f.session NOT IN (SELECT value FROM json_each(?1)) UNION ALL SELECT m.session,s.session,'sibling',s.name FROM session_family m JOIN session_family s ON s.parent=m.parent AND s.session<>m.session WHERE m.session IN (SELECT value FROM json_each(?1)) AND s.session NOT IN (SELECT value FROM json_each(?1))",
    on: db,
    with: [sqlight.text(param)],
    expecting: {
      use session <- decode.field(0, decode.string)
      use member <- decode.field(1, decode.string)
      use relation <- decode.field(2, decode.string)
      use name <- decode.field(3, decode.optional(decode.string))
      decode.success(RecordRelativesRow(session:, member:, relation:, name:))
    },
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/record_schedule_fire.sql
pub fn record_schedule_fire(
  db db: sqlight.Connection,
  schedule_kind schedule_kind: String,
  origin origin: String,
  occurrence_key occurrence_key: String,
  session session: String,
  exporting_state exporting_state: String,
  copying_state copying_state: String,
  activating_state activating_state: String,
  checklist_state checklist_state: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO move_occurrences(move, kind, origin, key) SELECT m.id, @schedule_kind, @origin, @occurrence_key FROM moves m, json_each(m.sessions) s WHERE s.value = @session AND m.state IN (@exporting_state, @copying_state, @activating_state, @checklist_state)",
    on: db,
    with: [
      sqlight.text(schedule_kind),
      sqlight.text(origin),
      sqlight.text(occurrence_key),
      sqlight.text(session),
      sqlight.text(exporting_state),
      sqlight.text(copying_state),
      sqlight.text(activating_state),
      sqlight.text(checklist_state),
    ],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/recorded_schedules.sql
pub type RecordedSchedulesRow {
  RecordedSchedulesRow(origin: String, key: String)
}

/// Generated from src/albedo/records/transfer/moves/sql/recorded_schedules.sql
pub fn recorded_schedules(
  db db: sqlight.Connection,
  move move: String,
  schedule_kind schedule_kind: String,
) -> Result(List(RecordedSchedulesRow), String) {
  albedo_sqlite.rows(
    "SELECT origin, key FROM move_occurrences WHERE move = @move AND kind = @schedule_kind",
    on: db,
    with: [sqlight.text(move), sqlight.text(schedule_kind)],
    expecting: {
      use origin <- decode.field(0, decode.string)
      use key <- decode.field(1, decode.string)
      decode.success(RecordedSchedulesRow(origin:, key:))
    },
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/refuse_letter.sql
pub fn refuse_letter(
  db db: sqlight.Connection,
  delivered_at delivered_at: Option(Int),
  last_error last_error: Option(String),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail SET delivered_at=?,last_error=? WHERE id=? AND delivered_at IS NULL",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, delivered_at),
      sqlight.nullable(sqlight.text, last_error),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/related_sessions.sql
pub fn related_sessions(
  db db: sqlight.Connection,
  target target: String,
  checklist_state checklist_state: String,
  active_state active_state: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS related FROM moves m, json_each(m.sessions) s WHERE m.target = @target AND m.state IN (@checklist_state, @active_state) AND ( EXISTS (SELECT 1 FROM session_family f JOIN sessions o ON o.id = f.parent WHERE f.session = s.value AND o.moved IS NULL AND f.parent NOT IN (SELECT value FROM json_each(m.sessions))) OR EXISTS (SELECT 1 FROM session_family f JOIN sessions o ON o.id = f.session WHERE f.parent = s.value AND o.moved IS NULL AND f.session NOT IN (SELECT value FROM json_each(m.sessions))) OR EXISTS (SELECT 1 FROM mail l JOIN sessions o ON o.id = l.sender WHERE l.recipient = s.value AND o.moved IS NULL AND l.sender NOT IN (SELECT value FROM json_each(m.sessions))) ) LIMIT 1",
    on: db,
    with: [
      sqlight.text(target),
      sqlight.text(checklist_state),
      sqlight.text(active_state),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/resume.sql
pub fn resume(
  db db: sqlight.Connection,
  checklist checklist: String,
  active active: String,
  failed failed: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM moves WHERE state NOT IN (@checklist,@active,@failed)",
    on: db,
    with: [sqlight.text(checklist), sqlight.text(active), sqlight.text(failed)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/send.sql
pub fn send(
  db db: sqlight.Connection,
  bytes_done bytes_done: Int,
  updated_at updated_at: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE moves SET bytes_done=?,reason=NULL,updated_at=? WHERE id=?",
    on: db,
    with: [sqlight.int(bytes_done), sqlight.int(updated_at), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/sessions.sql
pub fn sessions(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT sessions FROM moves WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/set_state.sql
pub fn set_state(
  db db: sqlight.Connection,
  state state: String,
  updated_at updated_at: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE moves SET state=?,reason=NULL,updated_at=? WHERE id=?",
    on: db,
    with: [sqlight.text(state), sqlight.int(updated_at), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/start_copying.sql
pub fn start_copying(
  db db: sqlight.Connection,
  state state: String,
  bytes_total bytes_total: Int,
  bytes_done bytes_done: Int,
  updated_at updated_at: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE moves SET state=?,reason=NULL,bytes_total=?,bytes_done=?,updated_at=? WHERE id=?",
    on: db,
    with: [
      sqlight.text(state),
      sqlight.int(bytes_total),
      sqlight.int(bytes_done),
      sqlight.int(updated_at),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/start_query.sql
pub fn start_query(
  db db: sqlight.Connection,
  session session: String,
  active active: String,
  failed failed: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM moves WHERE session=@session AND state NOT IN (@active,@failed)",
    on: db,
    with: [sqlight.text(session), sqlight.text(active), sqlight.text(failed)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/moves/sql/upgrade_moves.sql
pub fn upgrade_moves(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/transfer/moves/sql/upgrade_moves.sql",
      #("moves", [
        #(
          "sessions",
          "ALTER TABLE moves ADD COLUMN sessions TEXT NOT NULL DEFAULT '[]';",
        ),
        #("since", "ALTER TABLE moves ADD COLUMN since INTEGER;"),
        #(
          "bindings",
          "ALTER TABLE moves ADD COLUMN bindings TEXT NOT NULL DEFAULT '[]';",
        ),
        #(
          "profiles",
          "ALTER TABLE moves ADD COLUMN profiles TEXT NOT NULL DEFAULT '{}';",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/transfer/moves/sql/wanted.sql
pub type WantedRow {
  WantedRow(id: String, provider: String, model: String)
}

/// Generated from src/albedo/records/transfer/moves/sql/wanted.sql
pub fn wanted(
  db db: sqlight.Connection,
  param param: String,
) -> Result(List(WantedRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, COALESCE(provider,'') AS provider, model AS model FROM sessions WHERE id IN (SELECT value FROM json_each(?))",
    on: db,
    with: [sqlight.text(param)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use provider <- decode.field(1, decode.string)
      use model <- decode.field(2, decode.string)
      decode.success(WantedRow(id:, provider:, model:))
    },
  )
}
