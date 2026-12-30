import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/records/storage/migrations/session_context_blocks/sql/old_contexts.sql
pub type OldContextsRow {
  OldContextsRow(session: String, kind: String, context: BitArray)
}

/// Generated from src/albedo/records/storage/migrations/session_context_blocks/sql/old_contexts.sql
pub fn old_contexts(
  db db: sqlight.Connection,
  after_session after_session: String,
  after_kind after_kind: String,
  limit limit: Int,
) -> Result(List(OldContextsRow), String) {
  albedo_sqlite.rows(
    "SELECT session, kind, context FROM session_prompts WHERE (session, kind) > (@after_session, @after_kind) AND substr(context, 1, 1) != X'5B' AND octet_length(context) > 0 ORDER BY session, kind LIMIT @limit",
    on: db,
    with: [
      sqlight.text(after_session),
      sqlight.text(after_kind),
      sqlight.int(limit),
    ],
    expecting: {
      use session <- decode.field(0, decode.string)
      use kind <- decode.field(1, decode.string)
      use context <- decode.field(2, decode.bit_array)
      decode.success(OldContextsRow(session:, kind:, context:))
    },
  )
}

/// Generated from src/albedo/records/storage/migrations/session_context_blocks/sql/rewrite_context.sql
pub fn rewrite_context(
  db db: sqlight.Connection,
  context context: BitArray,
  session session: String,
  kind kind: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE session_prompts SET context=@context WHERE session=@session AND kind=@kind",
    on: db,
    with: [sqlight.blob(context), sqlight.text(session), sqlight.text(kind)],
  )
}
