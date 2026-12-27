import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/storage/operations/sql/acceptance_order.sql
pub fn acceptance_order(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(COALESCE(acceptance_order, 0) AS INTEGER) AS acceptance_order FROM operations WHERE id = @id",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/active_compaction.sql
pub fn active_compaction(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM operations WHERE target=@session AND kind='compaction' AND terminal_at IS NULL LIMIT 1",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/advance_input_order.sql
pub fn advance_input_order(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "UPDATE sessions SET input_order = input_order + 1 WHERE id = @session RETURNING input_order AS input_order",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/backfill_acceptance_order.sql
pub fn backfill_acceptance_order(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE operations SET acceptance_order = (SELECT seq FROM pending_inputs WHERE operation_id = operations.id) WHERE acceptance_order IS NULL AND id IN (SELECT operation_id FROM pending_inputs)",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/backfill_session_input_order.sql
pub fn backfill_session_input_order(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET input_order = latest.acceptance_order FROM ( SELECT target, MAX(acceptance_order) AS acceptance_order FROM operations GROUP BY target ) AS latest WHERE latest.target = sessions.id AND sessions.input_order < latest.acceptance_order",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/block_operation.sql
pub fn block_operation(
  db db: sqlight.Connection,
  blocking_reason blocking_reason: Option(String),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE operations SET blocking_reason=@blocking_reason WHERE id=@id AND delivery='pending'",
    on: db,
    with: [sqlight.nullable(sqlight.text, blocking_reason), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/can_resume_turn.sql
pub fn can_resume_turn(
  db db: sqlight.Connection,
  id id: String,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS (SELECT 1 FROM input_turns WHERE id = @id AND session = @session AND state = 'running') AS INTEGER) AS allowed",
    on: db,
    with: [sqlight.text(id), sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/can_start_turn.sql
pub fn can_start_turn(
  db db: sqlight.Connection,
  id id: String,
  session session: String,
  workspace workspace: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS (SELECT 1 FROM input_turns WHERE id = @id AND session = @session AND state = 'running') OR ( NOT EXISTS (SELECT 1 FROM input_turns WHERE id = @id) AND EXISTS (SELECT 1 FROM sessions WHERE id = @session AND deletion_id IS NULL AND desired_workspace IS NULL AND cwd = @workspace) ) AS INTEGER) AS allowed",
    on: db,
    with: [sqlight.text(id), sqlight.text(session), sqlight.text(workspace)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/cancel_acp.sql
pub fn cancel_acp(db db: sqlight.Connection) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT m.id AS id FROM mail m JOIN operations o ON o.id = m.id WHERE o.kind = 'acp_prompt' AND m.delivered_at IS NULL AND m.dropped_at IS NULL",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/cancel_deletion.sql
pub fn cancel_deletion(
  db db: sqlight.Connection,
  claim claim: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT m.id AS id FROM mail m JOIN operations o ON o.id = m.id JOIN sessions s ON s.id = m.recipient WHERE s.deletion_id = @claim AND o.delivery = 'pending' AND m.delivered_at IS NULL AND m.dropped_at IS NULL",
    on: db,
    with: [sqlight.text(claim)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/cancel_operation.sql
pub fn cancel_operation(
  db db: sqlight.Connection,
  terminal_at terminal_at: Option(Int),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE operations SET delivery='cancelled',terminal_at=@terminal_at,blocking_reason=NULL WHERE id=@id AND delivery='pending'",
    on: db,
    with: [sqlight.nullable(sqlight.int, terminal_at), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/cancel_through.sql
pub fn cancel_through(
  db db: sqlight.Connection,
  session session: String,
  through_order through_order: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT m.id AS id FROM mail m JOIN operations o ON o.id = m.id WHERE m.recipient = @session AND o.delivery = 'pending' AND o.acceptance_order <= @through_order AND m.delivered_at IS NULL AND m.dropped_at IS NULL ORDER BY o.acceptance_order",
    on: db,
    with: [sqlight.text(session), sqlight.int(through_order)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/commit_operation.sql
pub fn commit_operation(
  db db: sqlight.Connection,
  committed_seq committed_seq: Option(Int),
  turn_id turn_id: Option(String),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE operations SET delivery='committed',terminal_at=NULL,committed_seq=@committed_seq,turn_id=@turn_id,blocking_reason=NULL WHERE id=@id AND delivery='pending'",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, committed_seq),
      sqlight.nullable(sqlight.text, turn_id),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/compacting_sessions.sql
pub fn compacting_sessions(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT target AS target FROM operations WHERE kind='compaction' AND terminal_at IS NULL LIMIT 64",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/create_input_turns.sql
pub fn create_input_turns(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/operations/sql/create_input_turns.sql",
      "CREATE TABLE IF NOT EXISTS input_turns(id TEXT PRIMARY KEY,session TEXT NOT NULL,state TEXT NOT NULL CHECK(state IN ('running','completed','interrupted','failed','abandoned')),started_at INTEGER NOT NULL,ended_at INTEGER,outcome_code TEXT,outcome_detail TEXT); CREATE INDEX IF NOT EXISTS input_turns_session ON input_turns(session); CREATE INDEX IF NOT EXISTS input_turns_expiry ON input_turns(ended_at) WHERE ended_at IS NOT NULL; CREATE INDEX IF NOT EXISTS operations_turn ON operations(turn_id) WHERE turn_id IS NOT NULL;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/operations/sql/create_schema.sql
pub fn create_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/operations/sql/create_schema.sql",
      "CREATE TABLE IF NOT EXISTS operations(id TEXT PRIMARY KEY,fingerprint TEXT NOT NULL,kind TEXT NOT NULL,target TEXT NOT NULL,status TEXT NOT NULL CHECK(status IN ('accepted','rejected')),http_status INTEGER NOT NULL,response TEXT NOT NULL,created_at INTEGER NOT NULL,terminal_at INTEGER,delivery TEXT CHECK(delivery IN ('pending','committed','cancelled')),blocking_reason TEXT,committed_seq INTEGER); CREATE INDEX IF NOT EXISTS operations_expiry ON operations(terminal_at) WHERE terminal_at IS NOT NULL; CREATE INDEX IF NOT EXISTS operations_compactions_active ON operations(target) WHERE kind='compaction' AND terminal_at IS NULL; CREATE TABLE IF NOT EXISTS pending_inputs(seq INTEGER PRIMARY KEY AUTOINCREMENT,operation_id TEXT NOT NULL UNIQUE REFERENCES operations(id),session TEXT NOT NULL REFERENCES sessions(id),payload BLOB NOT NULL,accepted_at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS pending_inputs_session ON pending_inputs(session,seq); CREATE TABLE IF NOT EXISTS submission_events(session TEXT NOT NULL REFERENCES sessions(id),seq INTEGER NOT NULL,operation_id TEXT NOT NULL,payload BLOB NOT NULL,UNIQUE(session,operation_id)); CREATE INDEX IF NOT EXISTS submission_events_session ON submission_events(session,seq); CREATE TABLE IF NOT EXISTS continuation_markers(operation_id TEXT NOT NULL,session TEXT NOT NULL REFERENCES sessions(id),seq INTEGER NOT NULL,payload BLOB NOT NULL,UNIQUE(session,operation_id)); CREATE INDEX IF NOT EXISTS continuation_markers_session ON continuation_markers(session,seq);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/operations/sql/delete_session_submission_events.sql
pub fn delete_session_submission_events(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM submission_events WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/distinct_compacting_sessions.sql
pub fn distinct_compacting_sessions(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT target AS target FROM operations WHERE kind='compaction' AND terminal_at IS NULL",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/drop_cancelled_mail.sql
pub fn drop_cancelled_mail(
  db db: sqlight.Connection,
  dropped_at dropped_at: Option(Int),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE mail SET dropped_at=@dropped_at,payload=NULL WHERE id=@id AND delivered_at IS NULL AND dropped_at IS NULL",
    on: db,
    with: [sqlight.nullable(sqlight.int, dropped_at), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/failed_turns.sql
pub type FailedTurnsRow {
  FailedTurnsRow(id: String, outcome_code: String, outcome_detail: String)
}

/// Generated from src/albedo/records/storage/operations/sql/failed_turns.sql
pub fn failed_turns(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(FailedTurnsRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, outcome_code AS outcome_code, outcome_detail AS outcome_detail FROM input_turns WHERE session = @session AND state = 'failed' AND outcome_code IS NOT NULL AND outcome_detail IS NOT NULL",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use outcome_code <- decode.field(1, decode.string)
      use outcome_detail <- decode.field(2, decode.string)
      decode.success(FailedTurnsRow(id:, outcome_code:, outcome_detail:))
    },
  )
}

/// Generated from src/albedo/records/storage/operations/sql/finish_compaction.sql
pub fn finish_compaction(
  db db: sqlight.Connection,
  response response: String,
  terminal_at terminal_at: Option(Int),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE operations SET response=@response,http_status=200,terminal_at=@terminal_at WHERE id=@id AND kind='compaction' AND terminal_at IS NULL",
    on: db,
    with: [
      sqlight.text(response),
      sqlight.nullable(sqlight.int, terminal_at),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/finish_turn.sql
pub fn finish_turn(
  db db: sqlight.Connection,
  state state: String,
  ended_at ended_at: Option(Int),
  outcome_code outcome_code: Option(String),
  outcome_detail outcome_detail: Option(String),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE input_turns SET state=@state,ended_at=@ended_at,outcome_code=@outcome_code,outcome_detail=@outcome_detail WHERE id=@id AND state='running'",
    on: db,
    with: [
      sqlight.text(state),
      sqlight.nullable(sqlight.int, ended_at),
      sqlight.nullable(sqlight.text, outcome_code),
      sqlight.nullable(sqlight.text, outcome_detail),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/finish_turn_operations.sql
pub fn finish_turn_operations(
  db db: sqlight.Connection,
  turn_id turn_id: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE operations SET terminal_at=(SELECT ended_at FROM input_turns WHERE id=@turn_id) WHERE turn_id=@turn_id AND delivery='committed' AND terminal_at IS NULL AND EXISTS(SELECT 1 FROM input_turns WHERE id=@turn_id AND ended_at IS NOT NULL)",
    on: db,
    with: [sqlight.nullable(sqlight.text, turn_id)],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/insert_continuation.sql
pub fn insert_continuation(
  db db: sqlight.Connection,
  operation_id operation_id: String,
  session session: String,
  seq seq: Int,
  payload payload: BitArray,
  timestamp timestamp: Option(Int),
  turn_id turn_id: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO continuation_markers(operation_id,session,seq,payload,timestamp,turn_id) VALUES (@operation_id,@session,@seq,@payload,@timestamp,@turn_id)",
    on: db,
    with: [
      sqlight.text(operation_id),
      sqlight.text(session),
      sqlight.int(seq),
      sqlight.blob(payload),
      sqlight.nullable(sqlight.int, timestamp),
      sqlight.nullable(sqlight.text, turn_id),
    ],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/insert_operation.sql
pub fn insert_operation(
  db db: sqlight.Connection,
  id id: Option(String),
  fingerprint fingerprint: String,
  kind kind: String,
  target target: String,
  status status: String,
  http_status http_status: Int,
  response response: String,
  created_at created_at: Int,
  terminal_at terminal_at: Option(Int),
  delivery delivery: Option(String),
  client_id client_id: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO operations(id,fingerprint,kind,target,status,http_status,response,created_at,terminal_at,delivery,client_id) VALUES (@id,@fingerprint,@kind,@target,@status,@http_status,@response,@created_at,@terminal_at,@delivery,@client_id)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, id),
      sqlight.text(fingerprint),
      sqlight.text(kind),
      sqlight.text(target),
      sqlight.text(status),
      sqlight.int(http_status),
      sqlight.text(response),
      sqlight.int(created_at),
      sqlight.nullable(sqlight.int, terminal_at),
      sqlight.nullable(sqlight.text, delivery),
      sqlight.nullable(sqlight.text, client_id),
    ],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/insert_submission.sql
pub fn insert_submission(
  db db: sqlight.Connection,
  session session: String,
  seq seq: Int,
  operation_id operation_id: String,
  payload payload: BitArray,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO submission_events(session,seq,operation_id,payload) VALUES (@session,@seq,@operation_id,@payload)",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(seq),
      sqlight.text(operation_id),
      sqlight.blob(payload),
    ],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/interrupt_compactions.sql
pub fn interrupt_compactions(
  db db: sqlight.Connection,
  terminal_at terminal_at: Option(Int),
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE operations SET response=json_set(response,'$.state','interrupted'),http_status=200,terminal_at=@terminal_at WHERE target=@session AND kind='compaction' AND terminal_at IS NULL",
    on: db,
    with: [sqlight.nullable(sqlight.int, terminal_at), sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/interrupt_session.sql
pub fn interrupt_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET stage='interrupted' WHERE id=@session AND EXISTS(SELECT 1 FROM operations WHERE target=@session AND kind='compaction' AND terminal_at IS NULL)",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/lookup_receipt.sql
pub type LookupReceiptRow {
  LookupReceiptRow(
    id: String,
    fingerprint: String,
    kind: String,
    target: String,
    status: String,
    http_status: Int,
    response: String,
    created_at: Int,
    delivery: Option(String),
    blocking_reason: Option(String),
    committed_seq: Option(Int),
    client_id: Option(String),
    rejection_code: Option(String),
    rejection_detail: Option(String),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/lookup_receipt.sql
pub fn lookup_receipt(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(LookupReceiptRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, fingerprint, kind, target, status, http_status, response, created_at, delivery, blocking_reason, committed_seq, client_id, rejection_code, rejection_detail FROM operations WHERE id = @id",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use fingerprint <- decode.field(1, decode.string)
      use kind <- decode.field(2, decode.string)
      use target <- decode.field(3, decode.string)
      use status <- decode.field(4, decode.string)
      use http_status <- decode.field(5, decode.int)
      use response <- decode.field(6, decode.string)
      use created_at <- decode.field(7, decode.int)
      use delivery <- decode.field(8, decode.optional(decode.string))
      use blocking_reason <- decode.field(9, decode.optional(decode.string))
      use committed_seq <- decode.field(10, decode.optional(decode.int))
      use client_id <- decode.field(11, decode.optional(decode.string))
      use rejection_code <- decode.field(12, decode.optional(decode.string))
      use rejection_detail <- decode.field(13, decode.optional(decode.string))
      decode.success(LookupReceiptRow(
        id:,
        fingerprint:,
        kind:,
        target:,
        status:,
        http_status:,
        response:,
        created_at:,
        delivery:,
        blocking_reason:,
        committed_seq:,
        client_id:,
        rejection_code:,
        rejection_detail:,
      ))
    },
  )
}

/// Generated from src/albedo/records/storage/operations/sql/mail_accepted_at.sql
pub fn mail_accepted_at(
  db db: sqlight.Connection,
  id id: String,
  recipient recipient: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT created_at FROM mail WHERE id=@id AND recipient=@recipient",
    on: db,
    with: [sqlight.text(id), sqlight.text(recipient)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/pending.sql
pub type PendingRow {
  PendingRow(
    id: String,
    session: String,
    payload: BitArray,
    accepted_at: Int,
    acceptance_order: Int,
    kind: String,
    blocking_reason: Option(String),
    client_id: Option(String),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/pending.sql
pub fn pending(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(PendingRow), String) {
  albedo_sqlite.rows(
    "SELECT m.id AS id, m.recipient AS session, m.payload AS payload, m.created_at AS accepted_at, o.acceptance_order AS acceptance_order, o.kind, o.blocking_reason, o.client_id FROM mail m JOIN operations o ON o.id = m.id WHERE m.recipient = @session AND m.delivered_at IS NULL AND m.dropped_at IS NULL AND m.payload IS NOT NULL AND o.delivery = 'pending' ORDER BY m.position, m.created_at",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use session <- decode.field(1, decode.string)
      use payload <- decode.field(2, decode.bit_array)
      use accepted_at <- decode.field(3, decode.int)
      use acceptance_order <- decode.field(4, decode.int)
      use kind <- decode.field(5, decode.string)
      use blocking_reason <- decode.field(6, decode.optional(decode.string))
      use client_id <- decode.field(7, decode.optional(decode.string))
      decode.success(PendingRow(
        id:,
        session:,
        payload:,
        accepted_at:,
        acceptance_order:,
        kind:,
        blocking_reason:,
        client_id:,
      ))
    },
  )
}

/// Generated from src/albedo/records/storage/operations/sql/pending_ids.sql
pub fn pending_ids(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT m.id AS id FROM mail m JOIN operations o ON o.id = m.id WHERE m.recipient = @session AND o.delivery = 'pending' AND m.delivered_at IS NULL AND m.dropped_at IS NULL",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/prune_operations.sql
pub fn prune_operations(
  db db: sqlight.Connection,
  before before: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM operations WHERE id IN (SELECT id FROM operations WHERE terminal_at IS NOT NULL AND terminal_at<@before ORDER BY terminal_at LIMIT 128)",
    on: db,
    with: [sqlight.int(before)],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/prune_turns.sql
pub fn prune_turns(
  db db: sqlight.Connection,
  before before: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM input_turns WHERE id IN (SELECT t.id FROM input_turns t WHERE t.ended_at<@before AND NOT EXISTS(SELECT 1 FROM sessions s WHERE s.id=t.session) AND NOT EXISTS(SELECT 1 FROM operations o WHERE o.turn_id=t.id) LIMIT 128)",
    on: db,
    with: [sqlight.int(before)],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/reopen_operation.sql
pub fn reopen_operation(
  db db: sqlight.Connection,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE operations SET terminal_at=NULL WHERE id=@id",
    on: db,
    with: [sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/rewrite_submission.sql
pub fn rewrite_submission(
  db db: sqlight.Connection,
  payload payload: BitArray,
  session session: String,
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE submission_events SET payload=@payload WHERE session=@session AND seq=@seq",
    on: db,
    with: [sqlight.blob(payload), sqlight.text(session), sqlight.int(seq)],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/running_turns.sql
pub fn running_turns(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM input_turns WHERE state='running'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/save_acceptance_order.sql
pub fn save_acceptance_order(
  db db: sqlight.Connection,
  acceptance_order acceptance_order: Option(Int),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE operations SET acceptance_order = @acceptance_order WHERE id = @id",
    on: db,
    with: [sqlight.nullable(sqlight.int, acceptance_order), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/save_rejection.sql
pub fn save_rejection(
  db db: sqlight.Connection,
  rejection_code rejection_code: Option(String),
  rejection_detail rejection_detail: Option(String),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE operations SET rejection_code=@rejection_code,rejection_detail=@rejection_detail WHERE id=@id",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, rejection_code),
      sqlight.nullable(sqlight.text, rejection_detail),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/scope_continuation_markers.sql
pub fn scope_continuation_markers(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/operations/sql/scope_continuation_markers.sql",
      "CREATE TABLE continuation_markers_scoped(operation_id TEXT NOT NULL,session TEXT NOT NULL REFERENCES sessions(id),seq INTEGER NOT NULL,payload BLOB NOT NULL,timestamp INTEGER,turn_id TEXT,UNIQUE(session,operation_id));\nINSERT INTO continuation_markers_scoped(rowid,operation_id,session,seq,payload,timestamp,turn_id) SELECT rowid,operation_id,session,seq,payload,timestamp,turn_id FROM continuation_markers;\nDROP TABLE continuation_markers;\nALTER TABLE continuation_markers_scoped RENAME TO continuation_markers;\nCREATE INDEX continuation_markers_session ON continuation_markers(session,seq);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/operations/sql/scope_submission_events.sql
pub fn scope_submission_events(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/operations/sql/scope_submission_events.sql",
      "CREATE TABLE submission_events_scoped(session TEXT NOT NULL REFERENCES sessions(id),seq INTEGER NOT NULL,operation_id TEXT NOT NULL,payload BLOB NOT NULL,UNIQUE(session,operation_id));\nINSERT INTO submission_events_scoped(rowid,session,seq,operation_id,payload) SELECT rowid,session,seq,operation_id,payload FROM submission_events;\nDROP TABLE submission_events;\nALTER TABLE submission_events_scoped RENAME TO submission_events;\nCREATE INDEX submission_events_session ON submission_events(session,seq);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/operations/sql/session_turns.sql
pub fn session_turns(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM input_turns WHERE session=@session AND state='running'",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/start_turn.sql
pub fn start_turn(
  db db: sqlight.Connection,
  id id: Option(String),
  session session: String,
  started_at started_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO input_turns(id,session,state,started_at) VALUES (@id,@session,'running',@started_at) ON CONFLICT(id) DO NOTHING",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, id),
      sqlight.text(session),
      sqlight.int(started_at),
    ],
  )
}

/// Generated from src/albedo/records/storage/operations/sql/submission_payloads.sql
pub fn submission_payloads(
  db db: sqlight.Connection,
  session session: String,
  seq seq: Int,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT payload FROM submission_events WHERE session=@session AND seq=@seq",
    on: db,
    with: [sqlight.text(session), sqlight.int(seq)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/turn_operations.sql
pub type TurnOperationsRow {
  TurnOperationsRow(id: String, kind: String)
}

/// Generated from src/albedo/records/storage/operations/sql/turn_operations.sql
pub fn turn_operations(
  db db: sqlight.Connection,
  turn_id turn_id: String,
) -> Result(List(TurnOperationsRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, kind FROM operations WHERE turn_id=@turn_id ORDER BY acceptance_order",
    on: db,
    with: [sqlight.text(turn_id)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use kind <- decode.field(1, decode.string)
      decode.success(TurnOperationsRow(id:, kind:))
    },
  )
}

/// Generated from src/albedo/records/storage/operations/sql/turn_outcome.sql
pub type TurnOutcomeRow {
  TurnOutcomeRow(
    id: String,
    state: String,
    started_at: Int,
    ended_at: Option(Int),
    outcome_code: Option(String),
    outcome_detail: Option(String),
  )
}

/// Generated from src/albedo/records/storage/operations/sql/turn_outcome.sql
pub fn turn_outcome(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(TurnOutcomeRow), String) {
  albedo_sqlite.rows(
    "SELECT t.id AS id, t.state, t.started_at, t.ended_at, t.outcome_code, t.outcome_detail FROM input_turns t JOIN operations o ON o.turn_id = t.id WHERE o.id = @id",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use state <- decode.field(1, decode.string)
      use started_at <- decode.field(2, decode.int)
      use ended_at <- decode.field(3, decode.optional(decode.int))
      use outcome_code <- decode.field(4, decode.optional(decode.string))
      use outcome_detail <- decode.field(5, decode.optional(decode.string))
      decode.success(TurnOutcomeRow(
        id:,
        state:,
        started_at:,
        ended_at:,
        outcome_code:,
        outcome_detail:,
      ))
    },
  )
}

/// Generated from src/albedo/records/storage/operations/sql/upgrade_continuation_markers.sql
pub fn upgrade_continuation_markers(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/operations/sql/upgrade_continuation_markers.sql",
      #("continuation_markers", [
        #(
          "timestamp",
          "ALTER TABLE continuation_markers ADD COLUMN timestamp INTEGER;",
        ),
        #(
          "turn_id",
          "ALTER TABLE continuation_markers ADD COLUMN turn_id TEXT;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/storage/operations/sql/upgrade_input_turns.sql
pub fn upgrade_input_turns(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/operations/sql/upgrade_input_turns.sql",
      #("input_turns", [
        #(
          "outcome_code",
          "ALTER TABLE input_turns ADD COLUMN outcome_code TEXT;",
        ),
        #(
          "outcome_detail",
          "ALTER TABLE input_turns ADD COLUMN outcome_detail TEXT;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/storage/operations/sql/upgrade_operations.sql
pub fn upgrade_operations(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/operations/sql/upgrade_operations.sql",
      #("operations", [
        #(
          "acceptance_order",
          "ALTER TABLE operations ADD COLUMN acceptance_order INTEGER;",
        ),
        #("turn_id", "ALTER TABLE operations ADD COLUMN turn_id TEXT;"),
        #("client_id", "ALTER TABLE operations ADD COLUMN client_id TEXT;"),
        #(
          "rejection_code",
          "ALTER TABLE operations ADD COLUMN rejection_code TEXT;",
        ),
        #(
          "rejection_detail",
          "ALTER TABLE operations ADD COLUMN rejection_detail TEXT;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
