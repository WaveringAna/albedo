import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/history/history/sql/read_cut.sql
///   src/albedo/records/history/history/sql/read_prefix.sql
///   src/albedo/records/history/history/sql/read_tail.sql
pub type TranscriptRow {
  TranscriptRow(
    seq: Int,
    payload: BitArray,
    timestamp: Option(Int),
    row_kind: Option(String),
  )
}

fn transcript_row_decoder() -> decode.Decoder(TranscriptRow) {
  use seq <- decode.field(0, decode.int)
  use payload <- decode.field(1, decode.bit_array)
  use timestamp <- decode.field(2, decode.optional(decode.int))
  use row_kind <- decode.field(3, decode.optional(decode.string))
  decode.success(TranscriptRow(seq:, payload:, timestamp:, row_kind:))
}

/// Generated from src/albedo/records/history/history/sql/append_incomplete_results.sql
pub fn append_incomplete_results(
  db db: sqlight.Connection,
  session session: String,
  payload payload: BitArray,
  provider provider: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO transcript(session,payload,timestamp,provider,row_class) VALUES(?,?,NULL,?,'other')",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.blob(payload),
      sqlight.nullable(sqlight.text, provider),
    ],
  )
}

/// Generated from src/albedo/records/history/history/sql/append_input.sql
pub fn append_input(
  db db: sqlight.Connection,
  session session: String,
  payload payload: BitArray,
  timestamp timestamp: Option(Int),
  provider provider: Option(String),
  row_class row_class: Option(String),
  phase phase: Option(String),
  row_kind row_kind: Option(String),
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO transcript(session,payload,timestamp,provider,row_class,phase,row_kind,stamped) VALUES(@session,@payload,@timestamp,@provider,@row_class,@phase,@row_kind,1) RETURNING seq",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.blob(payload),
      sqlight.nullable(sqlight.int, timestamp),
      sqlight.nullable(sqlight.text, provider),
      sqlight.nullable(sqlight.text, row_class),
      sqlight.nullable(sqlight.text, phase),
      sqlight.nullable(sqlight.text, row_kind),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/history/history/sql/archive_rewound_session.sql
pub fn archive_rewound_session(
  db db: sqlight.Connection,
  title title: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET archived=1,title=? WHERE id=?",
    on: db,
    with: [sqlight.text(title), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/history/history/sql/copy_captured_trace.sql
pub fn copy_captured_trace(
  db db: sqlight.Connection,
  session session: String,
  cell_id cell_id: String,
  payload payload: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO transcript_traces(session,cell_id,payload) VALUES(?,?,?)",
    on: db,
    with: [sqlight.text(session), sqlight.text(cell_id), sqlight.text(payload)],
  )
}

/// Generated from src/albedo/records/history/history/sql/copy_continuation_markers.sql
pub fn copy_continuation_markers(
  db db: sqlight.Connection,
  branch branch: String,
  target_seq target_seq: Int,
  source source: String,
  source_seq source_seq: Int,
  checkpoint checkpoint: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO continuation_markers(operation_id,session,seq,payload,timestamp,turn_id) SELECT operation_id,@branch,@target_seq,payload,timestamp,turn_id FROM continuation_markers WHERE session=@source AND seq=@source_seq AND seq<@checkpoint ORDER BY rowid",
    on: db,
    with: [
      sqlight.text(branch),
      sqlight.int(target_seq),
      sqlight.text(source),
      sqlight.int(source_seq),
      sqlight.int(checkpoint),
    ],
  )
}

/// Generated from src/albedo/records/history/history/sql/copy_extension_selection.sql
pub fn copy_extension_selection(
  db db: sqlight.Connection,
  branch branch: String,
  source source: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_extensions(session,name,enabled) SELECT @branch,name,enabled FROM session_extensions WHERE session=@source",
    on: db,
    with: [sqlight.text(branch), sqlight.text(source)],
  )
}

