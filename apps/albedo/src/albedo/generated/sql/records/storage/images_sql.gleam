import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/images/sql/fits.sql
///   src/albedo/records/storage/images/sql/message_images.sql
///   src/albedo/records/storage/images/sql/old_tool_images.sql
///   src/albedo/records/storage/images/sql/tool_images.sql
pub type ImagePayloadRow {
  ImagePayloadRow(seq: Int, payload: BitArray)
}

fn image_payload_row_decoder() -> decode.Decoder(ImagePayloadRow) {
  use seq <- decode.field(0, decode.int)
  use payload <- decode.field(1, decode.bit_array)
  decode.success(ImagePayloadRow(seq:, payload:))
}

/// Generated from src/albedo/records/storage/images/sql/add_copy_dimensions.sql
pub fn add_copy_dimensions(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/images/sql/add_copy_dimensions.sql",
      #("image_copies", [
        #(
          "width",
          "ALTER TABLE image_copies ADD COLUMN width INTEGER NOT NULL DEFAULT 0;",
        ),
        #(
          "height",
          "ALTER TABLE image_copies ADD COLUMN height INTEGER NOT NULL DEFAULT 0;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/storage/images/sql/all_image_payloads.sql
pub fn all_image_payloads(
  db db: sqlight.Connection,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT payload FROM transcript WHERE instr(payload,CAST('stored_data' AS BLOB))>0 UNION ALL SELECT context FROM session_prompts WHERE kind='pinned'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/records/storage/images/sql/blob_payload.sql
pub fn blob_payload(
  db db: sqlight.Connection,
  hash hash: String,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT data FROM images WHERE hash=@hash AND typeof(data)='blob'",
    on: db,
    with: [sqlight.text(hash)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/records/storage/images/sql/copy_metadata.sql
pub type CopyMetadataRow {
  CopyMetadataRow(
    mime_type: Option(String),
    hash: Option(String),
    bytes: Option(Int),
    width: Int,
    height: Int,
    failure: Option(String),
  )
}

/// Generated from src/albedo/records/storage/images/sql/copy_metadata.sql
pub fn copy_metadata(
  db db: sqlight.Connection,
  source source: String,
  profile profile: String,
  now now: Int,
) -> Result(List(CopyMetadataRow), String) {
  albedo_sqlite.rows(
    "SELECT mime_type, hash, CAST(length(data) AS INTEGER) AS bytes, width, height, failure FROM image_copies WHERE source=@source AND profile=@profile AND (retry_at IS NULL OR retry_at>@now)",
    on: db,
    with: [sqlight.text(source), sqlight.text(profile), sqlight.int(now)],
    expecting: {
      use mime_type <- decode.field(0, decode.optional(decode.string))
      use hash <- decode.field(1, decode.optional(decode.string))
      use bytes <- decode.field(2, decode.optional(decode.int))
      use width <- decode.field(3, decode.int)
      use height <- decode.field(4, decode.int)
      use failure <- decode.field(5, decode.optional(decode.string))
      decode.success(CopyMetadataRow(
        mime_type:,
        hash:,
        bytes:,
        width:,
        height:,
        failure:,
      ))
    },
  )
}

/// Generated from src/albedo/records/storage/images/sql/copy_payload.sql
pub fn copy_payload(
  db db: sqlight.Connection,
  source source: String,
  profile profile: String,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT data AS data FROM image_copies WHERE source=@source AND profile=@profile AND data IS NOT NULL",
    on: db,
    with: [sqlight.text(source), sqlight.text(profile)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/records/storage/images/sql/copy_source_exists.sql
pub fn copy_source_exists(
  db db: sqlight.Connection,
  source source: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT EXISTS(SELECT 1 FROM images WHERE hash=@source) AS present",
    on: db,
    with: [sqlight.text(source)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/images/sql/create_schema.sql
pub fn create_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/images/sql/create_schema.sql",
      "CREATE TABLE IF NOT EXISTS images(hash TEXT PRIMARY KEY,data BLOB NOT NULL); CREATE INDEX IF NOT EXISTS images_text_data ON images(hash) WHERE typeof(data)='text'; CREATE TABLE IF NOT EXISTS image_thumbnails(hash TEXT NOT NULL REFERENCES images(hash) ON DELETE CASCADE,edge INTEGER NOT NULL,mime_type TEXT NOT NULL,data BLOB NOT NULL,PRIMARY KEY(hash,edge)); CREATE TABLE IF NOT EXISTS image_copies(source TEXT NOT NULL REFERENCES images(hash) ON DELETE CASCADE,profile TEXT NOT NULL,mime_type TEXT,hash TEXT,data BLOB,failure TEXT,retry_at INTEGER,PRIMARY KEY(source,profile)); CREATE TABLE IF NOT EXISTS migrations(name TEXT PRIMARY KEY,applied_at INTEGER NOT NULL);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/images/sql/delete_copies.sql
pub fn delete_copies(
  db db: sqlight.Connection,
  source source: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM image_copies WHERE source=@source",
    on: db,
    with: [sqlight.text(source)],
  )
}

/// Generated from src/albedo/records/storage/images/sql/delete_image.sql
pub fn delete_image(
  db db: sqlight.Connection,
  hash hash: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM images WHERE hash=@hash", on: db, with: [
    sqlight.text(hash),
  ])
}

/// Generated from src/albedo/records/storage/images/sql/delete_thumbnail.sql
pub fn delete_thumbnail(
  db db: sqlight.Connection,
  hash hash: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM image_thumbnails WHERE hash=@hash",
    on: db,
    with: [sqlight.text(hash)],
  )
}

/// Generated from src/albedo/records/storage/images/sql/fits.sql
pub fn fits(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ImagePayloadRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,payload FROM transcript WHERE session=@session AND row_class='image_fit'",
    on: db,
    with: [sqlight.text(session)],
    expecting: image_payload_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/images/sql/image_payloads.sql
pub fn image_payloads(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT payload FROM transcript WHERE session=@session AND instr(payload,CAST('stored_data' AS BLOB))>0",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/records/storage/images/sql/insert_image.sql
pub fn insert_image(
  db db: sqlight.Connection,
  hash hash: Option(String),
  data data: BitArray,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO images(hash,data) VALUES (@hash,@data)",
    on: db,
    with: [sqlight.nullable(sqlight.text, hash), sqlight.blob(data)],
  )
}

/// Generated from src/albedo/records/storage/images/sql/legacy_text_payload.sql
pub fn legacy_text_payload(
  db db: sqlight.Connection,
  hash hash: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT CAST(data AS TEXT) AS data FROM images WHERE hash=@hash AND typeof(data)='text'",
    on: db,
    with: [sqlight.text(hash)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/images/sql/message_image_payloads.sql
pub fn message_image_payloads(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT payload FROM transcript WHERE session=@session AND instr(payload,CAST('stored_data' AS BLOB))>0 AND row_class IS NOT 'image_fit'",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/records/storage/images/sql/message_images.sql
pub fn message_images(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ImagePayloadRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,payload FROM transcript WHERE session=@session AND instr(payload,CAST('stored_data' AS BLOB))>0 AND row_class IS NOT 'image_fit' ORDER BY seq",
    on: db,
    with: [sqlight.text(session)],
    expecting: image_payload_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/images/sql/old_image_sessions.sql
pub fn old_image_sessions(
  db db: sqlight.Connection,
  cutoff cutoff: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT session FROM transcript WHERE instr(payload,CAST('stored_data' AS BLOB))>0 AND timestamp<@cutoff",
    on: db,
    with: [sqlight.int(cutoff)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/records/storage/images/sql/old_tool_images.sql
pub fn old_tool_images(
  db db: sqlight.Connection,
  session session: String,
  cutoff cutoff: Int,
) -> Result(List(ImagePayloadRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,payload FROM transcript WHERE session=@session AND instr(payload,CAST('stored_data' AS BLOB))>0 AND instr(payload,CAST('tool_output' AS BLOB))>0 AND timestamp<@cutoff",
    on: db,
    with: [sqlight.text(session), sqlight.int(cutoff)],
    expecting: image_payload_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/images/sql/restore_fit.sql
pub fn restore_fit(
  db db: sqlight.Connection,
  payload payload: BitArray,
  raw_bytes raw_bytes: Option(Int),
  row_kind row_kind: Option(String),
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript SET payload_id=NULL,payload=@payload,raw_bytes=@raw_bytes,row_class='user',row_kind=@row_kind WHERE seq=@seq",
    on: db,
    with: [
      sqlight.blob(payload),
      sqlight.nullable(sqlight.int, raw_bytes),
      sqlight.nullable(sqlight.text, row_kind),
      sqlight.int(seq),
    ],
  )
}

/// Generated from src/albedo/records/storage/images/sql/save_copy.sql
pub fn save_copy(
  db db: sqlight.Connection,
  source source: String,
  profile profile: String,
  mime_type mime_type: Option(String),
  hash hash: Option(String),
  data data: Option(BitArray),
  width width: Int,
  height height: Int,
  failure failure: Option(String),
  retry_at retry_at: Option(Int),
  due_before due_before: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO image_copies(source, profile, mime_type, hash, data, width, height, failure, retry_at) VALUES(@source, @profile, @mime_type, @hash, @data, @width, @height, @failure, @retry_at) ON CONFLICT(source, profile) DO UPDATE SET mime_type=excluded.mime_type, hash=excluded.hash, data=excluded.data, width=excluded.width, height=excluded.height, failure=excluded.failure, retry_at=excluded.retry_at WHERE image_copies.retry_at <= @due_before",
    on: db,
    with: [
      sqlight.text(source),
      sqlight.text(profile),
      sqlight.nullable(sqlight.text, mime_type),
      sqlight.nullable(sqlight.text, hash),
      sqlight.nullable(sqlight.blob, data),
      sqlight.int(width),
      sqlight.int(height),
      sqlight.nullable(sqlight.text, failure),
      sqlight.nullable(sqlight.int, retry_at),
      sqlight.int(due_before),
    ],
  )
}

/// Generated from src/albedo/records/storage/images/sql/save_thumbnail.sql
pub fn save_thumbnail(
  db db: sqlight.Connection,
  hash hash: String,
  edge edge: Int,
  mime_type mime_type: String,
  data data: BitArray,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO image_thumbnails(hash,edge,mime_type,data) VALUES(@hash,@edge,@mime_type,@data)",
    on: db,
    with: [
      sqlight.text(hash),
      sqlight.int(edge),
      sqlight.text(mime_type),
      sqlight.blob(data),
    ],
  )
}

/// Generated from src/albedo/records/storage/images/sql/thumbnail.sql
pub type ThumbnailRow {
  ThumbnailRow(mime_type: String, data: BitArray)
}

/// Generated from src/albedo/records/storage/images/sql/thumbnail.sql
pub fn thumbnail(
  db db: sqlight.Connection,
  hash hash: String,
  edge edge: Int,
) -> Result(List(ThumbnailRow), String) {
  albedo_sqlite.rows(
    "SELECT mime_type, data FROM image_thumbnails WHERE hash=@hash AND edge=@edge",
    on: db,
    with: [sqlight.text(hash), sqlight.int(edge)],
    expecting: {
      use mime_type <- decode.field(0, decode.string)
      use data <- decode.field(1, decode.bit_array)
      decode.success(ThumbnailRow(mime_type:, data:))
    },
  )
}

/// Generated from src/albedo/records/storage/images/sql/tool_images.sql
pub fn tool_images(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ImagePayloadRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,payload FROM transcript WHERE session=@session AND instr(payload,CAST('stored_data' AS BLOB))>0 AND instr(payload,CAST('tool_output' AS BLOB))>0",
    on: db,
    with: [sqlight.text(session)],
    expecting: image_payload_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/images/sql/write_transcript_payload.sql
pub fn write_transcript_payload(
  db db: sqlight.Connection,
  payload payload: BitArray,
  raw_bytes raw_bytes: Option(Int),
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript SET payload_id=NULL,payload=@payload,raw_bytes=@raw_bytes WHERE seq=@seq",
    on: db,
    with: [
      sqlight.blob(payload),
      sqlight.nullable(sqlight.int, raw_bytes),
      sqlight.int(seq),
    ],
  )
}
