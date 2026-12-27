import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_discord/messages/refs/sql/recorded_message.sql
pub type RecordedRow {
  RecordedRow(author_id: Option(String), deleted: Int)
}

fn recorded_row_decoder() -> decode.Decoder(RecordedRow) {
  use author_id <- decode.field(0, decode.optional(decode.string))
  use deleted <- decode.field(1, decode.int)
  decode.success(RecordedRow(author_id:, deleted:))
}

/// Generated from src/albedo_ext_discord/messages/refs/sql/add_deleted.sql
pub fn add_deleted(db db: sqlight.Connection) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_discord/messages/refs/sql/add_deleted.sql",
      #("discord_message_refs", [
        #(
          "deleted",
          "ALTER TABLE discord_message_refs ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0 CHECK(deleted IN (0,1));",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_ext_discord/messages/refs/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_discord/messages/refs/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS discord_channel_refs (\n bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,\n channel_id TEXT NOT NULL,\n ref INTEGER NOT NULL,\n guild_name TEXT,\n channel_name TEXT,\n PRIMARY KEY(bot,channel_id),\n UNIQUE(bot,ref)\n);\nCREATE TABLE IF NOT EXISTS discord_message_refs (\n bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,\n channel_id TEXT NOT NULL,\n number INTEGER NOT NULL,\n message_id TEXT NOT NULL,\n author_id TEXT,\n author_name TEXT,\n excerpt TEXT,\n deleted INTEGER NOT NULL DEFAULT 0 CHECK(deleted IN (0,1)),\n PRIMARY KEY(bot,channel_id,number),\n UNIQUE(bot,channel_id,message_id)\n);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_discord/messages/refs/sql/last_person_message.sql
pub type LastPersonMessageRow {
  LastPersonMessageRow(
    channel_id: String,
    author_id: Option(String),
    named: Int,
  )
}

/// Generated from src/albedo_ext_discord/messages/refs/sql/last_person_message.sql
pub fn last_person_message(
  db db: sqlight.Connection,
  bot bot: String,
) -> Result(List(LastPersonMessageRow), String) {
  albedo_sqlite.rows(
    "SELECT m.channel_id AS channel_id, m.author_id AS author_id, CASE WHEN c.guild_name IS NULL AND c.channel_name IS NULL THEN 0 ELSE 1 END AS named FROM discord_message_refs AS m JOIN discord_bots AS b ON b.id = m.bot LEFT JOIN discord_channel_refs AS c ON c.bot = m.bot AND c.channel_id = m.channel_id WHERE m.bot = @bot AND m.author_id IS NOT NULL AND (b.user_id IS NULL OR m.author_id != b.user_id) AND (b.application_id IS NULL OR m.author_id != b.application_id) AND ( m.author_id = b.owner_id OR EXISTS ( SELECT 1 FROM discord_allowed AS a WHERE a.bot = m.bot AND a.user_id = m.author_id ) OR EXISTS ( SELECT 1 FROM discord_instructors AS i WHERE i.bot = m.bot AND i.user_id = m.author_id ) ) ORDER BY length(m.message_id) DESC, m.message_id DESC LIMIT 1",
    on: db,
    with: [sqlight.text(bot)],
    expecting: {
      use channel_id <- decode.field(0, decode.string)
      use author_id <- decode.field(1, decode.optional(decode.string))
      use named <- decode.field(2, decode.int)
      decode.success(LastPersonMessageRow(channel_id:, author_id:, named:))
    },
  )
}

/// Generated from src/albedo_ext_discord/messages/refs/sql/mark_deleted.sql
pub fn mark_deleted(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
  message message: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE discord_message_refs SET deleted=1,excerpt=NULL WHERE bot=@bot AND channel_id=@channel AND message_id=@message",
    on: db,
    with: [sqlight.text(bot), sqlight.text(channel), sqlight.text(message)],
  )
}

/// Generated from src/albedo_ext_discord/messages/refs/sql/recorded_message.sql
pub fn recorded_message(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
  message message: String,
) -> Result(List(RecordedRow), String) {
  albedo_sqlite.rows(
    "SELECT author_id,deleted FROM discord_message_refs WHERE bot=@bot AND channel_id=@channel AND message_id=@message",
    on: db,
    with: [sqlight.text(bot), sqlight.text(channel), sqlight.text(message)],
    expecting: recorded_row_decoder(),
  )
}