/// Generated from src/albedo/records/history/history/sql/copy_prefix.sql
pub fn copy_prefix(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT seq FROM transcript WHERE session=? ORDER BY seq",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/history/history/sql/copy_selection.sql
pub fn copy_selection(
  db db: sqlight.Connection,
  param param: String,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_selection(session,kind,candidate,preference_key,enabled) SELECT ?,kind,candidate,preference_key,enabled FROM session_selection WHERE session=?",
    on: db,
    with: [sqlight.text(param), sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/history/sql/copy_submission_events.sql
pub fn copy_submission_events(
  db db: sqlight.Connection,
  branch branch: String,
  target_seq target_seq: Int,
  source source: String,
  source_seq source_seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO submission_events(session,seq,operation_id,payload) SELECT @branch,@target_seq,operation_id,payload FROM submission_events WHERE session=@source AND seq=@source_seq ORDER BY rowid",
    on: db,
    with: [
      sqlight.text(branch),
      sqlight.int(target_seq),
      sqlight.text(source),
      sqlight.int(source_seq),
    ],
  )
}

/// Generated from src/albedo/records/history/history/sql/copy_transcript.sql
pub fn copy_transcript(
  db db: sqlight.Connection,
  branch branch: String,
  source source: String,
  checkpoint checkpoint: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO transcript(session,payload,timestamp,provider,thought_ms,row_class,turn_id,phase,row_kind,stamped) SELECT @branch,payload,timestamp,COALESCE((SELECT r.to_name FROM session_profile_renames r WHERE r.session=t.session AND r.from_name=t.provider AND t.seq<=r.through_seq ORDER BY r.through_seq LIMIT 1),provider),thought_ms,row_class,turn_id,phase,row_kind,stamped FROM transcript t WHERE session=@source AND seq<=@checkpoint ORDER BY seq",
    on: db,
    with: [sqlight.text(branch), sqlight.text(source), sqlight.int(checkpoint)],
  )
}

/// Generated from src/albedo/records/history/history/sql/delete_call_index.sql
pub fn delete_call_index(
  db db: sqlight.Connection,
  session session: String,
  cut cut: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM transcript_calls WHERE session=@session AND seq>=CAST(@cut AS INTEGER)",
    on: db,
    with: [sqlight.text(session), sqlight.int(cut)],
  )
}

/// Generated from src/albedo/records/history/history/sql/delete_continuations_after_cut.sql
pub fn delete_continuations_after_cut(
  db db: sqlight.Connection,
  session session: String,
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM continuation_markers WHERE session=? AND seq>=?",
    on: db,
    with: [sqlight.text(session), sqlight.int(seq)],
  )
}

/// Generated from src/albedo/records/history/history/sql/delete_quarantine.sql
pub fn delete_quarantine(
  db db: sqlight.Connection,
  session session: String,
  cut cut: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM transcript_quarantine WHERE session=@session AND seq>=CAST(@cut AS INTEGER)",
    on: db,
    with: [sqlight.text(session), sqlight.int(cut)],
  )
}

/// Generated from src/albedo/records/history/history/sql/delete_side_questions.sql
pub fn delete_side_questions(
  db db: sqlight.Connection,
  session session: String,
  cut cut: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_side_questions WHERE session=@session AND checkpoint>=CAST(@cut AS INTEGER)",
    on: db,
    with: [sqlight.text(session), sqlight.int(cut)],
  )
}

/// Generated from src/albedo/records/history/history/sql/delete_submissions.sql
pub fn delete_submissions(
  db db: sqlight.Connection,
  session session: String,
  cut cut: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM submission_events WHERE session=@session AND seq>=CAST(@cut AS INTEGER)",
    on: db,
    with: [sqlight.text(session), sqlight.int(cut)],
  )
}

/// Generated from src/albedo/records/history/history/sql/delete_transcript.sql
pub fn delete_transcript(
  db db: sqlight.Connection,
  session session: String,
  cut cut: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM transcript WHERE session=@session AND seq>=CAST(@cut AS INTEGER)",
    on: db,
    with: [sqlight.text(session), sqlight.int(cut)],
  )
}

/// Generated from src/albedo/records/history/history/sql/detach_provider_requests.sql
pub fn detach_provider_requests(
  db db: sqlight.Connection,
  session session: String,
  cut cut: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE provider_requests SET seq=NULL WHERE session=@session AND seq>=CAST(@cut AS INTEGER)",
    on: db,
    with: [sqlight.text(session), sqlight.int(cut)],
  )
}

