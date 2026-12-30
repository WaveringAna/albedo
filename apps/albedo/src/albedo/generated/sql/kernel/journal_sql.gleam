import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/kernel/journal/sql/get.sql
///   src/albedo/kernel/journal/sql/newest_call_cell.sql
///   src/albedo/kernel/journal/sql/recent.sql
pub type CellRow {
  CellRow(
    id: String,
    session: String,
    source: String,
    source_frame: Option(BitArray),
    payload: Option(BitArray),
    started: Int,
    parent: Option(String),
    output_hash: Option(BitArray),
    output_row: Option(BitArray),
  )
}

fn cell_row_decoder() -> decode.Decoder(CellRow) {
  use id <- decode.field(0, decode.string)
  use session <- decode.field(1, decode.string)
  use source <- decode.field(2, decode.string)
  use source_frame <- decode.field(3, decode.optional(decode.bit_array))
  use payload <- decode.field(4, decode.optional(decode.bit_array))
  use started <- decode.field(5, decode.int)
  use parent <- decode.field(6, decode.optional(decode.string))
  use output_hash <- decode.field(7, decode.optional(decode.bit_array))
  use output_row <- decode.field(8, decode.optional(decode.bit_array))
  decode.success(CellRow(
    id:,
    session:,
    source:,
    source_frame:,
    payload:,
    started:,
    parent:,
    output_hash:,
    output_row:,
  ))
}

/// Generated from src/albedo/kernel/journal/sql/add_cell_storage.sql
pub fn add_cell_storage(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/kernel/journal/sql/add_cell_storage.sql",
      #("cells", [
        #("source_frame", "ALTER TABLE cells ADD COLUMN source_frame BLOB;"),
        #("output_seq", "ALTER TABLE cells ADD COLUMN output_seq INTEGER;"),
        #("output_copy", "ALTER TABLE cells ADD COLUMN output_copy BLOB;"),
        #("output_hash", "ALTER TABLE cells ADD COLUMN output_hash BLOB;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/kernel/journal/sql/add_cells_start_call.sql
pub fn add_cells_start_call(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/kernel/journal/sql/add_cells_start_call.sql",
      #("cells", [
        #("start_call", "ALTER TABLE cells ADD COLUMN start_call TEXT;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/kernel/journal/sql/begin_named.sql
pub fn begin_named(
  db db: sqlight.Connection,
  id id: Option(String),
  session session: String,
  source source: String,
  source_frame source_frame: Option(BitArray),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO cells(id,session,source,source_frame,status) VALUES(@id,@session,@source,@source_frame,'saved')",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, id),
      sqlight.text(session),
      sqlight.text(source),
      sqlight.nullable(sqlight.blob, source_frame),
    ],
  )
}

/// Generated from src/albedo/kernel/journal/sql/clear_media.sql
pub fn clear_media(
  db db: sqlight.Connection,
  cell cell: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM cell_host_media WHERE cell = @cell",
    on: db,
    with: [sqlight.text(cell)],
  )
}

