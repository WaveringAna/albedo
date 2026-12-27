import albedo_sqlite
import albedo_sqlite/marmot_script
import sqlight

/// Generated from src/albedo/records/storage/migrations/session_prompts/legacy/sql/clear_column.sql
pub fn clear_column(column column: String) -> String {
  column <> " = NULL"
}

/// Generated from src/albedo/records/storage/migrations/session_prompts/legacy/sql/clear_page.sql
pub fn clear_page(
  db db: sqlight.Connection,
  after after: String,
  through through: String,
  assignments assignments: String,
  columns columns: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "-- albedo: binds after:TEXT, through:TEXT\nUPDATE sessions\nSET "
      <> assignments
      <> "\nWHERE id > @after AND id <= @through\n  AND COALESCE("
      <> columns
      <> ", NULL) IS NOT NULL;",
    on: db,
    with: [sqlight.text(after), sqlight.text(through)],
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompts/legacy/sql/copy_known.sql
pub fn copy_known(
  db db: sqlight.Connection,
  after after: String,
  through through: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_prompts(session, kind, instructions, context, tools) SELECT id, 'known', known_instructions, known_context, known_tools FROM sessions WHERE id > @after AND id <= @through AND known_instructions IS NOT NULL AND known_context IS NOT NULL AND known_tools IS NOT NULL ON CONFLICT(session, kind) DO UPDATE SET instructions = excluded.instructions, context = excluded.context, tools = excluded.tools",
    on: db,
    with: [sqlight.text(after), sqlight.text(through)],
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompts/legacy/sql/copy_pinned.sql
pub fn copy_pinned(
  db db: sqlight.Connection,
  after after: String,
  through through: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_prompts(session, kind, instructions, context, head) SELECT id, 'pinned', pinned_instructions, pinned_context, COALESCE(pinned_head, 0) FROM sessions WHERE id > @after AND id <= @through AND pinned_instructions IS NOT NULL AND pinned_context IS NOT NULL ON CONFLICT(session, kind) DO UPDATE SET instructions = excluded.instructions, context = excluded.context, head = excluded.head",
    on: db,
    with: [sqlight.text(after), sqlight.text(through)],
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompts/legacy/sql/copy_pinned_without_head.sql
pub fn copy_pinned_without_head(
  db db: sqlight.Connection,
  after after: String,
  through through: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_prompts(session, kind, instructions, context, head) SELECT id, 'pinned', pinned_instructions, pinned_context, 0 FROM sessions WHERE id > @after AND id <= @through AND pinned_instructions IS NOT NULL AND pinned_context IS NOT NULL ON CONFLICT(session, kind) DO UPDATE SET instructions = excluded.instructions, context = excluded.context, head = excluded.head",
    on: db,
    with: [sqlight.text(after), sqlight.text(through)],
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompts/legacy/sql/drop_known_context.sql
pub fn drop_known_context(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/session_prompts/legacy/sql/drop_known_context.sql",
      "ALTER TABLE sessions DROP COLUMN known_context;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompts/legacy/sql/drop_known_instructions.sql
pub fn drop_known_instructions(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/session_prompts/legacy/sql/drop_known_instructions.sql",
      "ALTER TABLE sessions DROP COLUMN known_instructions;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompts/legacy/sql/drop_known_tools.sql
pub fn drop_known_tools(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/session_prompts/legacy/sql/drop_known_tools.sql",
      "ALTER TABLE sessions DROP COLUMN known_tools;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompts/legacy/sql/drop_pinned_context.sql
pub fn drop_pinned_context(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/session_prompts/legacy/sql/drop_pinned_context.sql",
      "ALTER TABLE sessions DROP COLUMN pinned_context;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompts/legacy/sql/drop_pinned_head.sql
pub fn drop_pinned_head(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/session_prompts/legacy/sql/drop_pinned_head.sql",
      "ALTER TABLE sessions DROP COLUMN pinned_head;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/session_prompts/legacy/sql/drop_pinned_instructions.sql
pub fn drop_pinned_instructions(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/session_prompts/legacy/sql/drop_pinned_instructions.sql",
      "ALTER TABLE sessions DROP COLUMN pinned_instructions;",
    ),
    on: db,
  )
}
