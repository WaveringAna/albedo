import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/commands/shell_commands/sql/find_command.sql
///   src/albedo/records/commands/shell_commands/sql/history_commands.sql
///   src/albedo/records/commands/shell_commands/sql/pending_commands.sql
pub type StoredCommandRow {
  StoredCommandRow(
    id: String,
    command: String,
    status: String,
    exit_code: Option(Int),
    output: String,
    output_bytes: Int,
    truncated: Int,
    error: Option(String),
    history_seq: Option(Int),
    delivery: String,
  )
}

fn stored_command_row_decoder() -> decode.Decoder(StoredCommandRow) {
  use id <- decode.field(0, decode.string)
  use command <- decode.field(1, decode.string)
  use status <- decode.field(2, decode.string)
  use exit_code <- decode.field(3, decode.optional(decode.int))
  use output <- decode.field(4, decode.string)
  use output_bytes <- decode.field(5, decode.int)
  use truncated <- decode.field(6, decode.int)
  use error <- decode.field(7, decode.optional(decode.string))
  use history_seq <- decode.field(8, decode.optional(decode.int))
  use delivery <- decode.field(9, decode.string)
  decode.success(StoredCommandRow(
    id:,
    command:,
    status:,
    exit_code:,
    output:,
    output_bytes:,
    truncated:,
    error:,
    history_seq:,
    delivery:,
  ))
}

