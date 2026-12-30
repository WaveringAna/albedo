import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/history/conversation/sql/scan_after.sql
///   src/albedo/records/history/conversation/sql/scan_before.sql
pub type ScanRow {
  ScanRow(seq: Int, payload: BitArray, turn_id: Option(String))
}

fn scan_row_decoder() -> decode.Decoder(ScanRow) {
  use seq <- decode.field(0, decode.int)
  use payload <- decode.field(1, decode.bit_array)
  use turn_id <- decode.field(2, decode.optional(decode.string))
  decode.success(ScanRow(seq:, payload:, turn_id:))
}

/// Generated from src/albedo/records/history/conversation/sql/acknowledge_shells.sql
pub type AcknowledgeShellsRow {
  AcknowledgeShellsRow(id: String, payload: BitArray)
}

/// Generated from src/albedo/records/history/conversation/sql/acknowledge_shells.sql
pub fn acknowledge_shells(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(AcknowledgeShellsRow), String) {
  albedo_sqlite.rows(
    "SELECT c.id,CAST(t.body AS BLOB) AS payload FROM shell_commands c JOIN transcript_contents t ON t.seq=c.history_seq AND t.session=c.session WHERE c.session=? AND c.delivery='pending' AND c.history_seq>0 AND c.status!='running'",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(AcknowledgeShellsRow(id:, payload:))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/append_capability_update.sql
pub fn append_capability_update(
  db db: sqlight.Connection,
  session session: String,
  instructions instructions: String,
  instructions_packed instructions_packed: Option(BitArray),
  context context: BitArray,
  context_packed context_packed: Option(BitArray),
  head head: Option(Int),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO session_prompts(session,kind,instructions,instructions_packed,context,context_packed,head) VALUES(?,'pinned',?,?,?,?,?)",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(instructions),
      sqlight.nullable(sqlight.blob, instructions_packed),
      sqlight.blob(context),
      sqlight.nullable(sqlight.blob, context_packed),
      sqlight.nullable(sqlight.int, head),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/append_note_in.sql
pub fn append_note_in(
  db db: sqlight.Connection,
  session session: String,
  payload payload: BitArray,
  raw_bytes raw_bytes: Option(Int),
  timestamp timestamp: Option(Int),
  provider provider: Option(String),
  row_kind row_kind: Option(String),
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO transcript(session,payload,raw_bytes,timestamp,provider,row_class,row_kind,stamped) VALUES(?,?,?,?,?,'user',?,1) RETURNING seq",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.blob(payload),
      sqlight.nullable(sqlight.int, raw_bytes),
      sqlight.nullable(sqlight.int, timestamp),
      sqlight.nullable(sqlight.text, provider),
      sqlight.nullable(sqlight.text, row_kind),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/assign_provider.sql
pub fn assign_provider(
  db db: sqlight.Connection,
  provider provider: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET provider=? WHERE provider IS NULL OR provider=''",
    on: db,
    with: [sqlight.nullable(sqlight.text, provider)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/assign_session_provider.sql
pub fn assign_session_provider(
  db db: sqlight.Connection,
  provider provider: Option(String),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET provider=? WHERE id=? AND (provider IS NULL OR provider='')",
    on: db,
    with: [sqlight.nullable(sqlight.text, provider), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/capture_in.sql
pub type CaptureInRow {
  CaptureInRow(
    row_order: Int,
    high_water: Int,
    created: Option(Int),
    activity: Option(Int),
    revision: Int,
    continuation_high_water: Int,
    preview_text: String,
    transcript_count: Int,
    preview_truncated: Int,
  )
}

/// Generated from src/albedo/records/history/conversation/sql/capture_in.sql
pub fn capture_in(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(CaptureInRow), String) {
  albedo_sqlite.rows(
    "SELECT input_order AS row_order, CAST(COALESCE((SELECT MAX(seq) FROM transcript WHERE session=sessions.id),0) AS INTEGER) AS high_water, created_at AS created, activity_at AS activity, config_revision AS revision, CAST(COALESCE((SELECT MAX(rowid) FROM continuation_markers WHERE session=sessions.id),0) AS INTEGER) AS continuation_high_water, preview_text AS preview_text, COALESCE(transcript_count,0) AS transcript_count, preview_truncated AS preview_truncated FROM sessions WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use row_order <- decode.field(0, decode.int)
      use high_water <- decode.field(1, decode.int)
      use created <- decode.field(2, decode.optional(decode.int))
      use activity <- decode.field(3, decode.optional(decode.int))
      use revision <- decode.field(4, decode.int)
      use continuation_high_water <- decode.field(5, decode.int)
      use preview_text <- decode.field(6, decode.string)
      use transcript_count <- decode.field(7, decode.int)
      use preview_truncated <- decode.field(8, decode.int)
      decode.success(CaptureInRow(
        row_order:,
        high_water:,
        created:,
        activity:,
        revision:,
        continuation_high_water:,
        preview_text:,
        transcript_count:,
        preview_truncated:,
      ))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/captured_traces.sql
pub type CapturedTracesRow {
  CapturedTracesRow(cell_id: String, payload: String)
}

/// Generated from src/albedo/records/history/conversation/sql/captured_traces.sql
pub fn captured_traces(
  db db: sqlight.Connection,
  session session: String,
  cell_ids cell_ids: String,
) -> Result(List(CapturedTracesRow), String) {
  albedo_sqlite.rows(
    "SELECT cell_id,payload FROM transcript_traces WHERE session=@session AND cell_id IN (SELECT value FROM json_each(@cell_ids))",
    on: db,
    with: [sqlight.text(session), sqlight.text(cell_ids)],
    expecting: {
      use cell_id <- decode.field(0, decode.string)
      use payload <- decode.field(1, decode.string)
      decode.success(CapturedTracesRow(cell_id:, payload:))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/clear_pending_switch.sql
pub fn clear_pending_switch(
  db db: sqlight.Connection,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET pending_switch_caller=NULL,pending_switch_provider=NULL,pending_switch_model=NULL,pending_switch_effort_caller=NULL,pending_switch_effort=NULL,pending_switch_tier_caller=NULL,pending_switch_tier=NULL WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/clear_prompt_pin.sql
pub fn clear_prompt_pin(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_prompts WHERE session=? AND kind='pinned'",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/clear_usage.sql
pub fn clear_usage(
  db db: sqlight.Connection,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET usage_model=NULL,usage_recorded_at=NULL,usage_prompt_tokens=NULL,usage_completion_tokens=NULL,usage_cached_prompt_tokens=NULL,usage_cache_creation_tokens=NULL,usage_cache_write_5m_tokens=NULL,usage_cache_write_1h_tokens=NULL,usage_reasoning_tokens=NULL,usage_cache=NULL,usage_cache_miss_tokens=NULL,usage_cache_drift_tokens=NULL WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/commit_entry.sql
pub fn commit_entry(
  db db: sqlight.Connection,
  session session: String,
  payload payload: BitArray,
  raw_bytes raw_bytes: Option(Int),
  timestamp timestamp: Option(Int),
  provider provider: Option(String),
  thought_ms thought_ms: Option(Int),
  row_class row_class: Option(String),
  turn_id turn_id: Option(String),
  progress_call_id progress_call_id: Option(String),
  tool_title tool_title: Option(String),
  tool_failed tool_failed: Option(Int),
  phase phase: Option(String),
  produced_by produced_by: Option(Int),
  row_kind row_kind: Option(String),
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO transcript(session,payload,raw_bytes,timestamp,provider,thought_ms,row_class,turn_id,progress_call_id,tool_title,tool_failed,phase,produced_by,row_kind,stamped,calls_indexed,summary_indexed) VALUES(@session,@payload,@raw_bytes,@timestamp,@provider,@thought_ms,@row_class,@turn_id,@progress_call_id,@tool_title,@tool_failed,@phase,@produced_by,@row_kind,1,1,1) RETURNING seq",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.blob(payload),
      sqlight.nullable(sqlight.int, raw_bytes),
      sqlight.nullable(sqlight.int, timestamp),
      sqlight.nullable(sqlight.text, provider),
      sqlight.nullable(sqlight.int, thought_ms),
      sqlight.nullable(sqlight.text, row_class),
      sqlight.nullable(sqlight.text, turn_id),
      sqlight.nullable(sqlight.text, progress_call_id),
      sqlight.nullable(sqlight.text, tool_title),
      sqlight.nullable(sqlight.int, tool_failed),
      sqlight.nullable(sqlight.text, phase),
      sqlight.nullable(sqlight.int, produced_by),
      sqlight.nullable(sqlight.text, row_kind),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/commit_fits.sql
pub fn commit_fits(
  db db: sqlight.Connection,
  session session: String,
  payload payload: BitArray,
  timestamp timestamp: Option(Int),
  provider provider: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO transcript(session,payload,timestamp,provider,row_class,stamped) VALUES(?,?,?,?,'image_fit',1)",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.blob(payload),
      sqlight.nullable(sqlight.int, timestamp),
      sqlight.nullable(sqlight.text, provider),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/commit_with_letters.sql
pub fn commit_with_letters(
  db db: sqlight.Connection,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE((SELECT seq FROM sqlite_sequence WHERE name='transcript'),0)",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/continuation_sizes.sql
pub type ContinuationSizesRow {
  ContinuationSizesRow(marker_order: Int, bytes: Int)
}

/// Generated from src/albedo/records/history/conversation/sql/continuation_sizes.sql
pub fn continuation_sizes(
  db db: sqlight.Connection,
  session session: String,
  lower lower: Int,
  upper upper: Int,
  marker_after marker_after: Int,
  marker_upper marker_upper: Int,
  limit limit: Int,
) -> Result(List(ContinuationSizesRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(rowid AS INTEGER) AS marker_order, CAST(length(payload) AS INTEGER) AS bytes FROM continuation_markers WHERE session=@session AND seq>=@lower AND seq<=@upper AND rowid>CAST(@marker_after AS INTEGER) AND rowid<=CAST(@marker_upper AS INTEGER) ORDER BY rowid LIMIT @limit",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(lower),
      sqlight.int(upper),
      sqlight.int(marker_after),
      sqlight.int(marker_upper),
      sqlight.int(limit),
    ],
    expecting: {
      use marker_order <- decode.field(0, decode.int)
      use bytes <- decode.field(1, decode.int)
      decode.success(ContinuationSizesRow(marker_order:, bytes:))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/create_acp_identified.sql
pub fn create_acp_identified(
  db db: sqlight.Connection,
  acp_overlay_identities acp_overlay_identities: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET acp=1, acp_overlay_identities=? WHERE id=?",
    on: db,
    with: [sqlight.text(acp_overlay_identities), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/create_history_metadata.sql
pub fn create_history_metadata(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/history/conversation/sql/create_history_metadata.sql",
      "CREATE TABLE IF NOT EXISTS transcript_calls(session TEXT NOT NULL REFERENCES sessions(id),call_id TEXT NOT NULL,seq INTEGER NOT NULL REFERENCES transcript(seq),name TEXT NOT NULL,call_index INTEGER NOT NULL,arguments_bytes INTEGER NOT NULL,PRIMARY KEY(session,call_id,seq)); CREATE INDEX IF NOT EXISTS transcript_calls_position ON transcript_calls(session,seq); CREATE INDEX IF NOT EXISTS transcript_calls_seq ON transcript_calls(seq);\nCREATE TABLE IF NOT EXISTS transcript_traces(session TEXT NOT NULL REFERENCES sessions(id),cell_id TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(session,cell_id));\nCREATE TABLE IF NOT EXISTS transcript_quarantine(seq INTEGER PRIMARY KEY,session TEXT NOT NULL REFERENCES sessions(id),payload BLOB NOT NULL,healed_at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS transcript_quarantine_session ON transcript_quarantine(session);\nCREATE TABLE IF NOT EXISTS session_profile_renames(session TEXT NOT NULL REFERENCES sessions(id),from_name TEXT NOT NULL,to_name TEXT NOT NULL,through_seq INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS session_profile_renames_session ON session_profile_renames(session);\nCREATE TABLE IF NOT EXISTS session_prompts(session TEXT NOT NULL REFERENCES sessions(id),kind TEXT NOT NULL CHECK(kind IN ('known','pinned')),instructions TEXT NOT NULL,context BLOB NOT NULL,tools TEXT,head INTEGER,PRIMARY KEY(session,kind));\nCREATE TABLE IF NOT EXISTS session_profiles(session TEXT NOT NULL REFERENCES sessions(id),provider TEXT NOT NULL,PRIMARY KEY(session,provider)) WITHOUT ROWID; CREATE INDEX IF NOT EXISTS session_profiles_provider ON session_profiles(provider);\nCREATE TABLE IF NOT EXISTS session_side_questions(session TEXT PRIMARY KEY REFERENCES sessions(id),id TEXT NOT NULL,question TEXT NOT NULL,asked_at INTEGER NOT NULL,dismissed INTEGER NOT NULL DEFAULT 0 CHECK(dismissed IN (0,1)),status TEXT NOT NULL CHECK(status IN ('running','answered','failed','cancelled')),answer TEXT,checkpoint INTEGER,failure TEXT,continuation_status TEXT CHECK(continuation_status IN ('none','continuing','continued')),continuation_session TEXT);\nCREATE TABLE IF NOT EXISTS session_creation(session_id TEXT PRIMARY KEY,submitted TEXT,resolved TEXT,decided_at INTEGER,deleted_at INTEGER); CREATE INDEX IF NOT EXISTS session_creation_deleted ON session_creation(deleted_at) WHERE deleted_at IS NOT NULL;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/history/conversation/sql/create_session.sql
pub fn create_session(
  db db: sqlight.Connection,
  id id: Option(String),
  title title: String,
  cwd cwd: String,
  provider provider: Option(String),
  model model: String,
  protocol protocol: String,
  fast fast: Int,
  cyber_access cyber_access: Option(String),
  last_assistant_at last_assistant_at: Option(Int),
  effort effort: Option(String),
  tier tier: Option(String),
  created_at created_at: Option(Int),
  activity_at activity_at: Option(Int),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO sessions(id,title,cwd,provider,model,protocol,fast,cyber_access,activity_seq,last_assistant_at,effort,tier,created_at,activity_at) VALUES(@id,@title,@cwd,@provider,@model,@protocol,@fast,@cyber_access,(SELECT COALESCE(MAX(activity_seq),0)+1 FROM sessions),@last_assistant_at,@effort,@tier,@created_at,@activity_at)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, id),
      sqlight.text(title),
      sqlight.text(cwd),
      sqlight.nullable(sqlight.text, provider),
      sqlight.text(model),
      sqlight.text(protocol),
      sqlight.int(fast),
      sqlight.nullable(sqlight.text, cyber_access),
      sqlight.nullable(sqlight.int, last_assistant_at),
      sqlight.nullable(sqlight.text, effort),
      sqlight.nullable(sqlight.text, tier),
      sqlight.nullable(sqlight.int, created_at),
      sqlight.nullable(sqlight.int, activity_at),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/create_sessions_and_transcript.sql
pub fn create_sessions_and_transcript(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/history/conversation/sql/create_sessions_and_transcript.sql",
      "CREATE TABLE IF NOT EXISTS sessions(id TEXT PRIMARY KEY,title TEXT NOT NULL DEFAULT 'new session',cwd TEXT NOT NULL,model TEXT NOT NULL,protocol TEXT NOT NULL,stage TEXT NOT NULL DEFAULT 'idle',provider TEXT,fast INTEGER NOT NULL DEFAULT 0 CHECK(fast IN (0,1)),activity_seq INTEGER,last_assistant_at INTEGER,usage_model TEXT,usage_recorded_at INTEGER,usage_prompt_tokens INTEGER,usage_completion_tokens INTEGER,usage_cached_prompt_tokens INTEGER,usage_cache_creation_tokens INTEGER,effort TEXT); CREATE TABLE IF NOT EXISTS transcript(seq INTEGER PRIMARY KEY AUTOINCREMENT,session TEXT NOT NULL REFERENCES sessions(id),payload BLOB NOT NULL,timestamp INTEGER,provider TEXT,thought_ms INTEGER,row_class TEXT CHECK(row_class IN ('user','image_fit','other'))); CREATE INDEX IF NOT EXISTS transcript_session ON transcript(session,seq); CREATE INDEX IF NOT EXISTS transcript_images ON transcript(session,seq) WHERE instr(payload,CAST('stored_data' AS BLOB))>0;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/history/conversation/sql/creation_available_in.sql
pub type CreationAvailableInRow {
  CreationAvailableInRow(already_exists: Int, deleted: Int)
}

/// Generated from src/albedo/records/history/conversation/sql/creation_available_in.sql
pub fn creation_available_in(
  db db: sqlight.Connection,
  id id: String,
  session_id session_id: String,
) -> Result(List(CreationAvailableInRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS(SELECT 1 FROM sessions WHERE id=?) AS INTEGER) AS already_exists, CAST(EXISTS(SELECT 1 FROM session_creation WHERE session_id=? AND deleted_at IS NOT NULL) AS INTEGER) AS deleted",
    on: db,
    with: [sqlight.text(id), sqlight.text(session_id)],
    expecting: {
      use already_exists <- decode.field(0, decode.int)
      use deleted <- decode.field(1, decode.int)
      decode.success(CreationAvailableInRow(already_exists:, deleted:))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/creation_receipt.sql
pub type CreationReceiptRow {
  CreationReceiptRow(
    submitted: Option(String),
    resolved: Option(String),
    decided_at: Option(Int),
    deleted_at: Option(Int),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/creation_receipt.sql
pub fn creation_receipt(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(CreationReceiptRow), String) {
  albedo_sqlite.rows(
    "SELECT submitted, resolved, decided_at, deleted_at FROM session_creation WHERE session_id = @id",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use submitted <- decode.field(0, decode.optional(decode.string))
      use resolved <- decode.field(1, decode.optional(decode.string))
      use decided_at <- decode.field(2, decode.optional(decode.int))
      use deleted_at <- decode.field(3, decode.optional(decode.int))
      decode.success(CreationReceiptRow(
        submitted:,
        resolved:,
        decided_at:,
        deleted_at:,
      ))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/delete_claimed.sql
pub fn delete_claimed(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Option(String)), String) {
  albedo_sqlite.rows(
    "SELECT deletion_id FROM sessions WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.optional(decode.string), decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/delete_in.sql
pub fn delete_in(
  db db: sqlight.Connection,
  session_id session_id: Option(String),
  deleted_at deleted_at: Option(Int),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_creation(session_id,deleted_at) VALUES(?,?) ON CONFLICT(session_id) DO UPDATE SET deleted_at=excluded.deleted_at",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, session_id),
      sqlight.nullable(sqlight.int, deleted_at),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/delete_session_continuation_markers.sql
pub fn delete_session_continuation_markers(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM continuation_markers WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/delete_session_record.sql
pub fn delete_session_record(
  db db: sqlight.Connection,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM sessions WHERE id=?", on: db, with: [
    sqlight.text(id),
  ])
}

/// Generated from src/albedo/records/history/conversation/sql/delete_session_session_profile_renames.sql
pub fn delete_session_session_profile_renames(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_profile_renames WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/delete_session_session_profiles.sql
pub fn delete_session_session_profiles(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_profiles WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/delete_session_session_prompts.sql
pub fn delete_session_session_prompts(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_prompts WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/delete_session_session_side_questions.sql
pub fn delete_session_session_side_questions(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_side_questions WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/delete_session_transcript.sql
pub fn delete_session_transcript(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM transcript WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/delete_session_transcript_calls.sql
pub fn delete_session_transcript_calls(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM transcript_calls WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/delete_session_transcript_quarantine.sql
pub fn delete_session_transcript_quarantine(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM transcript_quarantine WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/delete_session_transcript_traces.sql
pub fn delete_session_transcript_traces(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM transcript_traces WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/earliest_answered_call.sql
pub fn earliest_answered_call(
  db db: sqlight.Connection,
  session session: String,
  call_ids call_ids: String,
) -> Result(List(Option(Int)), String) {
  albedo_sqlite.rows(
    "SELECT CAST(MIN(seq) AS INTEGER) AS position FROM (SELECT MAX(seq) AS seq FROM transcript_calls WHERE session=@session AND call_id IN (SELECT value FROM json_each(@call_ids)) GROUP BY call_id)",
    on: db,
    with: [sqlight.text(session), sqlight.text(call_ids)],
    expecting: decode.field(0, decode.optional(decode.int), decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/extend_prompt_warmth.sql
pub fn extend_prompt_warmth(
  db db: sqlight.Connection,
  until until: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET prompt_warm_until=@until WHERE id=@session AND (prompt_warm_until IS NULL OR prompt_warm_until<@until)",
    on: db,
    with: [sqlight.int(until), sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/finish_turn.sql
pub fn finish_turn(
  db db: sqlight.Connection,
  stage stage: String,
  activity_at activity_at: Option(Int),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET stage=?,activity_at=?,activity_seq=(SELECT COALESCE(MAX(activity_seq),0)+1 FROM sessions) WHERE id=?",
    on: db,
    with: [
      sqlight.text(stage),
      sqlight.nullable(sqlight.int, activity_at),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/fitted_from.sql
pub fn fitted_from(
  db db: sqlight.Connection,
  session session: String,
  first first: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS( SELECT 1 FROM transcript WHERE session = @session AND seq >= @first AND row_class = 'image_fit' ) AS INTEGER) AS fitted",
    on: db,
    with: [sqlight.text(session), sqlight.int(first)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/forget_prompt_warmth.sql
pub fn forget_prompt_warmth(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET prompt_warm_until=NULL WHERE id=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/history_page_directions.sql
pub type HistoryPageDirectionsRow {
  HistoryPageDirectionsRow(older: Int, newer: Int)
}

/// Generated from src/albedo/records/history/conversation/sql/history_page_directions.sql
pub fn history_page_directions(
  db db: sqlight.Connection,
  session session: String,
  first_seq first_seq: Int,
  snapshot_upper snapshot_upper: Int,
  last_seq last_seq: Int,
) -> Result(List(HistoryPageDirectionsRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS(SELECT 1 FROM transcript WHERE session=@session AND seq<@first_seq AND seq<=@snapshot_upper) AS INTEGER) AS older, CAST(EXISTS(SELECT 1 FROM transcript WHERE session=@session AND seq>@last_seq AND seq<=@snapshot_upper) AS INTEGER) AS newer",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(first_seq),
      sqlight.int(snapshot_upper),
      sqlight.int(last_seq),
    ],
    expecting: {
      use older <- decode.field(0, decode.int)
      use newer <- decode.field(1, decode.int)
      decode.success(HistoryPageDirectionsRow(older:, newer:))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/index_entry_in.sql
pub fn index_entry_in(
  db db: sqlight.Connection,
  session session: String,
  call_id call_id: String,
  seq seq: Int,
  name name: String,
  call_index call_index: Int,
  arguments_bytes arguments_bytes: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO transcript_calls(session,call_id,seq,name,call_index,arguments_bytes) VALUES(?,?,?,?,?,?)",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(call_id),
      sqlight.int(seq),
      sqlight.text(name),
      sqlight.int(call_index),
      sqlight.int(arguments_bytes),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/index_preview_in.sql
pub fn index_preview_in(
  db db: sqlight.Connection,
  preview_text preview_text: String,
  preview_truncated preview_truncated: Int,
  position position: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET preview_text=@preview_text,preview_truncated=@preview_truncated,preview_position=@position WHERE id=@session AND preview_position<@position",
    on: db,
    with: [
      sqlight.text(preview_text),
      sqlight.int(preview_truncated),
      sqlight.int(position),
      sqlight.text(session),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/index_session_activity.sql
pub fn index_session_activity(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "CREATE INDEX IF NOT EXISTS sessions_activity ON sessions(activity_seq DESC)",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/index_session_origin.sql
pub fn index_session_origin(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "CREATE INDEX IF NOT EXISTS sessions_started_by ON sessions(started_by) WHERE started_by IS NOT NULL",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/index_transcript_uploads.sql
pub fn index_transcript_uploads(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "CREATE INDEX IF NOT EXISTS transcript_uploads ON transcript(session,seq) WHERE row_class='user' AND instr(payload,CAST('user_image' AS BLOB))>0",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/initialise.sql
pub fn initialise(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET deletion_id=NULL WHERE deletion_id IS NOT NULL",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/insert_capability_update_entry.sql
pub fn insert_capability_update_entry(
  db db: sqlight.Connection,
  session session: String,
  payload payload: BitArray,
  raw_bytes raw_bytes: Option(Int),
  timestamp timestamp: Option(Int),
  row_kind row_kind: Option(String),
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO transcript(session,payload,raw_bytes,timestamp,row_class,row_kind,stamped) VALUES(?,?,?,?,'user',?,1) RETURNING seq",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.blob(payload),
      sqlight.nullable(sqlight.int, raw_bytes),
      sqlight.nullable(sqlight.int, timestamp),
      sqlight.nullable(sqlight.text, row_kind),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/install_transcript_tracking.sql
pub fn install_transcript_tracking(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/history/conversation/sql/install_transcript_tracking.sql",
      "CREATE TABLE IF NOT EXISTS transcript_links(since INTEGER NOT NULL);\nINSERT INTO transcript_links(since)\nSELECT (SELECT COALESCE(MAX(seq),0) FROM transcript)\nWHERE NOT EXISTS (SELECT 1 FROM transcript_links);\nCREATE INDEX IF NOT EXISTS transcript_unsent ON transcript(session,seq) WHERE first_sent_by IS NULL;\nUPDATE sessions SET transcript_count=(SELECT COUNT(*) FROM transcript WHERE session=sessions.id)\nWHERE transcript_count IS NULL;\nCREATE TRIGGER IF NOT EXISTS transcript_summary_insert AFTER INSERT ON transcript BEGIN UPDATE sessions SET transcript_count=COALESCE(transcript_count,0)+1 WHERE id=NEW.session; END; CREATE TRIGGER IF NOT EXISTS transcript_summary_delete AFTER DELETE ON transcript BEGIN UPDATE sessions SET transcript_count=transcript_count-1 WHERE id=OLD.session; END;\nDROP INDEX IF EXISTS transcript_calls_pending;\nDROP INDEX IF EXISTS transcript_summary_pending;\nCREATE INDEX IF NOT EXISTS transcript_entries_pending ON transcript(seq) WHERE calls_indexed=0 OR summary_indexed=0;\nCREATE TABLE IF NOT EXISTS transcript_rewrites(id INTEGER PRIMARY KEY AUTOINCREMENT, session TEXT NOT NULL, seq INTEGER NOT NULL);\nCREATE INDEX IF NOT EXISTS transcript_rewrites_position ON transcript_rewrites(session, seq);\nCREATE TRIGGER IF NOT EXISTS transcript_rewrite_update AFTER UPDATE OF session,seq,payload,timestamp,provider,thought_ms,phase,stamped,row_class ON transcript\nWHEN OLD.payload_id IS NOT NULL OR NEW.payload_id IS NULL BEGIN INSERT INTO transcript_rewrites(session,seq) VALUES(OLD.session,OLD.seq); INSERT INTO transcript_rewrites(session,seq) VALUES(NEW.session,NEW.seq); END;\nCREATE TRIGGER IF NOT EXISTS transcript_rewrite_delete AFTER DELETE ON transcript BEGIN INSERT INTO transcript_rewrites(session,seq) VALUES(OLD.session,OLD.seq); END;\nCREATE TRIGGER IF NOT EXISTS transcript_rewrite_insert AFTER INSERT ON transcript WHEN EXISTS(SELECT 1 FROM transcript WHERE session=NEW.session AND seq>NEW.seq) BEGIN INSERT INTO transcript_rewrites(session,seq) VALUES(NEW.session,NEW.seq); END;\nCREATE TRIGGER IF NOT EXISTS transcript_rewrites_forget AFTER DELETE ON sessions BEGIN DELETE FROM transcript_rewrites WHERE session=OLD.id; END;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/history/conversation/sql/interrupt_acp_turns.sql
pub fn interrupt_acp_turns(
  db db: sqlight.Connection,
  interrupted interrupted: String,
  model model: String,
  tool tool: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET stage=@interrupted WHERE acp=1 AND stage IN (@model,@tool)",
    on: db,
    with: [sqlight.text(interrupted), sqlight.text(model), sqlight.text(tool)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/interrupt_turn.sql
pub fn interrupt_turn(
  db db: sqlight.Connection,
  interrupted interrupted: String,
  session session: String,
  model model: String,
  tool tool: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET stage=@interrupted WHERE id=@session AND stage IN (@model,@tool)",
    on: db,
    with: [
      sqlight.text(interrupted),
      sqlight.text(session),
      sqlight.text(model),
      sqlight.text(tool),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/known_prompt.sql
pub type KnownPromptRow {
  KnownPromptRow(
    instructions: String,
    instructions_packed: Option(BitArray),
    context: BitArray,
    context_packed: Option(BitArray),
    tools: String,
  )
}

/// Generated from src/albedo/records/history/conversation/sql/known_prompt.sql
pub fn known_prompt(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(KnownPromptRow), String) {
  albedo_sqlite.rows(
    "SELECT instructions AS instructions, instructions_packed AS instructions_packed, context AS context, context_packed AS context_packed, tools AS tools FROM session_prompts WHERE session=? AND kind='known'",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use instructions <- decode.field(0, decode.string)
      use instructions_packed <- decode.field(
        1,
        decode.optional(decode.bit_array),
      )
      use context <- decode.field(2, decode.bit_array)
      use context_packed <- decode.field(3, decode.optional(decode.bit_array))
      use tools <- decode.field(4, decode.string)
      decode.success(KnownPromptRow(
        instructions:,
        instructions_packed:,
        context:,
        context_packed:,
        tools:,
      ))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/link_first_request.sql
pub fn link_first_request(
  db db: sqlight.Connection,
  request request: Int,
  session session: String,
  positions positions: String,
  turn turn: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript SET first_sent_by=@request WHERE session=@session AND seq>(SELECT since FROM transcript_links) AND first_sent_by IS NULL AND produced_by IS NOT CAST(@request AS INTEGER) AND (seq IN (SELECT value FROM json_each(@positions)) OR turn_id=@turn)",
    on: db,
    with: [
      sqlight.int(request),
      sqlight.text(session),
      sqlight.text(positions),
      sqlight.nullable(sqlight.text, turn),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/load_sources.sql
pub fn load_sources(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE(MAX(seq),-1) FROM transcript WHERE session=?",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/mark_entry_indexed.sql
pub fn mark_entry_indexed(
  db db: sqlight.Connection,
  seq seq: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript SET calls_indexed=1,summary_indexed=1 WHERE seq=? AND session=?",
    on: db,
    with: [sqlight.int(seq), sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/pending_entry_index.sql
pub type PendingEntryIndexRow {
  PendingEntryIndexRow(
    seq: Int,
    session: String,
    payload: BitArray,
    calls_indexed: Int,
    row_kind: Option(String),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/pending_entry_index.sql
pub fn pending_entry_index(
  db db: sqlight.Connection,
  limit limit: Int,
) -> Result(List(PendingEntryIndexRow), String) {
  albedo_sqlite.rows(
    "SELECT seq, session, CAST(body AS BLOB) AS payload, calls_indexed, row_kind FROM transcript_contents WHERE calls_indexed=0 OR summary_indexed=0 ORDER BY seq LIMIT @limit",
    on: db,
    with: [sqlight.int(limit)],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use session <- decode.field(1, decode.string)
      use payload <- decode.field(2, decode.bit_array)
      use calls_indexed <- decode.field(3, decode.int)
      use row_kind <- decode.field(4, decode.optional(decode.string))
      decode.success(PendingEntryIndexRow(
        seq:,
        session:,
        payload:,
        calls_indexed:,
        row_kind:,
      ))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/pending_shell_receipts.sql
pub type PendingShellReceiptsRow {
  PendingShellReceiptsRow(
    payload: BitArray,
    timestamp: Option(Int),
    stamped: Int,
  )
}

/// Generated from src/albedo/records/history/conversation/sql/pending_shell_receipts.sql
pub fn pending_shell_receipts(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(PendingShellReceiptsRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(t.body AS BLOB) AS payload,t.timestamp,t.stamped FROM shell_commands c JOIN transcript_contents t ON t.seq=c.history_seq AND t.session=c.session WHERE c.session=? AND c.delivery='pending' AND c.history_seq>0 AND c.status!='running'",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use payload <- decode.field(0, decode.bit_array)
      use timestamp <- decode.field(1, decode.optional(decode.int))
      use stamped <- decode.field(2, decode.int)
      decode.success(PendingShellReceiptsRow(payload:, timestamp:, stamped:))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/pending_switch.sql
pub type PendingSwitchRow {
  PendingSwitchRow(
    caller: Option(String),
    provider: Option(String),
    model: Option(String),
    effort_caller: Option(String),
    effort: Option(String),
    tier_caller: Option(String),
    tier: Option(String),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/pending_switch.sql
pub fn pending_switch(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(PendingSwitchRow), String) {
  albedo_sqlite.rows(
    "SELECT pending_switch_caller AS caller, pending_switch_provider AS provider, pending_switch_model AS model, pending_switch_effort_caller AS effort_caller, pending_switch_effort AS effort, pending_switch_tier_caller AS tier_caller, pending_switch_tier AS tier FROM sessions WHERE id=? AND COALESCE(pending_switch_caller,pending_switch_effort_caller,pending_switch_tier_caller) IS NOT NULL",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use caller <- decode.field(0, decode.optional(decode.string))
      use provider <- decode.field(1, decode.optional(decode.string))
      use model <- decode.field(2, decode.optional(decode.string))
      use effort_caller <- decode.field(3, decode.optional(decode.string))
      use effort <- decode.field(4, decode.optional(decode.string))
      use tier_caller <- decode.field(5, decode.optional(decode.string))
      use tier <- decode.field(6, decode.optional(decode.string))
      decode.success(PendingSwitchRow(
        caller:,
        provider:,
        model:,
        effort_caller:,
        effort:,
        tier_caller:,
        tier:,
      ))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/prefix_revision.sql
pub fn prefix_revision(
  db db: sqlight.Connection,
  session session: String,
  cut cut: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(COALESCE(MAX(id), 0) AS INTEGER) AS revision FROM transcript_rewrites WHERE session = @session AND seq < @cut",
    on: db,
    with: [sqlight.text(session), sqlight.int(cut)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/prepared_head.sql
pub fn prepared_head(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT prepared_head AS prepared_head FROM sessions WHERE id=? AND prepared_head IS NOT NULL",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/profile_renames.sql
pub type ProfileRenamesRow {
  ProfileRenamesRow(from_name: String, to_name: String, through_seq: Int)
}

/// Generated from src/albedo/records/history/conversation/sql/profile_renames.sql
pub fn profile_renames(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ProfileRenamesRow), String) {
  albedo_sqlite.rows(
    "SELECT from_name,to_name,through_seq FROM session_profile_renames WHERE session=? ORDER BY through_seq",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use from_name <- decode.field(0, decode.string)
      use to_name <- decode.field(1, decode.string)
      use through_seq <- decode.field(2, decode.int)
      decode.success(ProfileRenamesRow(from_name:, to_name:, through_seq:))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/prompt_pin.sql
pub type PromptPinRow {
  PromptPinRow(
    instructions: Option(String),
    instructions_packed: Option(BitArray),
    context: Option(BitArray),
    context_packed: Option(BitArray),
    head: Int,
  )
}

/// Generated from src/albedo/records/history/conversation/sql/prompt_pin.sql
pub fn prompt_pin(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(PromptPinRow), String) {
  albedo_sqlite.rows(
    "SELECT p.instructions AS instructions, p.instructions_packed AS instructions_packed, p.context AS context, p.context_packed AS context_packed, COALESCE(p.head, 0) AS head FROM sessions s LEFT JOIN session_prompts p ON p.session=s.id AND p.kind='pinned' WHERE s.id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use instructions <- decode.field(0, decode.optional(decode.string))
      use instructions_packed <- decode.field(
        1,
        decode.optional(decode.bit_array),
      )
      use context <- decode.field(2, decode.optional(decode.bit_array))
      use context_packed <- decode.field(3, decode.optional(decode.bit_array))
      use head <- decode.field(4, decode.int)
      decode.success(PromptPinRow(
        instructions:,
        instructions_packed:,
        context:,
        context_packed:,
        head:,
      ))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/prompt_warm_until.sql
pub fn prompt_warm_until(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Option(Int)), String) {
  albedo_sqlite.rows(
    "SELECT prompt_warm_until FROM sessions WHERE id=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.optional(decode.int), decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/prune_creation.sql
pub fn prune_creation(
  db db: sqlight.Connection,
  deleted_at deleted_at: Int,
  limit limit: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_creation WHERE session_id IN (SELECT session_id FROM session_creation WHERE deleted_at IS NOT NULL AND deleted_at<? ORDER BY deleted_at LIMIT @limit)",
    on: db,
    with: [sqlight.int(deleted_at), sqlight.int(limit)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/record_creation_in.sql
pub fn record_creation_in(
  db db: sqlight.Connection,
  session_id session_id: Option(String),
  submitted submitted: Option(String),
  resolved resolved: Option(String),
  decided_at decided_at: Option(Int),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_creation(session_id,submitted,resolved,decided_at) VALUES(?,?,?,?)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, session_id),
      sqlight.nullable(sqlight.text, submitted),
      sqlight.nullable(sqlight.text, resolved),
      sqlight.nullable(sqlight.int, decided_at),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/record_peer_origin.sql
pub fn record_peer_origin(
  db db: sqlight.Connection,
  role role: String,
  caller caller: Option(String),
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET role=@role,started_by=@caller WHERE id=@session",
    on: db,
    with: [
      sqlight.text(role),
      sqlight.nullable(sqlight.text, caller),
      sqlight.text(session),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/record_profile_rename.sql
pub fn record_profile_rename(
  db db: sqlight.Connection,
  from_name from_name: String,
  to_name to_name: String,
  provider provider: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_profile_renames(session,from_name,to_name,through_seq) SELECT session,?,?,(SELECT COALESCE(MAX(seq),0) FROM transcript) FROM session_profiles WHERE provider=?",
    on: db,
    with: [
      sqlight.text(from_name),
      sqlight.text(to_name),
      sqlight.text(provider),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/record_usage_in.sql
pub fn record_usage_in(
  db db: sqlight.Connection,
  usage_model usage_model: Option(String),
  usage_recorded_at usage_recorded_at: Option(Int),
  usage_prompt_tokens usage_prompt_tokens: Option(Int),
  usage_completion_tokens usage_completion_tokens: Option(Int),
  usage_cached_prompt_tokens usage_cached_prompt_tokens: Option(Int),
  usage_cache_creation_tokens usage_cache_creation_tokens: Option(Int),
  usage_cache_write_5m_tokens usage_cache_write_5m_tokens: Option(Int),
  usage_cache_write_1h_tokens usage_cache_write_1h_tokens: Option(Int),
  usage_reasoning_tokens usage_reasoning_tokens: Option(Int),
  usage_cache usage_cache: Option(String),
  usage_cache_miss_tokens usage_cache_miss_tokens: Option(Int),
  usage_cache_drift_tokens usage_cache_drift_tokens: Option(Int),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET usage_model=?,usage_recorded_at=?,usage_prompt_tokens=?,usage_completion_tokens=?,usage_cached_prompt_tokens=?,usage_cache_creation_tokens=?,usage_cache_write_5m_tokens=?,usage_cache_write_1h_tokens=?,usage_reasoning_tokens=?,usage_cache=?,usage_cache_miss_tokens=?,usage_cache_drift_tokens=? WHERE id=?",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, usage_model),
      sqlight.nullable(sqlight.int, usage_recorded_at),
      sqlight.nullable(sqlight.int, usage_prompt_tokens),
      sqlight.nullable(sqlight.int, usage_completion_tokens),
      sqlight.nullable(sqlight.int, usage_cached_prompt_tokens),
      sqlight.nullable(sqlight.int, usage_cache_creation_tokens),
      sqlight.nullable(sqlight.int, usage_cache_write_5m_tokens),
      sqlight.nullable(sqlight.int, usage_cache_write_1h_tokens),
      sqlight.nullable(sqlight.int, usage_reasoning_tokens),
      sqlight.nullable(sqlight.text, usage_cache),
      sqlight.nullable(sqlight.int, usage_cache_miss_tokens),
      sqlight.nullable(sqlight.int, usage_cache_drift_tokens),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/recover_title_and_activity.sql
pub fn recover_title_and_activity(
  db db: sqlight.Connection,
  title title: String,
  last_seq last_seq: Option(Int),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET title=@title, activity_seq=COALESCE(activity_seq,@last_seq) WHERE id=@id",
    on: db,
    with: [
      sqlight.text(title),
      sqlight.nullable(sqlight.int, last_seq),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/recovery_title_entries.sql
pub type RecoveryTitleEntriesRow {
  RecoveryTitleEntriesRow(payload: BitArray, row_kind: Option(String))
}

/// Generated from src/albedo/records/history/conversation/sql/recovery_title_entries.sql
pub fn recovery_title_entries(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(RecoveryTitleEntriesRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(body AS BLOB) AS payload, row_kind FROM transcript_contents WHERE session=@session ORDER BY seq",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use payload <- decode.field(0, decode.bit_array)
      use row_kind <- decode.field(1, decode.optional(decode.string))
      decode.success(RecoveryTitleEntriesRow(payload:, row_kind:))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/redirect_profile_renames.sql
pub fn redirect_profile_renames(
  db db: sqlight.Connection,
  to_name to_name: String,
  to_name_2 to_name_2: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE session_profile_renames SET to_name=? WHERE to_name=?",
    on: db,
    with: [sqlight.text(to_name), sqlight.text(to_name_2)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/remember_prompt.sql
pub fn remember_prompt(
  db db: sqlight.Connection,
  id id: String,
  instructions instructions: String,
  instructions_packed instructions_packed: Option(BitArray),
  context context: BitArray,
  context_packed context_packed: Option(BitArray),
  tools tools: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_prompts(session,kind,instructions,instructions_packed,context,context_packed,tools) SELECT @id,'known',@instructions,@instructions_packed,@context,@context_packed,@tools WHERE EXISTS(SELECT 1 FROM sessions WHERE id=@id) ON CONFLICT(session,kind) DO UPDATE SET instructions=excluded.instructions,instructions_packed=excluded.instructions_packed,context=excluded.context,context_packed=excluded.context_packed,tools=excluded.tools WHERE instructions IS NOT excluded.instructions OR instructions_packed IS NOT excluded.instructions_packed OR context IS NOT excluded.context OR context_packed IS NOT excluded.context_packed OR tools IS NOT excluded.tools",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.text(instructions),
      sqlight.nullable(sqlight.blob, instructions_packed),
      sqlight.blob(context),
      sqlight.nullable(sqlight.blob, context_packed),
      sqlight.text(tools),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/rename_session_provider.sql
pub fn rename_session_provider(
  db db: sqlight.Connection,
  provider provider: Option(String),
  provider_2 provider_2: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET provider=?,config_revision=config_revision+1 WHERE provider=?",
    on: db,
    with: [sqlight.nullable(sqlight.text, provider), sqlight.text(provider_2)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/replace_moved_row.sql
pub fn replace_moved_row(
  db db: sqlight.Connection,
  payload payload: BitArray,
  raw_bytes raw_bytes: Option(Int),
  timestamp timestamp: Option(Int),
  provider provider: Option(String),
  thought_ms thought_ms: Option(Int),
  row_class row_class: Option(String),
  turn_id turn_id: Option(String),
  calls_indexed calls_indexed: Int,
  summary_indexed summary_indexed: Int,
  phase phase: Option(String),
  stamped stamped: Int,
  row_kind row_kind: Option(String),
  session session: String,
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript SET payload_id=NULL,payload=@payload,raw_bytes=@raw_bytes,timestamp=@timestamp,provider=@provider,thought_ms=@thought_ms,row_class=@row_class,turn_id=@turn_id,calls_indexed=@calls_indexed,summary_indexed=@summary_indexed,phase=@phase,stamped=@stamped,row_kind=@row_kind WHERE session=@session AND seq=@seq",
    on: db,
    with: [
      sqlight.blob(payload),
      sqlight.nullable(sqlight.int, raw_bytes),
      sqlight.nullable(sqlight.int, timestamp),
      sqlight.nullable(sqlight.text, provider),
      sqlight.nullable(sqlight.int, thought_ms),
      sqlight.nullable(sqlight.text, row_class),
      sqlight.nullable(sqlight.text, turn_id),
      sqlight.int(calls_indexed),
      sqlight.int(summary_indexed),
      sqlight.nullable(sqlight.text, phase),
      sqlight.int(stamped),
      sqlight.nullable(sqlight.text, row_kind),
      sqlight.text(session),
      sqlight.int(seq),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/reset_preview_in.sql
pub fn reset_preview_in(
  db db: sqlight.Connection,
  preview_text preview_text: String,
  preview_truncated preview_truncated: Int,
  preview_position preview_position: Int,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET preview_text=?,preview_truncated=?,preview_position=? WHERE id=?",
    on: db,
    with: [
      sqlight.text(preview_text),
      sqlight.int(preview_truncated),
      sqlight.int(preview_position),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/save_pending_switch.sql
pub fn save_pending_switch(
  db db: sqlight.Connection,
  pending_switch_caller pending_switch_caller: Option(String),
  pending_switch_provider pending_switch_provider: Option(String),
  pending_switch_model pending_switch_model: Option(String),
  pending_switch_effort_caller pending_switch_effort_caller: Option(String),
  pending_switch_effort pending_switch_effort: Option(String),
  pending_switch_tier_caller pending_switch_tier_caller: Option(String),
  pending_switch_tier pending_switch_tier: Option(String),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET pending_switch_caller=?,pending_switch_provider=?,pending_switch_model=?,pending_switch_effort_caller=?,pending_switch_effort=?,pending_switch_tier_caller=?,pending_switch_tier=? WHERE id=?",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, pending_switch_caller),
      sqlight.nullable(sqlight.text, pending_switch_provider),
      sqlight.nullable(sqlight.text, pending_switch_model),
      sqlight.nullable(sqlight.text, pending_switch_effort_caller),
      sqlight.nullable(sqlight.text, pending_switch_effort),
      sqlight.nullable(sqlight.text, pending_switch_tier_caller),
      sqlight.nullable(sqlight.text, pending_switch_tier),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/save_prepared_head.sql
pub fn save_prepared_head(
  db db: sqlight.Connection,
  prepared_head prepared_head: Option(Int),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET prepared_head=? WHERE id=?",
    on: db,
    with: [sqlight.nullable(sqlight.int, prepared_head), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/scan_after.sql
pub fn scan_after(
  db db: sqlight.Connection,
  session session: String,
  boundary boundary: Int,
  page_size page_size: Int,
) -> Result(List(ScanRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,CAST(body AS BLOB) AS payload,turn_id FROM transcript_contents WHERE session=@session AND seq>@boundary AND (row_class IS NULL OR row_class='other') ORDER BY seq ASC LIMIT @page_size",
    on: db,
    with: [sqlight.text(session), sqlight.int(boundary), sqlight.int(page_size)],
    expecting: scan_row_decoder(),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/scan_before.sql
pub fn scan_before(
  db db: sqlight.Connection,
  session session: String,
  boundary boundary: Int,
  page_size page_size: Int,
) -> Result(List(ScanRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,CAST(body AS BLOB) AS payload,turn_id FROM transcript_contents WHERE session=@session AND seq<@boundary AND (row_class IS NULL OR row_class='other') ORDER BY seq DESC LIMIT @page_size",
    on: db,
    with: [sqlight.text(session), sqlight.int(boundary), sqlight.int(page_size)],
    expecting: scan_row_decoder(),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/session_activity.sql
pub type SessionActivityRow {
  SessionActivityRow(id: String, activity: Int)
}

/// Generated from src/albedo/records/history/conversation/sql/session_activity.sql
pub fn session_activity(
  db db: sqlight.Connection,
  importing importing: String,
) -> Result(List(SessionActivityRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, COALESCE(activity_at,created_at,0) AS activity FROM sessions WHERE stage != @importing",
    on: db,
    with: [sqlight.text(importing)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use activity <- decode.field(1, decode.int)
      decode.success(SessionActivityRow(id:, activity:))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/session_usage.sql
pub type SessionUsageRow {
  SessionUsageRow(
    usage_model: Option(String),
    usage_recorded_at: Option(Int),
    usage_prompt_tokens: Option(Int),
    usage_completion_tokens: Option(Int),
    usage_cached_prompt_tokens: Option(Int),
    usage_cache_creation_tokens: Option(Int),
    usage_cache_write_5m_tokens: Option(Int),
    usage_cache_write_1h_tokens: Option(Int),
    usage_reasoning_tokens: Option(Int),
    usage_cache: Option(String),
    usage_cache_miss_tokens: Option(Int),
    usage_cache_drift_tokens: Option(Int),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/session_usage.sql
pub fn session_usage(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(SessionUsageRow), String) {
  albedo_sqlite.rows(
    "SELECT usage_model,usage_recorded_at,usage_prompt_tokens,usage_completion_tokens,usage_cached_prompt_tokens,usage_cache_creation_tokens,usage_cache_write_5m_tokens,usage_cache_write_1h_tokens,usage_reasoning_tokens,usage_cache,usage_cache_miss_tokens,usage_cache_drift_tokens FROM sessions WHERE id=@id",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use usage_model <- decode.field(0, decode.optional(decode.string))
      use usage_recorded_at <- decode.field(1, decode.optional(decode.int))
      use usage_prompt_tokens <- decode.field(2, decode.optional(decode.int))
      use usage_completion_tokens <- decode.field(
        3,
        decode.optional(decode.int),
      )
      use usage_cached_prompt_tokens <- decode.field(
        4,
        decode.optional(decode.int),
      )
      use usage_cache_creation_tokens <- decode.field(
        5,
        decode.optional(decode.int),
      )
      use usage_cache_write_5m_tokens <- decode.field(
        6,
        decode.optional(decode.int),
      )
      use usage_cache_write_1h_tokens <- decode.field(
        7,
        decode.optional(decode.int),
      )
      use usage_reasoning_tokens <- decode.field(8, decode.optional(decode.int))
      use usage_cache <- decode.field(9, decode.optional(decode.string))
      use usage_cache_miss_tokens <- decode.field(
        10,
        decode.optional(decode.int),
      )
      use usage_cache_drift_tokens <- decode.field(
        11,
        decode.optional(decode.int),
      )
      decode.success(SessionUsageRow(
        usage_model:,
        usage_recorded_at:,
        usage_prompt_tokens:,
        usage_completion_tokens:,
        usage_cached_prompt_tokens:,
        usage_cache_creation_tokens:,
        usage_cache_write_5m_tokens:,
        usage_cache_write_1h_tokens:,
        usage_reasoning_tokens:,
        usage_cache:,
        usage_cache_miss_tokens:,
        usage_cache_drift_tokens:,
      ))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/sessions_to_recover.sql
pub type SessionsToRecoverRow {
  SessionsToRecoverRow(id: String, saved_title: String, saved_activity: Int)
}

/// Generated from src/albedo/records/history/conversation/sql/sessions_to_recover.sql
pub fn sessions_to_recover(
  db db: sqlight.Connection,
) -> Result(List(SessionsToRecoverRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, COALESCE(title,'') AS saved_title, COALESCE(activity_seq,-1) AS saved_activity FROM sessions WHERE activity_seq IS NULL OR title IS NULL OR title=''",
    on: db,
    with: [],
    expecting: {
      use id <- decode.field(0, decode.string)
      use saved_title <- decode.field(1, decode.string)
      use saved_activity <- decode.field(2, decode.int)
      decode.success(SessionsToRecoverRow(id:, saved_title:, saved_activity:))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/set_acp_identities.sql
pub fn set_acp_identities(
  db db: sqlight.Connection,
  acp_overlay_identities acp_overlay_identities: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET acp_overlay_identities=? WHERE id=? AND acp=1",
    on: db,
    with: [sqlight.text(acp_overlay_identities), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/set_created_session_name.sql
pub fn set_created_session_name(
  db db: sqlight.Connection,
  name name: Option(String),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET name=?,config_revision=config_revision+1 WHERE id=?",
    on: db,
    with: [sqlight.nullable(sqlight.text, name), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/set_model_title_in.sql
pub fn set_model_title_in(
  db db: sqlight.Connection,
  title title: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET title=?,title_by_model=1 WHERE id=?",
    on: db,
    with: [sqlight.text(title), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/settle_since_in.sql
pub type SettleSinceInRow {
  SettleSinceInRow(seq: Int, payload: BitArray, row_class: Option(String))
}

/// Generated from src/albedo/records/history/conversation/sql/settle_since_in.sql
pub fn settle_since_in(
  db db: sqlight.Connection,
  session session: String,
  seq seq: Int,
) -> Result(List(SettleSinceInRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,CAST(body AS BLOB) AS payload,row_class FROM transcript_contents WHERE session=@session AND seq>=@seq ORDER BY seq",
    on: db,
    with: [sqlight.text(session), sqlight.int(seq)],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use payload <- decode.field(1, decode.bit_array)
      use row_class <- decode.field(2, decode.optional(decode.string))
      decode.success(SettleSinceInRow(seq:, payload:, row_class:))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/title_by_model_in.sql
pub fn title_by_model_in(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT title_by_model FROM sessions WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/tool_result_associations.sql
pub type ToolResultAssociationsRow {
  ToolResultAssociationsRow(
    result_position: Int,
    call_id: String,
    name: String,
    call_position: Int,
    arguments_bytes: Int,
    call_index: Int,
    payload: Option(BitArray),
    progress_call_id: Option(String),
    tool_title: Option(String),
    failed: Int,
    started_at: Option(Int),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/tool_result_associations.sql
pub fn tool_result_associations(
  db db: sqlight.Connection,
  wanted wanted: String,
  session session: String,
  max_inline_bytes max_inline_bytes: Int,
) -> Result(List(ToolResultAssociationsRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(wanted.position AS INTEGER) AS result_position, c.call_id, c.name, c.seq AS call_position, c.arguments_bytes, c.call_index, CAST(body.body AS BLOB) AS payload, r.progress_call_id AS progress_call_id, r.tool_title AS tool_title, COALESCE(r.tool_failed,0) AS failed, t.timestamp AS started_at FROM ( SELECT json_extract(value,'$[0]') AS position, json_extract(value,'$[1]') AS call_id FROM json_each(@wanted) ) wanted LEFT JOIN transcript r ON r.seq=wanted.position JOIN transcript_calls c ON c.session=@session AND c.call_id=wanted.call_id AND c.seq=(SELECT MAX(seq) FROM transcript_calls WHERE session=c.session AND call_id=c.call_id AND seq<wanted.position) JOIN transcript t ON t.seq=c.seq LEFT JOIN transcript_contents body ON body.seq=t.seq AND COALESCE(t.raw_bytes,length(t.payload))<=@max_inline_bytes ORDER BY wanted.position",
    on: db,
    with: [
      sqlight.text(wanted),
      sqlight.text(session),
      sqlight.int(max_inline_bytes),
    ],
    expecting: {
      use result_position <- decode.field(0, decode.int)
      use call_id <- decode.field(1, decode.string)
      use name <- decode.field(2, decode.string)
      use call_position <- decode.field(3, decode.int)
      use arguments_bytes <- decode.field(4, decode.int)
      use call_index <- decode.field(5, decode.int)
      use payload <- decode.field(6, decode.optional(decode.bit_array))
      use progress_call_id <- decode.field(7, decode.optional(decode.string))
      use tool_title <- decode.field(8, decode.optional(decode.string))
      use failed <- decode.field(9, decode.int)
      use started_at <- decode.field(10, decode.optional(decode.int))
      decode.success(ToolResultAssociationsRow(
        result_position:,
        call_id:,
        name:,
        call_position:,
        arguments_bytes:,
        call_index:,
        payload:,
        progress_call_id:,
        tool_title:,
        failed:,
        started_at:,
      ))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/sql/track_rewritten_rows.sql
pub fn track_rewritten_rows(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/history/conversation/sql/track_rewritten_rows.sql",
      "CREATE TRIGGER IF NOT EXISTS transcript_rewrite_update AFTER UPDATE OF session,seq,payload,timestamp,provider,thought_ms,phase,stamped,row_class ON transcript\nWHEN OLD.payload_id IS NOT NULL OR NEW.payload_id IS NULL BEGIN INSERT INTO transcript_rewrites(session,seq) VALUES(OLD.session,OLD.seq); INSERT INTO transcript_rewrites(session,seq) VALUES(NEW.session,NEW.seq); END;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/history/conversation/sql/transcript_head.sql
pub fn transcript_head(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE(MAX(seq),0) FROM transcript WHERE session=?",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/unanswered_calls.sql
pub fn unanswered_calls(
  db db: sqlight.Connection,
  session session: String,
  turn_id turn_id: String,
  limit limit: Int,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT CAST(body AS BLOB) AS payload FROM transcript_contents WHERE session=? AND turn_id=? ORDER BY seq DESC LIMIT @limit",
    on: db,
    with: [sqlight.text(session), sqlight.text(turn_id), sqlight.int(limit)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/records/history/conversation/sql/update_turn_activity.sql
pub fn update_turn_activity(
  db db: sqlight.Connection,
  stage stage: String,
  title title: Option(String),
  activity_at activity_at: Option(Int),
  advance advance: Option(Int),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET stage=@stage, title=CASE WHEN title_by_model=1 THEN title ELSE COALESCE(@title,title) END, activity_at=@activity_at,activity_seq=(SELECT COALESCE(MAX(activity_seq),0)+1 FROM sessions), last_assistant_at=CASE WHEN CAST(@advance AS INTEGER)=1 THEN unixepoch() ELSE last_assistant_at END WHERE id=@id",
    on: db,
    with: [
      sqlight.text(stage),
      sqlight.nullable(sqlight.text, title),
      sqlight.nullable(sqlight.int, activity_at),
      sqlight.nullable(sqlight.int, advance),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/history/conversation/sql/upgrade_session_preview_columns.sql
pub fn upgrade_session_preview_columns(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/history/conversation/sql/upgrade_session_preview_columns.sql",
      #("sessions", [
        #(
          "preview_text",
          "ALTER TABLE sessions ADD COLUMN preview_text TEXT NOT NULL DEFAULT '';",
        ),
        #(
          "preview_truncated",
          "ALTER TABLE sessions ADD COLUMN preview_truncated INTEGER NOT NULL DEFAULT 0;",
        ),
        #(
          "preview_position",
          "ALTER TABLE sessions ADD COLUMN preview_position INTEGER NOT NULL DEFAULT 0;",
        ),
        #(
          "transcript_count",
          "ALTER TABLE sessions ADD COLUMN transcript_count INTEGER;",
        ),
        #(
          "title_by_model",
          "ALTER TABLE sessions ADD COLUMN title_by_model INTEGER NOT NULL DEFAULT 0;",
        ),
        #(
          "auto_title_attempted",
          "ALTER TABLE sessions ADD COLUMN auto_title_attempted INTEGER NOT NULL DEFAULT 0;",
        ),
        #(
          "acp",
          "ALTER TABLE sessions ADD COLUMN acp INTEGER NOT NULL DEFAULT 0;",
        ),
        #(
          "acp_overlay_identities",
          "ALTER TABLE sessions ADD COLUMN acp_overlay_identities TEXT NOT NULL DEFAULT '[]';",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/history/conversation/sql/upgrade_transcript_link_columns.sql
pub fn upgrade_transcript_link_columns(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/history/conversation/sql/upgrade_transcript_link_columns.sql",
      #("transcript", [
        #(
          "summary_indexed",
          "ALTER TABLE transcript ADD COLUMN summary_indexed INTEGER NOT NULL DEFAULT 0;",
        ),
        #(
          "progress_call_id",
          "ALTER TABLE transcript ADD COLUMN progress_call_id TEXT;",
        ),
        #("tool_title", "ALTER TABLE transcript ADD COLUMN tool_title TEXT;"),
        #(
          "tool_failed",
          "ALTER TABLE transcript ADD COLUMN tool_failed INTEGER;",
        ),
        #(
          "produced_by",
          "ALTER TABLE transcript ADD COLUMN produced_by INTEGER;",
        ),
        #(
          "first_sent_by",
          "ALTER TABLE transcript ADD COLUMN first_sent_by INTEGER;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
