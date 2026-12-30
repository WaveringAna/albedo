import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/records/storage/transcript/transcript_text/sql/clear_pending.sql
pub fn clear_pending(
  db db: sqlight.Connection,
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM transcript_text_pending WHERE seq>=@seq",
    on: db,
    with: [sqlight.int(seq)],
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_text/sql/insert_batch.sql
pub fn insert_batch(
  db db: sqlight.Connection,
  entries entries: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO transcript_text(rowid, text) SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]') FROM json_each(@entries) ORDER BY key",
    on: db,
    with: [sqlight.text(entries)],
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_text/sql/install_index.sql
pub fn install_index(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/transcript/transcript_text/sql/install_index.sql",
      "CREATE VIRTUAL TABLE transcript_text USING fts5(text,tokenize='trigram',detail='none',content='',contentless_delete=1);\nINSERT INTO transcript_text(transcript_text,rank) VALUES('automerge',8);\nCREATE TABLE IF NOT EXISTS transcript_text_pending(seq INTEGER PRIMARY KEY);\nINSERT INTO transcript_text_pending(seq) SELECT seq FROM transcript;\nCREATE TRIGGER IF NOT EXISTS transcript_text_insert AFTER INSERT ON transcript BEGIN INSERT OR IGNORE INTO transcript_text_pending(seq) VALUES(NEW.seq); END;\nCREATE TRIGGER IF NOT EXISTS transcript_text_update AFTER UPDATE OF payload ON transcript\nWHEN NEW.payload_id IS NULL BEGIN DELETE FROM transcript_text WHERE rowid=OLD.seq; INSERT OR IGNORE INTO transcript_text_pending(seq) VALUES(NEW.seq); END;\nCREATE TRIGGER IF NOT EXISTS transcript_text_delete AFTER DELETE ON transcript BEGIN DELETE FROM transcript_text WHERE rowid=OLD.seq; DELETE FROM transcript_text_pending WHERE seq=OLD.seq; END;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_text/sql/installed.sql
pub fn installed(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) AS count FROM sqlite_master WHERE name = 'transcript_text'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_text/sql/pending.sql
pub type PendingRow {
  PendingRow(seq: Int, payload: BitArray)
}

/// Generated from src/albedo/records/storage/transcript/transcript_text/sql/pending.sql
pub fn pending(
  db db: sqlight.Connection,
  limit limit: Int,
  bytes bytes: Int,
) -> Result(List(PendingRow), String) {
  albedo_sqlite.rows(
    "SELECT seq, CAST(body AS BLOB) AS payload FROM transcript_contents WHERE seq IN ( SELECT seq FROM ( SELECT seq, size, SUM(size) OVER (ORDER BY seq DESC) AS through FROM ( SELECT p.seq, COALESCE(t.raw_bytes,length(t.payload)) AS size FROM transcript_text_pending p JOIN transcript t ON t.seq = p.seq ORDER BY p.seq DESC LIMIT @limit ) ) WHERE through - size < @bytes ) ORDER BY seq DESC",
    on: db,
    with: [sqlight.int(limit), sqlight.int(bytes)],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(PendingRow(seq:, payload:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_text/sql/pending_size.sql
pub type PendingSizeRow {
  PendingSizeRow(row_count: Int, bytes: Int)
}

/// Generated from src/albedo/records/storage/transcript/transcript_text/sql/pending_size.sql
pub fn pending_size(
  db db: sqlight.Connection,
  limit limit: Int,
) -> Result(List(PendingSizeRow), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) AS row_count, CAST(COALESCE(SUM(size),0) AS INTEGER) AS bytes FROM ( SELECT COALESCE(t.raw_bytes,length(t.payload)) AS size FROM transcript_text_pending p JOIN transcript t ON t.seq = p.seq ORDER BY p.seq DESC LIMIT @limit )",
    on: db,
    with: [sqlight.int(limit)],
    expecting: {
      use row_count <- decode.field(0, decode.int)
      use bytes <- decode.field(1, decode.int)
      decode.success(PendingSizeRow(row_count:, bytes:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_text/sql/reindex_rewritten_rows.sql
pub fn reindex_rewritten_rows(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/transcript/transcript_text/sql/reindex_rewritten_rows.sql",
      "CREATE TRIGGER IF NOT EXISTS transcript_text_update AFTER UPDATE OF payload ON transcript\nWHEN NEW.payload_id IS NULL BEGIN DELETE FROM transcript_text WHERE rowid=OLD.seq; INSERT OR IGNORE INTO transcript_text_pending(seq) VALUES(NEW.seq); END;",
    ),
    on: db,
  )
}
