import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/storage/sessions/agent_conversations/sql/forget.sql
pub fn forget(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM agent_conversations WHERE session = :session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/records/storage/sessions/agent_conversations/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/sessions/agent_conversations/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS agent_conversations(\n  session TEXT PRIMARY KEY NOT NULL REFERENCES sessions(id),\n  profile TEXT NOT NULL,\n  conversation TEXT NOT NULL,\n  token TEXT NOT NULL\n);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/sessions/agent_conversations/sql/load.sql
pub type LoadRow {
  LoadRow(
    profile: String,
    conversation: String,
    token: String,
    through: Option(Int),
    used: Option(Int),
    size: Option(Int),
  )
}

/// Generated from src/albedo/records/storage/sessions/agent_conversations/sql/load.sql
pub fn load(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(LoadRow), String) {
  albedo_sqlite.rows(
    "SELECT profile, conversation, token, through, used, size FROM agent_conversations WHERE session = :session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use profile <- decode.field(0, decode.string)
      use conversation <- decode.field(1, decode.string)
      use token <- decode.field(2, decode.string)
      use through <- decode.field(3, decode.optional(decode.int))
      use used <- decode.field(4, decode.optional(decode.int))
      use size <- decode.field(5, decode.optional(decode.int))
      decode.success(LoadRow(
        profile:,
        conversation:,
        token:,
        through:,
        used:,
        size:,
      ))
    },
  )
}

/// Generated from src/albedo/records/storage/sessions/agent_conversations/sql/save.sql
pub fn save(
  db db: sqlight.Connection,
  session session: String,
  profile profile: String,
  conversation conversation: String,
  token token: String,
  through through: Option(Int),
  used used: Option(Int),
  size size: Option(Int),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO agent_conversations(session,profile,conversation,token,through,used,size) VALUES(:session,:profile,:conversation,:token,:through,:used,:size) ON CONFLICT(session) DO UPDATE SET profile=excluded.profile,conversation=excluded.conversation,token=excluded.token,through=excluded.through,used=excluded.used,size=excluded.size",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(profile),
      sqlight.text(conversation),
      sqlight.text(token),
      sqlight.nullable(sqlight.int, through),
      sqlight.nullable(sqlight.int, used),
      sqlight.nullable(sqlight.int, size),
    ],
  )
}

/// Generated from src/albedo/records/storage/sessions/agent_conversations/sql/upgrade_agent_conversations.sql
pub fn upgrade_agent_conversations(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/storage/sessions/agent_conversations/sql/upgrade_agent_conversations.sql",
      #("agent_conversations", [
        #(
          "through",
          "ALTER TABLE agent_conversations ADD COLUMN through INTEGER;",
        ),
        #("used", "ALTER TABLE agent_conversations ADD COLUMN used INTEGER;"),
        #("size", "ALTER TABLE agent_conversations ADD COLUMN size INTEGER;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
