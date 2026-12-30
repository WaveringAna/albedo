import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/storage/migrations/transcript_kinds/sql/index_transcript_kinds.sql
pub fn index_transcript_kinds(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/transcript_kinds/sql/index_transcript_kinds.sql",
      "CREATE INDEX IF NOT EXISTS transcript_pending_kind ON transcript(seq) WHERE row_class='user' AND row_kind IS NULL",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/transcript_kinds/sql/set_kind.sql
pub fn set_kind(
  db db: sqlight.Connection,
  row_kind row_kind: Option(String),
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript SET row_kind=@row_kind WHERE seq=@seq",
    on: db,
    with: [sqlight.nullable(sqlight.text, row_kind), sqlight.int(seq)],
  )
}

/// Generated from src/albedo/records/storage/migrations/transcript_kinds/sql/unclassified_users.sql
pub type UnclassifiedUsersRow {
  UnclassifiedUsersRow(seq: Int, payload: BitArray)
}

/// Generated from src/albedo/records/storage/migrations/transcript_kinds/sql/unclassified_users.sql
pub fn unclassified_users(
  db db: sqlight.Connection,
) -> Result(List(UnclassifiedUsersRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,CAST(body AS BLOB) AS payload FROM transcript_contents WHERE row_class='user' AND row_kind IS NULL ORDER BY seq LIMIT 128",
    on: db,
    with: [],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(UnclassifiedUsersRow(seq:, payload:))
    },
  )
}