/// Generated from src/albedo/kernel/journal/sql/create_journal_tables.sql
pub fn create_journal_tables(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/kernel/journal/sql/create_journal_tables.sql",
      "CREATE TABLE IF NOT EXISTS cells (\n      id TEXT PRIMARY KEY, session TEXT NOT NULL, source TEXT NOT NULL,\n      status TEXT NOT NULL CHECK(status IN ('saved','finished')),\n      started INTEGER NOT NULL DEFAULT 0 CHECK(started IN (0,1)),\n      parent TEXT REFERENCES cells(id),\n      payload BLOB,\n      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),\n      CHECK((status='saved' AND payload IS NULL) OR (status='finished' AND payload IS NOT NULL))\n    ); CREATE INDEX IF NOT EXISTS cells_session ON cells(session); CREATE INDEX IF NOT EXISTS cells_unfinished ON cells(session) WHERE status='saved' AND started=1; CREATE INDEX IF NOT EXISTS cells_images ON cells(session) WHERE payload IS NOT NULL AND instr(payload,CAST('stored_data' AS BLOB))>0; CREATE INDEX IF NOT EXISTS cells_parent ON cells(parent) WHERE parent IS NOT NULL; CREATE TABLE IF NOT EXISTS cell_traces(id TEXT PRIMARY KEY REFERENCES cells(id),payload BLOB NOT NULL);\n\nCREATE TABLE IF NOT EXISTS cell_host_media (\n  receipt TEXT PRIMARY KEY NOT NULL,\n  session TEXT NOT NULL,\n  cell TEXT NOT NULL REFERENCES cells(id) ON DELETE CASCADE,\n  payload BLOB NOT NULL,\n  expires_at INTEGER NOT NULL\n) WITHOUT ROWID;\nCREATE INDEX IF NOT EXISTS cell_host_media_cell ON cell_host_media(cell);\nCREATE INDEX IF NOT EXISTS cell_host_media_session ON cell_host_media(session);\nCREATE INDEX IF NOT EXISTS cell_host_media_expiry ON cell_host_media(expires_at);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/kernel/journal/sql/exists.sql
pub fn exists(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS present FROM cells WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/kernel/journal/sql/expire_media.sql
pub fn expire_media(
  db db: sqlight.Connection,
  now now: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM cell_host_media WHERE expires_at <= @now",
    on: db,
    with: [sqlight.int(now)],
  )
}

/// Generated from src/albedo/kernel/journal/sql/finish_in.sql
pub fn finish_in(
  db db: sqlight.Connection,
  payload payload: Option(BitArray),
  id id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE cells SET status='finished',payload=? WHERE id=? AND status='saved' RETURNING id AS id",
    on: db,
    with: [sqlight.nullable(sqlight.blob, payload), sqlight.text(id)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/kernel/journal/sql/get.sql
pub fn get(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(CellRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, session AS session, source, source_frame, payload, started, parent, output_hash, COALESCE(output_copy, ( SELECT t.body FROM transcript_contents t WHERE t.seq=c.output_seq AND t.session=c.session )) AS output_row FROM cells c WHERE id = @id",
    on: db,
    with: [sqlight.text(id)],
    expecting: cell_row_decoder(),
  )
}

/// Generated from src/albedo/kernel/journal/sql/mark_started.sql
pub fn mark_started(
  db db: sqlight.Connection,
  call call: Option(String),
  id id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE cells SET started = 1, start_call = @call WHERE id = @id AND status = 'saved' AND (started = 0 OR start_call = @call) RETURNING id AS id",
    on: db,
    with: [sqlight.nullable(sqlight.text, call), sqlight.text(id)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/kernel/journal/sql/newest_call_cell.sql
pub fn newest_call_cell(
  db db: sqlight.Connection,
  base base: String,
  lower lower: String,
  upper upper: String,
) -> Result(List(CellRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, session AS session, source, source_frame, payload, started, parent, output_hash, COALESCE(output_copy, ( SELECT t.body FROM transcript_contents t WHERE t.seq=c.output_seq AND t.session=c.session )) AS output_row FROM cells c WHERE id = (SELECT id FROM cells WHERE id = @base OR (id >= @lower AND id < @upper) ORDER BY rowid DESC LIMIT 1)",
    on: db,
    with: [sqlight.text(base), sqlight.text(lower), sqlight.text(upper)],
    expecting: cell_row_decoder(),
  )
}

/// Generated from src/albedo/kernel/journal/sql/prepare.sql
pub fn prepare(
  db db: sqlight.Connection,
  id id: Option(String),
  session session: String,
  source source: String,
  source_frame source_frame: Option(BitArray),
  parent parent: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO cells(id,session,source,source_frame,status,parent) VALUES(@id,@session,@source,@source_frame,'saved',@parent)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, id),
      sqlight.text(session),
      sqlight.text(source),
      sqlight.nullable(sqlight.blob, source_frame),
      sqlight.nullable(sqlight.text, parent),
    ],
  )
}

/// Generated from src/albedo/kernel/journal/sql/read_media.sql
pub fn read_media(
  db db: sqlight.Connection,
  receipt receipt: String,
  session session: String,
  cell cell: String,
  now now: Int,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT payload FROM cell_host_media WHERE receipt = @receipt AND session = @session AND cell = @cell AND expires_at > @now",
    on: db,
    with: [
      sqlight.text(receipt),
      sqlight.text(session),
      sqlight.text(cell),
      sqlight.int(now),
    ],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/kernel/journal/sql/recent.sql
pub fn recent(
  db db: sqlight.Connection,
  session session: String,
  limit limit: Int,
) -> Result(List(CellRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, session AS session, source, source_frame, payload, started, parent, output_hash, COALESCE(output_copy, ( SELECT t.body FROM transcript_contents t WHERE t.seq=c.output_seq AND t.session=c.session )) AS output_row FROM cells c WHERE session = @session ORDER BY rowid DESC LIMIT @limit",
    on: db,
    with: [sqlight.text(session), sqlight.int(limit)],
    expecting: cell_row_decoder(),
  )
}

/// Generated from src/albedo/kernel/journal/sql/save_trace_in.sql
pub fn save_trace_in(
  db db: sqlight.Connection,
  id id: Option(String),
  payload payload: BitArray,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR REPLACE INTO cell_traces(id,payload) VALUES(?,?)",
    on: db,
    with: [sqlight.nullable(sqlight.text, id), sqlight.blob(payload)],
  )
}

/// Generated from src/albedo/kernel/journal/sql/saved_trace.sql
pub type SavedTraceRow {
  SavedTraceRow(payload: BitArray, session: String)
}

/// Generated from src/albedo/kernel/journal/sql/saved_trace.sql
pub fn saved_trace(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(SavedTraceRow), String) {
  albedo_sqlite.rows(
    "SELECT t.payload,c.session FROM cell_traces t JOIN cells c ON c.id=t.id WHERE t.id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use payload <- decode.field(0, decode.bit_array)
      use session <- decode.field(1, decode.string)
      decode.success(SavedTraceRow(payload:, session:))
    },
  )
}

/// Generated from src/albedo/kernel/journal/sql/selected_traces.sql
pub type SelectedTracesRow {
  SelectedTracesRow(id: String, payload: BitArray)
}

/// Generated from src/albedo/kernel/journal/sql/selected_traces.sql
pub fn selected_traces(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(SelectedTracesRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, payload FROM cell_traces WHERE id IN (SELECT CAST(value AS TEXT) FROM json_each(@ids))",
    on: db,
    with: [sqlight.text(ids)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(SelectedTracesRow(id:, payload:))
    },
  )
}

/// Generated from src/albedo/kernel/journal/sql/settle.sql
pub fn settle(
  db db: sqlight.Connection,
  id id: Option(String),
  session session: String,
  source source: String,
  source_frame source_frame: Option(BitArray),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO cells(id,session,source,source_frame,status) VALUES(@id,@session,@source,@source_frame,'saved')",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, id),
      sqlight.text(session),
      sqlight.text(source),
      sqlight.nullable(sqlight.blob, source_frame),
    ],
  )
}