/// Generated from src/albedo/records/history/history/sql/detach_shell_commands.sql
pub fn detach_shell_commands(
  db db: sqlight.Connection,
  session session: String,
  cut cut: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE shell_commands SET history_seq=0,delivery='detached' WHERE session=@session AND history_seq>=CAST(@cut AS INTEGER)",
    on: db,
    with: [sqlight.text(session), sqlight.int(cut)],
  )
}

/// Generated from src/albedo/records/history/history/sql/fork_identified.sql
pub fn fork_identified(
  db db: sqlight.Connection,
  title title: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("UPDATE sessions SET title=? WHERE id=?", on: db, with: [
    sqlight.text(title),
    sqlight.text(id),
  ])
}

/// Generated from src/albedo/records/history/history/sql/insert_session.sql
pub fn insert_session(
  db db: sqlight.Connection,
  id id: Option(String),
  title title: String,
  cwd cwd: String,
  provider provider: Option(String),
  model model: String,
  protocol protocol: String,
  effort effort: Option(String),
  tier tier: Option(String),
  fast fast: Int,
  cyber_access cyber_access: Option(String),
  created_at created_at: Option(Int),
  activity_at activity_at: Option(Int),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO sessions(id,title,cwd,provider,model,protocol,effort,tier,fast,cyber_access,stage,activity_seq,last_assistant_at,created_at,activity_at) VALUES(@id,@title,@cwd,@provider,@model,@protocol,@effort,@tier,@fast,@cyber_access,'idle',(SELECT COALESCE(MAX(activity_seq),0)+1 FROM sessions),NULL,@created_at,@activity_at)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, id),
      sqlight.text(title),
      sqlight.text(cwd),
      sqlight.nullable(sqlight.text, provider),
      sqlight.text(model),
      sqlight.text(protocol),
      sqlight.nullable(sqlight.text, effort),
      sqlight.nullable(sqlight.text, tier),
      sqlight.int(fast),
      sqlight.nullable(sqlight.text, cyber_access),
      sqlight.nullable(sqlight.int, created_at),
      sqlight.nullable(sqlight.int, activity_at),
    ],
  )
}

/// Generated from src/albedo/records/history/history/sql/read_cut.sql
pub fn read_cut(
  db db: sqlight.Connection,
  session session: String,
  position position: Int,
) -> Result(List(TranscriptRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,payload,timestamp,row_kind FROM transcript WHERE session=@session AND seq=@position AND row_class='user'",
    on: db,
    with: [sqlight.text(session), sqlight.int(position)],
    expecting: transcript_row_decoder(),
  )
}

/// Generated from src/albedo/records/history/history/sql/read_prefix.sql
pub fn read_prefix(
  db db: sqlight.Connection,
  session session: String,
  position position: Int,
) -> Result(List(TranscriptRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,payload,timestamp,row_kind FROM transcript WHERE session=@session AND seq<=@position ORDER BY seq",
    on: db,
    with: [sqlight.text(session), sqlight.int(position)],
    expecting: transcript_row_decoder(),
  )
}

/// Generated from src/albedo/records/history/history/sql/read_tail.sql
pub fn read_tail(
  db db: sqlight.Connection,
  session session: String,
  position position: Int,
) -> Result(List(TranscriptRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,payload,timestamp,row_kind FROM transcript WHERE session=@session AND seq>=@position ORDER BY seq",
    on: db,
    with: [sqlight.text(session), sqlight.int(position)],
    expecting: transcript_row_decoder(),
  )
}

/// Generated from src/albedo/records/history/history/sql/remove_tail.sql
pub fn remove_tail(
  db db: sqlight.Connection,
  session session: String,
  cell_id cell_id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM transcript_traces WHERE session=? AND cell_id=?",
    on: db,
    with: [sqlight.text(session), sqlight.text(cell_id)],
  )
}

/// Generated from src/albedo/records/history/history/sql/rewind_in.sql
pub fn rewind_in(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(MAX(seq) AS INTEGER) AS last_seq FROM transcript WHERE session=?",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}
