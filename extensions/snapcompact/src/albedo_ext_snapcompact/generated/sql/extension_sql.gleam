import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_snapcompact/extension/sql/delete_session.sql
pub fn delete_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM snapcompact_archive WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_snapcompact/extension/sql/frames.sql
pub fn frames(
  db db: sqlight.Connection,
  key key: Option(String),
  hash hash: String,
  width width: Int,
  height height: Int,
  bytes bytes: Int,
  created_at created_at: Int,
  png png: Option(BitArray),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO snapcompact_frames(key,hash,data,width,height,bytes,created_at,png) VALUES(@key,@hash,'',@width,@height,@bytes,@created_at,@png)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, key),
      sqlight.text(hash),
      sqlight.int(width),
      sqlight.int(height),
      sqlight.int(bytes),
      sqlight.int(created_at),
      sqlight.nullable(sqlight.blob, png),
    ],
  )
}

/// Generated from src/albedo_ext_snapcompact/extension/sql/has_archive_table.sql
pub fn has_archive_table(
  db db: sqlight.Connection,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='snapcompact_archive') AS INTEGER) AS present",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_snapcompact/extension/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_snapcompact/extension/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS snapcompact_frames(key TEXT PRIMARY KEY,hash TEXT NOT NULL,data TEXT NOT NULL,width INTEGER NOT NULL,height INTEGER NOT NULL,bytes INTEGER NOT NULL,created_at INTEGER NOT NULL,png BLOB); CREATE INDEX IF NOT EXISTS snapcompact_frames_created ON snapcompact_frames(created_at);\nCREATE TABLE IF NOT EXISTS snapcompact_archive(session TEXT PRIMARY KEY,users INTEGER NOT NULL CHECK(users >= 0),fingerprint TEXT NOT NULL,text TEXT NOT NULL,dropped INTEGER NOT NULL CHECK(dropped >= 0),packed BLOB);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_snapcompact/extension/sql/known_rows.sql
pub type KnownRowsRow {
  KnownRowsRow(key: String, hash: String, width: Int, height: Int, bytes: Int)
}

/// Generated from src/albedo_ext_snapcompact/extension/sql/known_rows.sql
pub fn known_rows(
  db db: sqlight.Connection,
  keys keys: String,
) -> Result(List(KnownRowsRow), String) {
  albedo_sqlite.rows(
    "SELECT key AS key,hash,width,height,bytes FROM snapcompact_frames WHERE key IN (SELECT value FROM json_each(@keys))",
    on: db,
    with: [sqlight.text(keys)],
    expecting: {
      use key <- decode.field(0, decode.string)
      use hash <- decode.field(1, decode.string)
      use width <- decode.field(2, decode.int)
      use height <- decode.field(3, decode.int)
      use bytes <- decode.field(4, decode.int)
      decode.success(KnownRowsRow(key:, hash:, width:, height:, bytes:))
    },
  )
}

/// Generated from src/albedo_ext_snapcompact/extension/sql/load_archive.sql
pub type LoadArchiveRow {
  LoadArchiveRow(
    users: Int,
    fingerprint: String,
    text: String,
    dropped: Int,
    packed: Option(BitArray),
  )
}

/// Generated from src/albedo_ext_snapcompact/extension/sql/load_archive.sql
pub fn load_archive(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(LoadArchiveRow), String) {
  albedo_sqlite.rows(
    "SELECT users,fingerprint,text,dropped,packed FROM snapcompact_archive WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use users <- decode.field(0, decode.int)
      use fingerprint <- decode.field(1, decode.string)
      use text <- decode.field(2, decode.string)
      use dropped <- decode.field(3, decode.int)
      use packed <- decode.field(4, decode.optional(decode.bit_array))
      decode.success(LoadArchiveRow(
        users:,
        fingerprint:,
        text:,
        dropped:,
        packed:,
      ))
    },
  )
}

/// Generated from src/albedo_ext_snapcompact/extension/sql/prune_frames.sql
pub fn prune_frames(
  db db: sqlight.Connection,
  cutoff cutoff: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM snapcompact_frames WHERE created_at < @cutoff",
    on: db,
    with: [sqlight.int(cutoff)],
  )
}

/// Generated from src/albedo_ext_snapcompact/extension/sql/read_data.sql
pub type ReadDataRow {
  ReadDataRow(hash: String, data: String, png: Option(BitArray))
}

/// Generated from src/albedo_ext_snapcompact/extension/sql/read_data.sql
pub fn read_data(
  db db: sqlight.Connection,
  key key: String,
) -> Result(List(ReadDataRow), String) {
  albedo_sqlite.rows(
    "SELECT hash,data,png FROM snapcompact_frames WHERE key=@key",
    on: db,
    with: [sqlight.text(key)],
    expecting: {
      use hash <- decode.field(0, decode.string)
      use data <- decode.field(1, decode.string)
      use png <- decode.field(2, decode.optional(decode.bit_array))
      decode.success(ReadDataRow(hash:, data:, png:))
    },
  )
}

/// Generated from src/albedo_ext_snapcompact/extension/sql/save_archive.sql
pub fn save_archive(
  db db: sqlight.Connection,
  session session: Option(String),
  users users: Int,
  fingerprint fingerprint: String,
  text text: String,
  dropped dropped: Int,
  packed packed: Option(BitArray),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO snapcompact_archive(session,users,fingerprint,text,dropped,packed) VALUES(@session,@users,@fingerprint,@text,@dropped,@packed) ON CONFLICT(session) DO UPDATE SET users=excluded.users,fingerprint=excluded.fingerprint,text=excluded.text,dropped=excluded.dropped,packed=excluded.packed",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, session),
      sqlight.int(users),
      sqlight.text(fingerprint),
      sqlight.text(text),
      sqlight.int(dropped),
      sqlight.nullable(sqlight.blob, packed),
    ],
  )
}