/// Generated from src/albedo/kernel/journal/sql/stage_media.sql
pub fn stage_media(
  db db: sqlight.Connection,
  receipt receipt: String,
  session session: String,
  cell cell: String,
  payload payload: BitArray,
  expires_at expires_at: Int,
  cell_limit cell_limit: Int,
  bytes_limit bytes_limit: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "INSERT INTO cell_host_media(receipt, session, cell, payload, expires_at) SELECT @receipt, @session, @cell, @payload, @expires_at FROM cells WHERE id = @cell AND session = @session AND started = 1 AND status = 'saved' AND (SELECT count(*) FROM cell_host_media WHERE cell = @cell) < @cell_limit AND (SELECT coalesce(sum(length(payload)), 0) FROM cell_host_media WHERE session = @session) + length(@payload) <= @bytes_limit RETURNING receipt AS receipt",
    on: db,
    with: [
      sqlight.text(receipt),
      sqlight.text(session),
      sqlight.text(cell),
      sqlight.blob(payload),
      sqlight.int(expires_at),
      sqlight.int(cell_limit),
      sqlight.int(bytes_limit),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/kernel/journal/sql/traces_in.sql
pub fn traces_in(db db: sqlight.Connection) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT name AS name FROM sqlite_master WHERE type='table' AND name='cell_traces'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/kernel/journal/sql/unfinished.sql
pub type UnfinishedRow {
  UnfinishedRow(id: String, source: String, source_frame: Option(BitArray))
}

/// Generated from src/albedo/kernel/journal/sql/unfinished.sql
pub fn unfinished(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(UnfinishedRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, source, source_frame FROM cells WHERE session = @session AND status = 'saved' AND started = 1 ORDER BY rowid DESC",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use source <- decode.field(1, decode.string)
      use source_frame <- decode.field(2, decode.optional(decode.bit_array))
      decode.success(UnfinishedRow(id:, source:, source_frame:))
    },
  )
}
