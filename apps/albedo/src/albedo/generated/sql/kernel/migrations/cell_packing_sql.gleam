import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/kernel/migrations/cell_packing/sql/applied.sql
pub fn applied(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS present FROM migrations WHERE name='cell_packing'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/kernel/migrations/cell_packing/sql/install_links.sql
pub fn install_links(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/kernel/migrations/cell_packing/sql/install_links.sql",
      "CREATE INDEX IF NOT EXISTS cells_output ON cells(output_seq) WHERE output_seq IS NOT NULL;\nCREATE TRIGGER IF NOT EXISTS cells_keep_deleted_output BEFORE DELETE ON transcript\nBEGIN\n  UPDATE cells SET output_copy=(SELECT body FROM transcript_contents WHERE seq=OLD.seq),\n                   output_seq=NULL\n  WHERE output_seq=OLD.seq AND session=OLD.session;\nEND;\nCREATE TRIGGER IF NOT EXISTS cells_keep_replaced_output BEFORE UPDATE OF payload ON transcript\nWHEN NEW.payload_id IS NULL AND (OLD.payload_id IS NOT NULL OR OLD.payload IS NOT NEW.payload)\nBEGIN\n  UPDATE cells SET output_copy=(SELECT body FROM transcript_contents WHERE seq=OLD.seq),\n                   output_seq=NULL\n  WHERE output_seq=OLD.seq AND session=OLD.session;\nEND;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/kernel/migrations/cell_packing/sql/outputs.sql
pub type OutputsRow {
  OutputsRow(seq: Int, session: String, payload: BitArray)
}

/// Generated from src/albedo/kernel/migrations/cell_packing/sql/outputs.sql
pub fn outputs(
  db db: sqlight.Connection,
  after after: Int,
) -> Result(List(OutputsRow), String) {
  albedo_sqlite.rows(
    "SELECT seq, session, CAST(body AS BLOB) AS payload FROM transcript_contents WHERE seq IN ( SELECT seq FROM ( SELECT seq, size, SUM(size) OVER (ORDER BY seq) AS through FROM ( SELECT seq, COALESCE(raw_bytes,length(payload)) AS size FROM transcript WHERE seq>@after AND row_class='other' AND COALESCE(raw_bytes,length(payload))>=512 ORDER BY seq LIMIT 128 ) ) WHERE through - size < 2097152 ) ORDER BY seq",
    on: db,
    with: [sqlight.int(after)],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use session <- decode.field(1, decode.string)
      use payload <- decode.field(2, decode.bit_array)
      decode.success(OutputsRow(seq:, session:, payload:))
    },
  )
}

/// Generated from src/albedo/kernel/migrations/cell_packing/sql/record_applied.sql
pub fn record_applied(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO migrations(name,applied_at) VALUES('cell_packing',unixepoch())",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/kernel/migrations/cell_packing/sql/sources.sql
pub type SourcesRow {
  SourcesRow(position: Int, source: String)
}

/// Generated from src/albedo/kernel/migrations/cell_packing/sql/sources.sql
pub fn sources(
  db db: sqlight.Connection,
  after after: Int,
) -> Result(List(SourcesRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(rowid AS INTEGER) AS position, source FROM cells WHERE rowid > (@after + 0) AND source_frame IS NULL AND octet_length(source)>=512 ORDER BY rowid LIMIT 32",
    on: db,
    with: [sqlight.int(after)],
    expecting: {
      use position <- decode.field(0, decode.int)
      use source <- decode.field(1, decode.string)
      decode.success(SourcesRow(position:, source:))
    },
  )
}

/// Generated from src/albedo/kernel/migrations/cell_packing/sql/store_source.sql
pub fn store_source(
  db db: sqlight.Connection,
  frame frame: Option(BitArray),
  position position: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE cells SET source='', source_frame=@frame WHERE rowid = (@position + 0)",
    on: db,
    with: [sqlight.nullable(sqlight.blob, frame), sqlight.int(position)],
  )
}