/// Generated from src/albedo_ext_discord/messages/refs/sql/resolve_message.sql
pub fn resolve_message(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
  number number: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT message_id FROM discord_message_refs WHERE bot=@bot AND channel_id=@channel AND number=@number",
    on: db,
    with: [sqlight.text(bot), sqlight.text(channel), sqlight.int(number)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_discord/messages/refs/sql/upsert_channel.sql
pub type UpsertChannelRow {
  UpsertChannelRow(
    ref: Int,
    channel_name: Option(String),
    guild_name: Option(String),
  )
}

/// Generated from src/albedo_ext_discord/messages/refs/sql/upsert_channel.sql
pub fn upsert_channel(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
  guild guild: Option(String),
  name name: Option(String),
  observed observed: Int,
) -> Result(List(UpsertChannelRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO discord_channel_refs(bot,channel_id,ref,guild_name,channel_name) VALUES(@bot,@channel,(SELECT coalesce(max(ref),0)+1 FROM discord_channel_refs WHERE bot=@bot),@guild,@name) ON CONFLICT(bot,channel_id) DO UPDATE SET guild_name=CASE WHEN @observed=1 THEN coalesce(excluded.guild_name,guild_name) ELSE coalesce(guild_name,excluded.guild_name) END, channel_name=CASE WHEN @observed=1 THEN coalesce(excluded.channel_name,channel_name) ELSE coalesce(channel_name,excluded.channel_name) END RETURNING ref,channel_name,guild_name",
    on: db,
    with: [
      sqlight.text(bot),
      sqlight.text(channel),
      sqlight.nullable(sqlight.text, guild),
      sqlight.nullable(sqlight.text, name),
      sqlight.int(observed),
    ],
    expecting: {
      use ref <- decode.field(0, decode.int)
      use channel_name <- decode.field(1, decode.optional(decode.string))
      use guild_name <- decode.field(2, decode.optional(decode.string))
      decode.success(UpsertChannelRow(ref:, channel_name:, guild_name:))
    },
  )
}

/// Generated from src/albedo_ext_discord/messages/refs/sql/upsert_message.sql
pub type UpsertMessageRow {
  UpsertMessageRow(
    number: Int,
    author_id: Option(String),
    author_name: Option(String),
    excerpt: Option(String),
  )
}

/// Generated from src/albedo_ext_discord/messages/refs/sql/upsert_message.sql
pub fn upsert_message(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
  message message: String,
  author_id author_id: Option(String),
  author author: Option(String),
  excerpt excerpt: Option(String),
) -> Result(List(UpsertMessageRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO discord_message_refs(bot,channel_id,number,message_id,author_id,author_name,excerpt) VALUES(@bot,@channel,(SELECT coalesce(max(number),0)+1 FROM discord_message_refs WHERE bot=@bot AND channel_id=@channel),@message,@author_id,@author,@excerpt) ON CONFLICT(bot,channel_id,message_id) DO UPDATE SET author_id=coalesce(excluded.author_id,author_id), author_name=coalesce(excluded.author_name,author_name), excerpt=CASE WHEN deleted=0 THEN coalesce(excluded.excerpt,excerpt) END RETURNING number,author_id,author_name,excerpt",
    on: db,
    with: [
      sqlight.text(bot),
      sqlight.text(channel),
      sqlight.text(message),
      sqlight.nullable(sqlight.text, author_id),
      sqlight.nullable(sqlight.text, author),
      sqlight.nullable(sqlight.text, excerpt),
    ],
    expecting: {
      use number <- decode.field(0, decode.int)
      use author_id <- decode.field(1, decode.optional(decode.string))
      use author_name <- decode.field(2, decode.optional(decode.string))
      use excerpt <- decode.field(3, decode.optional(decode.string))
      decode.success(UpsertMessageRow(
        number:,
        author_id:,
        author_name:,
        excerpt:,
      ))
    },
  )
}
