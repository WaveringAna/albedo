import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/records/storage/migrations/image_store/sql/applied.sql
pub fn applied(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM migrations WHERE name = 'image_store'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/migrations/image_store/sql/legacy_blobs.sql
pub type LegacyBlobsRow {
  LegacyBlobsRow(hash: String, data: String)
}

/// Generated from src/albedo/records/storage/migrations/image_store/sql/legacy_blobs.sql
pub fn legacy_blobs(
  db db: sqlight.Connection,
  limit limit: Int,
) -> Result(List(LegacyBlobsRow), String) {
  albedo_sqlite.rows(
    "SELECT hash AS hash, CAST(data AS TEXT) AS data FROM images WHERE typeof(data) = 'text' LIMIT @limit",
    on: db,
    with: [sqlight.int(limit)],
    expecting: {
      use hash <- decode.field(0, decode.string)
      use data <- decode.field(1, decode.string)
      decode.success(LegacyBlobsRow(hash:, data:))
    },
  )
}

/// Generated from src/albedo/records/storage/migrations/image_store/sql/legacy_transcript.sql
pub type LegacyTranscriptRow {
  LegacyTranscriptRow(seq: Int, payload: BitArray)
}

/// Generated from src/albedo/records/storage/migrations/image_store/sql/legacy_transcript.sql
pub fn legacy_transcript(
  db db: sqlight.Connection,
  after after: Int,
  limit limit: Int,
) -> Result(List(LegacyTranscriptRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,payload FROM transcript WHERE seq>@after AND (instr(payload,CAST('user_image' AS BLOB))>0 OR instr(payload,CAST('tool_output' AS BLOB))>0) ORDER BY seq LIMIT @limit",
    on: db,
    with: [sqlight.int(after), sqlight.int(limit)],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(LegacyTranscriptRow(seq:, payload:))
    },
  )
}

/// Generated from src/albedo/records/storage/migrations/image_store/sql/mark_applied.sql
pub fn mark_applied(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO migrations(name,applied_at) VALUES('image_store',unixepoch())",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/storage/migrations/image_store/sql/pending_blobs.sql
pub fn pending_blobs(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(count(*) AS INTEGER) AS count FROM images WHERE typeof(data) = 'text'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/migrations/image_store/sql/pending_transcript.sql
pub fn pending_transcript(
  db db: sqlight.Connection,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(count(*) AS INTEGER) AS count FROM transcript WHERE instr(payload,CAST('user_image' AS BLOB))>0 OR instr(payload,CAST('tool_output' AS BLOB))>0",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/migrations/image_store/sql/rewrite_image_data.sql
pub fn rewrite_image_data(
  db db: sqlight.Connection,
  data data: BitArray,
  hash hash: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE images SET data=@data WHERE hash=@hash AND typeof(data)='text'",
    on: db,
    with: [sqlight.blob(data), sqlight.text(hash)],
  )
}
