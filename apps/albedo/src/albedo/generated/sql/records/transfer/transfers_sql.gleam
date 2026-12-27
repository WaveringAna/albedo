import albedo_sqlite
import albedo_sqlite/identifier
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/transfer/transfers/sql/activate_sessions.sql
pub fn activate_sessions(
  db db: sqlight.Connection,
  idle_stage idle_stage: String,
  sessions_json sessions_json: String,
  importing_stage importing_stage: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET stage = @idle_stage, activity_seq = (SELECT COALESCE(MAX(activity_seq), 0) + 1 FROM sessions), transcript_count = (SELECT COUNT(*) FROM transcript WHERE session = sessions.id) WHERE id IN (SELECT value FROM json_each(@sessions_json)) AND stage = @importing_stage",
    on: db,
    with: [
      sqlight.text(idle_stage),
      sqlight.text(sessions_json),
      sqlight.text(importing_stage),
    ],
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/change_activation.sql
pub fn change_activation(
  db db: sqlight.Connection,
  next_state next_state: String,
  activation activation: Option(String),
  updated_at updated_at: Int,
  id id: String,
  role role: String,
  expected_state expected_state: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transfers SET state=@next_state,activation=@activation,updated_at=@updated_at WHERE id=@id AND role=@role AND state=@expected_state",
    on: db,
    with: [
      sqlight.text(next_state),
      sqlight.nullable(sqlight.text, activation),
      sqlight.int(updated_at),
      sqlight.text(id),
      sqlight.text(role),
      sqlight.text(expected_state),
    ],
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/change_stage.sql
pub fn change_stage(
  db db: sqlight.Connection,
  next_state next_state: String,
  updated_at updated_at: Int,
  id id: String,
  role role: String,
  expected_state expected_state: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transfers SET state=@next_state,updated_at=@updated_at WHERE id=@id AND role=@role AND state=@expected_state",
    on: db,
    with: [
      sqlight.text(next_state),
      sqlight.int(updated_at),
      sqlight.text(id),
      sqlight.text(role),
      sqlight.text(expected_state),
    ],
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/create_sequence.sql
pub fn create_sequence(
  db db: sqlight.Connection,
  table_name table_name: String,
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO sqlite_sequence(name, seq) SELECT @table_name, @seq WHERE @seq > 0 AND NOT EXISTS (SELECT 1 FROM sqlite_sequence WHERE name = @table_name)",
    on: db,
    with: [sqlight.text(table_name), sqlight.int(seq)],
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/create_transfers.sql
pub fn create_transfers(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/transfer/transfers/sql/create_transfers.sql",
      "CREATE TABLE IF NOT EXISTS transfers(id TEXT NOT NULL,role TEXT NOT NULL CHECK(role IN ('export','import')),intent TEXT NOT NULL,state TEXT NOT NULL,manifest TEXT NOT NULL,bytes INTEGER NOT NULL,created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL,PRIMARY KEY(id,role));\nCREATE TABLE IF NOT EXISTS transfer_occurrences(kind TEXT NOT NULL CHECK(kind IN ('schedule','webhook','letter')),origin TEXT NOT NULL,key TEXT NOT NULL,transfer TEXT NOT NULL,detail TEXT,PRIMARY KEY(kind,origin,key)) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/expire.sql
pub fn expire(
  db db: sqlight.Connection,
  id id: String,
  role role: String,
  updated_at updated_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM transfers WHERE id=? AND role=? AND updated_at<?",
    on: db,
    with: [sqlight.text(id), sqlight.text(role), sqlight.int(updated_at)],
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/expired_transfers.sql
pub type ExpiredTransfersRow {
  ExpiredTransfersRow(id: String, role: String)
}

/// Generated from src/albedo/records/transfer/transfers/sql/expired_transfers.sql
pub fn expired_transfers(
  db db: sqlight.Connection,
  staging_state staging_state: String,
  ready_state ready_state: String,
  exported_state exported_state: String,
  cutoff cutoff: Int,
) -> Result(List(ExpiredTransfersRow), String) {
  albedo_sqlite.rows(
    "SELECT id, role FROM transfers WHERE state IN (@staging_state, @ready_state, @exported_state) AND updated_at < @cutoff",
    on: db,
    with: [
      sqlight.text(staging_state),
      sqlight.text(ready_state),
      sqlight.text(exported_state),
      sqlight.int(cutoff),
    ],
    expecting: {
      use id <- decode.field(0, decode.string)
      use role <- decode.field(1, decode.string)
      decode.success(ExpiredTransfersRow(id:, role:))
    },
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/export.sql
pub fn export(
  db db: sqlight.Connection,
  id id: String,
  role role: String,
  intent intent: String,
  state state: String,
  manifest manifest: String,
  bytes bytes: Int,
  created_at created_at: Int,
  updated_at updated_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO transfers(id,role,intent,state,manifest,bytes,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?)",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.text(role),
      sqlight.text(intent),
      sqlight.text(state),
      sqlight.text(manifest),
      sqlight.int(bytes),
      sqlight.int(created_at),
      sqlight.int(updated_at),
    ],
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/failed.sql
pub fn failed(
  db db: sqlight.Connection,
  activation activation: Option(String),
  updated_at updated_at: Int,
  id id: String,
  role role: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transfers SET activation=?,updated_at=? WHERE id=? AND role=?",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, activation),
      sqlight.int(updated_at),
      sqlight.text(id),
      sqlight.text(role),
    ],
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/imported.sql
pub type ImportedRow {
  ImportedRow(
    state: String,
    manifest: String,
    workspace: Option(String),
    activation: Option(String),
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/imported.sql
pub fn imported(
  db db: sqlight.Connection,
  id id: String,
  role role: String,
) -> Result(List(ImportedRow), String) {
  albedo_sqlite.rows(
    "SELECT state, manifest, workspace, activation FROM transfers WHERE id = @id AND role = @role",
    on: db,
    with: [sqlight.text(id), sqlight.text(role)],
    expecting: {
      use state <- decode.field(0, decode.string)
      use manifest <- decode.field(1, decode.string)
      use workspace <- decode.field(2, decode.optional(decode.string))
      use activation <- decode.field(3, decode.optional(decode.string))
      decode.success(ImportedRow(state:, manifest:, workspace:, activation:))
    },
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/insert_step.sql
pub fn insert_step(
  db db: sqlight.Connection,
  importing importing: String,
  sessions_json sessions_json: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET stage=@importing WHERE id IN (SELECT value FROM json_each(@sessions_json))",
    on: db,
    with: [sqlight.text(importing), sqlight.text(sessions_json)],
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/install.sql
pub fn install(
  db db: sqlight.Connection,
  provider provider: Option(String),
  protocol protocol: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET provider=?,protocol=?,config_revision=config_revision+1 WHERE id=?",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, provider),
      sqlight.text(protocol),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/occurrence.sql
pub fn occurrence(
  db db: sqlight.Connection,
  kind kind: String,
  origin origin: String,
  key key: String,
) -> Result(List(Option(String)), String) {
  albedo_sqlite.rows(
    "SELECT detail FROM transfer_occurrences WHERE kind=? AND origin=? AND key=?",
    on: db,
    with: [sqlight.text(kind), sqlight.text(origin), sqlight.text(key)],
    expecting: decode.field(0, decode.optional(decode.string), decode.success),
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/prepare.sql
pub fn prepare(
  db db: sqlight.Connection,
  name name: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT sql AS sql FROM sqlite_master WHERE type='table' AND name=?",
    on: db,
    with: [sqlight.text(name)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/raise_sequence.sql
pub fn raise_sequence(
  db db: sqlight.Connection,
  seq seq: Int,
  table_name table_name: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sqlite_sequence SET seq = @seq WHERE name = @table_name AND seq < @seq",
    on: db,
    with: [sqlight.int(seq), sqlight.text(table_name)],
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/receipt.sql
pub type ReceiptRow {
  ReceiptRow(intent: String, state: String, manifest: String)
}

/// Generated from src/albedo/records/transfer/transfers/sql/receipt.sql
pub fn receipt(
  db db: sqlight.Connection,
  id id: String,
  role role: String,
) -> Result(List(ReceiptRow), String) {
  albedo_sqlite.rows(
    "SELECT intent,state,manifest FROM transfers WHERE id=? AND role=?",
    on: db,
    with: [sqlight.text(id), sqlight.text(role)],
    expecting: {
      use intent <- decode.field(0, decode.string)
      use state <- decode.field(1, decode.string)
      use manifest <- decode.field(2, decode.string)
      decode.success(ReceiptRow(intent:, state:, manifest:))
    },
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/record_occurrences.sql
pub fn record_occurrences(
  db db: sqlight.Connection,
  kind kind: String,
  origin origin: String,
  key key: String,
  transfer transfer: String,
  detail detail: Option(String),
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO transfer_occurrences(kind,origin,key,transfer,detail) VALUES(?,?,?,?,?) ON CONFLICT DO NOTHING RETURNING 1 AS recorded",
    on: db,
    with: [
      sqlight.text(kind),
      sqlight.text(origin),
      sqlight.text(key),
      sqlight.text(transfer),
      sqlight.nullable(sqlight.text, detail),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/resume.sql
pub type ResumeRow {
  ResumeRow(id: String, state: String)
}

/// Generated from src/albedo/records/transfer/transfers/sql/resume.sql
pub fn resume(
  db db: sqlight.Connection,
  role role: String,
  importing importing: String,
  installing installing: String,
  active active: String,
) -> Result(List(ResumeRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, state AS state FROM transfers WHERE role=@role AND state IN (@importing,@installing,@active)",
    on: db,
    with: [
      sqlight.text(role),
      sqlight.text(importing),
      sqlight.text(installing),
      sqlight.text(active),
    ],
    expecting: {
      use id <- decode.field(0, decode.string)
      use state <- decode.field(1, decode.string)
      decode.success(ResumeRow(id:, state:))
    },
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/room.sql
pub fn room(
  db db: sqlight.Connection,
  role role: String,
  staging staging: String,
  ready ready: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT bytes AS bytes FROM transfers WHERE role=@role AND state IN (@staging,@ready)",
    on: db,
    with: [sqlight.text(role), sqlight.text(staging), sqlight.text(ready)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/scope.sql
pub type ScopeRow {
  ScopeRow(id: String, cwd: String, stage: String)
}

/// Generated from src/albedo/records/transfer/transfers/sql/scope.sql
pub fn scope(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(ScopeRow), String) {
  albedo_sqlite.rows(
    "WITH RECURSIVE d(id) AS (SELECT id FROM sessions WHERE id=?1 UNION SELECT f.session FROM session_family f JOIN d ON f.parent=d.id JOIN sessions s ON s.id=f.session WHERE s.cwd=(SELECT cwd FROM sessions WHERE id=?1)) SELECT s.id AS id, s.cwd AS cwd, s.stage AS stage FROM d JOIN sessions s ON s.id=d.id ORDER BY s.id=?1 DESC,s.id",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use cwd <- decode.field(1, decode.string)
      use stage <- decode.field(2, decode.string)
      decode.success(ScopeRow(id:, cwd:, stage:))
    },
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/sequence_offset.sql
pub fn sequence_offset(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  table_name table_name: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT MAX( COALESCE((SELECT seq FROM sqlite_sequence WHERE name = @table_name), 0), COALESCE((SELECT MAX(rowid) FROM "
      <> identifier.sql(table)
      <> " ), 0) )",
    on: db,
    with: [sqlight.text(table_name)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/stage.sql
pub fn stage(
  db db: sqlight.Connection,
  id id: String,
  role role: String,
  intent intent: String,
  state state: String,
  manifest manifest: String,
  bytes bytes: Int,
  created_at created_at: Int,
  updated_at updated_at: Int,
  workspace workspace: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO transfers(id,role,intent,state,manifest,bytes,created_at,updated_at,workspace) VALUES(?,?,?,?,?,?,?,?,?)",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.text(role),
      sqlight.text(intent),
      sqlight.text(state),
      sqlight.text(manifest),
      sqlight.int(bytes),
      sqlight.int(created_at),
      sqlight.int(updated_at),
      sqlight.nullable(sqlight.text, workspace),
    ],
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/transact.sql
pub fn transact(
  db db: sqlight.Connection,
  state state: String,
  activation activation: Option(String),
  updated_at updated_at: Int,
  id id: String,
  role role: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transfers SET state=?,activation=?,updated_at=? WHERE id=? AND role=?",
    on: db,
    with: [
      sqlight.text(state),
      sqlight.nullable(sqlight.text, activation),
      sqlight.int(updated_at),
      sqlight.text(id),
      sqlight.text(role),
    ],
  )
}

/// Generated from src/albedo/records/transfer/transfers/sql/upgrade_transfers.sql
pub fn upgrade_transfers(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/transfer/transfers/sql/upgrade_transfers.sql",
      #("transfers", [
        #("workspace", "ALTER TABLE transfers ADD COLUMN workspace TEXT;"),
        #("activation", "ALTER TABLE transfers ADD COLUMN activation TEXT;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
