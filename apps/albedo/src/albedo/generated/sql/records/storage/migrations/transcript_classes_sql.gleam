import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/storage/migrations/transcript_classes/sql/index_transcript_classes.sql
pub fn index_transcript_classes(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/transcript_classes/sql/index_transcript_classes.sql",
      "CREATE INDEX IF NOT EXISTS transcript_pending_class ON transcript(seq) WHERE row_class IS NULL; CREATE INDEX IF NOT EXISTS transcript_users ON transcript(session,seq) WHERE row_class IN ('user','image_fit'); CREATE INDEX IF NOT EXISTS transcript_fits ON transcript(session,seq) WHERE row_class='image_fit'",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/transcript_classes/sql/set_class.sql
pub fn set_class(
  db db: sqlight.Connection,
  row_class row_class: Option(String),
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript SET row_class=@row_class WHERE seq=@seq",
    on: db,
    with: [sqlight.nullable(sqlight.text, row_class), sqlight.int(seq)],
  )
}

/// Generated from src/albedo/records/storage/migrations/transcript_classes/sql/unclassified.sql
pub type UnclassifiedRow {
  UnclassifiedRow(seq: Int, payload: BitArray, session: String)
}

/// Generated from src/albedo/records/storage/migrations/transcript_classes/sql/unclassified.sql
pub fn unclassified(
  db db: sqlight.Connection,
) -> Result(List(UnclassifiedRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,CAST(body AS BLOB) AS payload,session FROM transcript_contents WHERE row_class IS NULL ORDER BY seq LIMIT 128",
    on: db,
    with: [],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use payload <- decode.field(1, decode.bit_array)
      use session <- decode.field(2, decode.string)
      decode.success(UnclassifiedRow(seq:, payload:, session:))
    },
  )
}
