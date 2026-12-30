import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/history/conversation/move_map/sql/copy_calls.sql
pub fn copy_calls(
  db db: sqlight.Connection,
  branch branch: String,
  source source: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO transcript_calls(session,call_id,seq,name,call_index,arguments_bytes) SELECT @branch,c.call_id,m.new_seq,c.name,c.call_index,c.arguments_bytes FROM transcript_calls c JOIN transcript_move_map m ON m.old_seq=c.seq WHERE c.session=@source",
    on: db,
    with: [sqlight.text(branch), sqlight.text(source)],
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/copy_continuation_markers.sql
pub fn copy_continuation_markers(
  db db: sqlight.Connection,
  branch branch: String,
  source source: String,
  checkpoint checkpoint: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO continuation_markers(operation_id,session,seq,payload,timestamp,turn_id) SELECT c.operation_id,@branch,m.new_seq,c.payload,c.timestamp,c.turn_id FROM continuation_markers c JOIN transcript_move_map m ON m.old_seq=c.seq WHERE c.session=@source AND c.seq<@checkpoint ORDER BY c.seq,c.rowid",
    on: db,
    with: [sqlight.text(branch), sqlight.text(source), sqlight.int(checkpoint)],
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/copy_submission_events.sql
pub fn copy_submission_events(
  db db: sqlight.Connection,
  branch branch: String,
  source source: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO submission_events(session,seq,operation_id,payload) SELECT @branch,m.new_seq,e.operation_id,e.payload FROM submission_events e JOIN transcript_move_map m ON m.old_seq=e.seq WHERE e.session=@source ORDER BY e.seq,e.rowid",
    on: db,
    with: [sqlight.text(branch), sqlight.text(source)],
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/create.sql
pub fn create(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/history/conversation/move_map/sql/create.sql",
      "CREATE TEMP TABLE transcript_move_map(old_seq INTEGER PRIMARY KEY, new_seq INTEGER NOT NULL);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/drop.sql
pub fn drop(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/history/conversation/move_map/sql/drop.sql",
      "-- albedo: requires table temp.transcript_move_map\nDROP TABLE temp.transcript_move_map;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/park_quarantine_positions.sql
pub fn park_quarantine_positions(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript_quarantine SET seq=-seq WHERE session=@session AND seq IN (SELECT old_seq FROM transcript_move_map)",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/remap_call_positions.sql
pub fn remap_call_positions(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript_calls SET seq=(SELECT new_seq FROM transcript_move_map WHERE old_seq=transcript_calls.seq) WHERE session=@session AND seq IN (SELECT old_seq FROM transcript_move_map)",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/remap_continuation_positions.sql
pub fn remap_continuation_positions(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE continuation_markers SET seq=(SELECT new_seq FROM transcript_move_map WHERE old_seq=continuation_markers.seq) WHERE session=@session AND seq IN (SELECT old_seq FROM transcript_move_map)",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/remap_operation_positions.sql
pub fn remap_operation_positions(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE operations SET committed_seq=(SELECT new_seq FROM transcript_move_map WHERE old_seq=operations.committed_seq) WHERE committed_seq IN (SELECT old_seq FROM transcript_move_map)",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/remap_request_positions.sql
pub fn remap_request_positions(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE provider_requests SET seq=(SELECT new_seq FROM transcript_move_map WHERE old_seq=provider_requests.seq) WHERE session=@session AND seq IN (SELECT old_seq FROM transcript_move_map)",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/remap_submission_positions.sql
pub fn remap_submission_positions(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE submission_events SET seq=(SELECT new_seq FROM transcript_move_map WHERE old_seq=submission_events.seq) WHERE session=@session AND seq IN (SELECT old_seq FROM transcript_move_map)",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/restore_quarantine_positions.sql
pub fn restore_quarantine_positions(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript_quarantine SET seq=(SELECT new_seq FROM transcript_move_map WHERE old_seq=-transcript_quarantine.seq) WHERE session=@session AND seq<0",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/rows_to_move.sql
pub type RowsToMoveRow {
  RowsToMoveRow(
    seq: Int,
    payload: BitArray,
    raw_bytes: Option(Int),
    timestamp: Option(Int),
    provider: Option(String),
    thought_ms: Option(Int),
    row_class: Option(String),
    turn_id: Option(String),
    calls_indexed: Int,
    summary_indexed: Int,
    phase: Option(String),
    stamped: Int,
    row_kind: Option(String),
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/rows_to_move.sql
pub fn rows_to_move(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(RowsToMoveRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,CAST(body AS BLOB) AS payload,raw_bytes,timestamp,provider,thought_ms,row_class,turn_id,calls_indexed,summary_indexed,phase,stamped,row_kind FROM transcript_contents WHERE session=@session AND seq IN (SELECT old_seq FROM transcript_move_map)",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use payload <- decode.field(1, decode.bit_array)
      use raw_bytes <- decode.field(2, decode.optional(decode.int))
      use timestamp <- decode.field(3, decode.optional(decode.int))
      use provider <- decode.field(4, decode.optional(decode.string))
      use thought_ms <- decode.field(5, decode.optional(decode.int))
      use row_class <- decode.field(6, decode.optional(decode.string))
      use turn_id <- decode.field(7, decode.optional(decode.string))
      use calls_indexed <- decode.field(8, decode.int)
      use summary_indexed <- decode.field(9, decode.int)
      use phase <- decode.field(10, decode.optional(decode.string))
      use stamped <- decode.field(11, decode.int)
      use row_kind <- decode.field(12, decode.optional(decode.string))
      decode.success(RowsToMoveRow(
        seq:,
        payload:,
        raw_bytes:,
        timestamp:,
        provider:,
        thought_ms:,
        row_class:,
        turn_id:,
        calls_indexed:,
        summary_indexed:,
        phase:,
        stamped:,
        row_kind:,
      ))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/shell_positions.sql
pub type ShellPositionsRow {
  ShellPositionsRow(old_seq: Int, new_seq: Int)
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/shell_positions.sql
pub fn shell_positions(
  db db: sqlight.Connection,
  source source: String,
) -> Result(List(ShellPositionsRow), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT m.old_seq,m.new_seq FROM shell_commands c JOIN transcript_move_map m ON m.old_seq=c.history_seq WHERE c.session=@source",
    on: db,
    with: [sqlight.text(source)],
    expecting: {
      use old_seq <- decode.field(0, decode.int)
      use new_seq <- decode.field(1, decode.int)
      decode.success(ShellPositionsRow(old_seq:, new_seq:))
    },
  )
}

/// Generated from src/albedo/records/history/conversation/move_map/sql/stage.sql
pub fn stage(
  db db: sqlight.Connection,
  moves moves: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO transcript_move_map(old_seq,new_seq) SELECT json_extract(value,'$[0]'),json_extract(value,'$[1]') FROM json_each(@moves) ORDER BY key",
    on: db,
    with: [sqlight.text(moves)],
  )
}
