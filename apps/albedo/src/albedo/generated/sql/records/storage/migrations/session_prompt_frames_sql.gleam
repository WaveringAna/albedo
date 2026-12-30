import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/storage/migrations/session_prompt_frames/sql/add_columns.sql
pub fn add_columns(db db: sqlight.Connection) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/migrations/session_prompt_frames/sql/add_columns.sql",
      #("session_prompts", [
        #(
          "instructions_packed",
          "ALTER TABLE session_prompts ADD COLUMN instructions_packed BLOB;",
        ),
        #(
          "context_packed",
          "ALTER TABLE session_prompts ADD COLUMN context_packed BLOB;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/storage/migrations/session_prompt_frames/sql/applied.sql
pub fn applied(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM migrations WHERE name = 'session_prompt_frames'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompt_frames/sql/mark_applied.sql
pub fn mark_applied(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO migrations(name, applied_at) VALUES('session_prompt_frames', unixepoch())",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompt_frames/sql/pack_prompt.sql
pub fn pack_prompt(
  db db: sqlight.Connection,
  instructions instructions: String,
  instructions_packed instructions_packed: Option(BitArray),
  context context: BitArray,
  context_packed context_packed: Option(BitArray),
  session session: String,
  kind kind: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE session_prompts SET instructions=@instructions, instructions_packed=@instructions_packed, context=@context, context_packed=@context_packed WHERE session=@session AND kind=@kind",
    on: db,
    with: [
      sqlight.text(instructions),
      sqlight.nullable(sqlight.blob, instructions_packed),
      sqlight.blob(context),
      sqlight.nullable(sqlight.blob, context_packed),
      sqlight.text(session),
      sqlight.text(kind),
    ],
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompt_frames/sql/plain_prompts.sql
pub type PlainPromptsRow {
  PlainPromptsRow(
    session: String,
    kind: String,
    instructions: String,
    context: BitArray,
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompt_frames/sql/plain_prompts.sql
pub fn plain_prompts(
  db db: sqlight.Connection,
  after_session after_session: String,
  after_kind after_kind: String,
  limit limit: Int,
) -> Result(List(PlainPromptsRow), String) {
  albedo_sqlite.rows(
    "SELECT session, kind, instructions, context FROM session_prompts WHERE (session, kind) > (@after_session, @after_kind) AND instructions_packed IS NULL AND context_packed IS NULL ORDER BY session, kind LIMIT @limit",
    on: db,
    with: [
      sqlight.text(after_session),
      sqlight.text(after_kind),
      sqlight.int(limit),
    ],
    expecting: {
      use session <- decode.field(0, decode.string)
      use kind <- decode.field(1, decode.string)
      use instructions <- decode.field(2, decode.string)
      use context <- decode.field(3, decode.bit_array)
      decode.success(PlainPromptsRow(session:, kind:, instructions:, context:))
    },
  )
}