/// Generated from src/albedo/records/commands/shell_commands/sql/add_delivery_column.sql
pub fn add_delivery_column(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/commands/shell_commands/sql/add_delivery_column.sql",
      #("shell_commands", [
        #(
          "delivery",
          "ALTER TABLE shell_commands ADD COLUMN delivery TEXT NOT NULL DEFAULT 'unknown';",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/commands/shell_commands/sql/admit.sql
pub fn admit(
  db db: sqlight.Connection,
  session session: String,
  id id: String,
  command command: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO shell_commands(session,id,command,status,delivery) VALUES(?,?,?,'running','pending')",
    on: db,
    with: [sqlight.text(session), sqlight.text(id), sqlight.text(command)],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/append.sql
pub fn append(
  db db: sqlight.Connection,
  output output: String,
  output_bytes output_bytes: Int,
  truncated truncated: Int,
  session session: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE shell_commands SET output=?,output_bytes=?,truncated=? WHERE session=? AND id=?",
    on: db,
    with: [
      sqlight.text(output),
      sqlight.int(output_bytes),
      sqlight.int(truncated),
      sqlight.text(session),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/attach_in.sql
pub fn attach_in(
  db db: sqlight.Connection,
  history_seq history_seq: Option(Int),
  session session: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE shell_commands SET history_seq=? WHERE session=? AND id=?",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, history_seq),
      sqlight.text(session),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/copied_capture_ids.sql
pub fn copied_capture_ids(
  db db: sqlight.Connection,
  session session: String,
  history_seq history_seq: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id FROM shell_commands WHERE session=? AND history_seq=?",
    on: db,
    with: [sqlight.text(session), sqlight.int(history_seq)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/copy_fork_command.sql
pub fn copy_fork_command(
  db db: sqlight.Connection,
  branch branch: String,
  new_position new_position: String,
  source source: String,
  old_position old_position: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO shell_commands( session,id,command,status,exit_code,output,output_bytes,truncated,error,history_seq,delivery ) SELECT CAST(@branch AS TEXT),id,command,status,exit_code,output,output_bytes,truncated,error, CAST(@new_position AS INTEGER),delivery FROM shell_commands WHERE session=CAST(@source AS TEXT) AND history_seq=CAST(@old_position AS INTEGER)",
    on: db,
    with: [
      sqlight.text(branch),
      sqlight.text(new_position),
      sqlight.text(source),
      sqlight.text(old_position),
    ],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/copy_fork_output_chunks.sql
pub fn copy_fork_output_chunks(
  db db: sqlight.Connection,
  branch branch: String,
  source source: String,
  old_position old_position: Option(Int),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO shell_command_output(session,id,offset,content) SELECT CAST(@branch AS TEXT),o.id,o.offset,o.content FROM shell_command_output o JOIN shell_commands c ON c.session=o.session AND c.id=o.id WHERE c.session=CAST(@source AS TEXT) AND c.history_seq=CAST(@old_position AS INTEGER)",
    on: db,
    with: [
      sqlight.text(branch),
      sqlight.text(source),
      sqlight.nullable(sqlight.int, old_position),
    ],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/create_capture_tables.sql
pub fn create_capture_tables(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/commands/shell_commands/sql/create_capture_tables.sql",
      "CREATE TABLE IF NOT EXISTS shell_commands(session TEXT NOT NULL REFERENCES sessions(id),id TEXT NOT NULL,command TEXT NOT NULL,status TEXT NOT NULL,exit_code INTEGER,output TEXT NOT NULL DEFAULT '',output_bytes INTEGER NOT NULL DEFAULT 0,truncated INTEGER NOT NULL DEFAULT 0,error TEXT,history_seq INTEGER,delivery TEXT NOT NULL DEFAULT 'unknown',PRIMARY KEY(session,id)); CREATE INDEX IF NOT EXISTS shell_commands_pending ON shell_commands(session,history_seq); CREATE TABLE IF NOT EXISTS shell_command_output(session TEXT NOT NULL,id TEXT NOT NULL,offset INTEGER NOT NULL,content BLOB NOT NULL,PRIMARY KEY(session,id,offset),FOREIGN KEY(session,id) REFERENCES shell_commands(session,id) ON DELETE CASCADE);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/delete_session_shell_command_output.sql
pub fn delete_session_shell_command_output(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM shell_command_output WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/delete_session_shell_commands.sql
pub fn delete_session_shell_commands(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM shell_commands WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/find_command.sql
pub fn find_command(
  db db: sqlight.Connection,
  session session: String,
  id id: String,
) -> Result(List(StoredCommandRow), String) {
  albedo_sqlite.rows(
    "SELECT id,command,status,exit_code,output,output_bytes,truncated,error,history_seq,delivery FROM shell_commands WHERE session=@session AND id=@id",
    on: db,
    with: [sqlight.text(session), sqlight.text(id)],
    expecting: stored_command_row_decoder(),
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/finish.sql
pub fn finish(
  db db: sqlight.Connection,
  status status: String,
  exit_code exit_code: Option(Int),
  error error: Option(String),
  session session: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE shell_commands SET status=?,exit_code=?,error=? WHERE session=? AND id=? AND status='running'",
    on: db,
    with: [
      sqlight.text(status),
      sqlight.nullable(sqlight.int, exit_code),
      sqlight.nullable(sqlight.text, error),
      sqlight.text(session),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/history_commands.sql
pub fn history_commands(
  db db: sqlight.Connection,
  session session: String,
  first first: Int,
  last last: Int,
) -> Result(List(StoredCommandRow), String) {
  albedo_sqlite.rows(
    "SELECT id,command,status,exit_code,output,output_bytes,truncated,error,history_seq,delivery FROM shell_commands WHERE session=@session AND history_seq>=@first AND history_seq<=@last",
    on: db,
    with: [sqlight.text(session), sqlight.int(first), sqlight.int(last)],
    expecting: stored_command_row_decoder(),
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/index_delivery.sql
pub fn index_delivery(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/commands/shell_commands/sql/index_delivery.sql",
      "CREATE INDEX IF NOT EXISTS shell_commands_delivery ON shell_commands(session,delivery,history_seq)",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/insert_chunks.sql
pub fn insert_chunks(
  db db: sqlight.Connection,
  session session: String,
  id id: String,
  offset offset: Int,
  content content: BitArray,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO shell_command_output(session,id,offset,content) VALUES(?,?,?,?)",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(id),
      sqlight.int(offset),
      sqlight.blob(content),
    ],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/interrupt_orphans_in.sql
pub fn interrupt_orphans_in(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE shell_commands SET status='interrupted',error='session owner stopped before command completion' WHERE session=? AND status='running'",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/mark_delivered_in.sql
pub fn mark_delivered_in(
  db db: sqlight.Connection,
  session session: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE shell_commands SET delivery='delivered' WHERE session=? AND id=? AND delivery='pending' AND history_seq>0 AND status!='running'",
    on: db,
    with: [sqlight.text(session), sqlight.text(id)],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/mark_interrupted.sql
pub fn mark_interrupted(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE shell_commands SET status='interrupted',error='daemon stopped before command completion' WHERE status='running'",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/pending_commands.sql
pub fn pending_commands(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(StoredCommandRow), String) {
  albedo_sqlite.rows(
    "SELECT id,command,status,exit_code,output,output_bytes,truncated,error,history_seq,delivery FROM shell_commands WHERE session=@session AND history_seq IS NULL ORDER BY id LIMIT 32",
    on: db,
    with: [sqlight.text(session)],
    expecting: stored_command_row_decoder(),
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/recover_captures.sql
pub type RecoverCapturesRow {
  RecoverCapturesRow(
    session: String,
    id: String,
    output: String,
    output_bytes: Int,
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/recover_captures.sql
pub fn recover_captures(
  db db: sqlight.Connection,
) -> Result(List(RecoverCapturesRow), String) {
  albedo_sqlite.rows(
    "SELECT session,id,output,output_bytes FROM shell_commands WHERE status='running'",
    on: db,
    with: [],
    expecting: {
      use session <- decode.field(0, decode.string)
      use id <- decode.field(1, decode.string)
      use output <- decode.field(2, decode.string)
      use output_bytes <- decode.field(3, decode.int)
      decode.success(RecoverCapturesRow(session:, id:, output:, output_bytes:))
    },
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/save_recovered_capture.sql
pub fn save_recovered_capture(
  db db: sqlight.Connection,
  output output: String,
  output_bytes output_bytes: Int,
  session session: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE shell_commands SET output=?,output_bytes=? WHERE session=? AND id=?",
    on: db,
    with: [
      sqlight.text(output),
      sqlight.int(output_bytes),
      sqlight.text(session),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/stored_chunks.sql
pub type StoredChunksRow {
  StoredChunksRow(content: BitArray, offset: Int)
}

/// Generated from src/albedo/records/commands/shell_commands/sql/stored_chunks.sql
pub fn stored_chunks(
  db db: sqlight.Connection,
  session session: String,
  id id: String,
  offset offset: Int,
  end_offset end_offset: Int,
) -> Result(List(StoredChunksRow), String) {
  albedo_sqlite.rows(
    "SELECT content,offset FROM shell_command_output WHERE session=CAST(@session AS TEXT) AND id=@id AND offset>=COALESCE((SELECT MAX(o.offset) FROM shell_command_output o WHERE o.session=CAST(@session AS TEXT) AND o.id=@id AND o.offset<=@offset),0) AND offset<@end_offset AND offset+length(content)>@offset ORDER BY offset",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(id),
      sqlight.int(offset),
      sqlight.int(end_offset),
    ],
    expecting: {
      use content <- decode.field(0, decode.bit_array)
      use offset <- decode.field(1, decode.int)
      decode.success(StoredChunksRow(content:, offset:))
    },
  )
}

/// Generated from src/albedo/records/commands/shell_commands/sql/sweep_captures.sql
pub fn sweep_captures(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id FROM shell_commands WHERE session=?",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}
