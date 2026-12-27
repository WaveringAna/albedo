import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_discord/messages/memory/sql/attachment.sql
pub type AttachmentRow {
  AttachmentRow(bot: Option(String), epoch: Option(String))
}

/// Generated from src/albedo_ext_discord/messages/memory/sql/attachment.sql
pub fn attachment(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(AttachmentRow), String) {
  albedo_sqlite.rows(
    "SELECT (SELECT id FROM discord_bots WHERE session=@session) AS bot, (SELECT epoch FROM discord_memory_epochs WHERE session=@session) AS epoch",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use bot <- decode.field(0, decode.optional(decode.string))
      use epoch <- decode.field(1, decode.optional(decode.string))
      decode.success(AttachmentRow(bot:, epoch:))
    },
  )
}

/// Generated from src/albedo_ext_discord/messages/memory/sql/initialise.sql
pub fn initialise(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_discord/messages/memory/sql/initialise.sql",
      "CREATE TABLE IF NOT EXISTS discord_memory_epochs (\n  session TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,\n  epoch TEXT NOT NULL\n);\nCREATE TRIGGER IF NOT EXISTS discord_memory_attached AFTER INSERT ON discord_bots\nBEGIN\n  INSERT OR IGNORE INTO discord_memory_epochs(session,epoch)\n  VALUES(NEW.session,lower(hex(randomblob(16))));\nEND;\nCREATE TRIGGER IF NOT EXISTS discord_memory_detached AFTER DELETE ON discord_bots\nBEGIN\n  UPDATE discord_memory_epochs SET epoch=lower(hex(randomblob(16))) WHERE session=OLD.session;\nEND;\nCREATE TRIGGER IF NOT EXISTS discord_memory_token_changed\nAFTER UPDATE OF token ON discord_bots WHEN OLD.token<>NEW.token\nBEGIN\n  UPDATE discord_memory_epochs SET epoch=lower(hex(randomblob(16))) WHERE session=NEW.session;\nEND;\nCREATE TABLE IF NOT EXISTS discord_memory_routes (\n  session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n  bot TEXT NOT NULL, bot_user TEXT NOT NULL, recall INTEGER NOT NULL,\n  channel TEXT NOT NULL, message TEXT NOT NULL, author TEXT NOT NULL,\n  parent TEXT, dm INTEGER NOT NULL, mentioned INTEGER NOT NULL, epoch TEXT NOT NULL,\n  PRIMARY KEY(bot,channel,message)\n);\nCREATE INDEX IF NOT EXISTS discord_memory_recalled ON discord_memory_routes(channel,message,bot_user) WHERE recall=1;\nCREATE INDEX IF NOT EXISTS discord_memory_routes_session ON discord_memory_routes(session);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_discord/messages/memory/sql/private_reply.sql
pub fn private_reply(
  db db: sqlight.Connection,
  channel channel: String,
  source source: String,
  author author: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS found FROM discord_memory_routes WHERE channel=@channel AND message=@source AND recall=1 AND bot_user=@author LIMIT 1",
    on: db,
    with: [sqlight.text(channel), sqlight.text(source), sqlight.text(author)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_discord/messages/memory/sql/remember_route.sql
pub fn remember_route(
  db db: sqlight.Connection,
  recall recall: Int,
  channel channel: String,
  message message: String,
  author author: String,
  parent parent: Option(String),
  dm dm: Int,
  mentioned mentioned: Int,
  bot bot: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "INSERT INTO discord_memory_routes(session,bot,bot_user,recall,channel,message,author,parent,dm,mentioned,epoch) SELECT b.session,b.id,COALESCE(b.user_id,b.application_id,''),@recall,@channel,@message,@author,@parent,@dm,@mentioned,COALESCE(e.epoch,'') FROM discord_bots b LEFT JOIN discord_memory_epochs e ON e.session=b.session WHERE b.id=@bot AND b.enabled=1 ON CONFLICT(bot,channel,message) DO NOTHING RETURNING message",
    on: db,
    with: [
      sqlight.int(recall),
      sqlight.text(channel),
      sqlight.text(message),
      sqlight.text(author),
      sqlight.nullable(sqlight.text, parent),
      sqlight.int(dm),
      sqlight.int(mentioned),
      sqlight.text(bot),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_discord/messages/memory/sql/reply_route.sql
pub type ReplyRouteRow {
  ReplyRouteRow(
    token: String,
    token_ref: Option(String),
    owner_id: String,
    author: String,
    parent: Option(String),
    dm: Int,
    mentioned: Int,
    recall: Int,
  )
}

/// Generated from src/albedo_ext_discord/messages/memory/sql/reply_route.sql
pub fn reply_route(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
  message message: String,
  session session: String,
) -> Result(List(ReplyRouteRow), String) {
  albedo_sqlite.rows(
    "SELECT b.token,b.token_ref,b.owner_id,r.author,r.parent,r.dm,r.mentioned,r.recall FROM discord_memory_routes r JOIN discord_bots b ON b.id=r.bot LEFT JOIN discord_memory_epochs e ON e.session=b.session WHERE r.bot=@bot AND r.channel=@channel AND r.message=@message AND b.session=@session AND b.enabled=1 AND r.session=b.session AND r.epoch=COALESCE(e.epoch,'')",
    on: db,
    with: [
      sqlight.text(bot),
      sqlight.text(channel),
      sqlight.text(message),
      sqlight.text(session),
    ],
    expecting: {
      use token <- decode.field(0, decode.string)
      use token_ref <- decode.field(1, decode.optional(decode.string))
      use owner_id <- decode.field(2, decode.string)
      use author <- decode.field(3, decode.string)
      use parent <- decode.field(4, decode.optional(decode.string))
      use dm <- decode.field(5, decode.int)
      use mentioned <- decode.field(6, decode.int)
      use recall <- decode.field(7, decode.int)
      decode.success(ReplyRouteRow(
        token:,
        token_ref:,
        owner_id:,
        author:,
        parent:,
        dm:,
        mentioned:,
        recall:,
      ))
    },
  )
}

/// Generated from src/albedo_ext_discord/messages/memory/sql/rotate_epoch.sql
pub fn rotate_epoch(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO discord_memory_epochs(session,epoch) VALUES(@session,lower(hex(randomblob(16)))) ON CONFLICT(session) DO UPDATE SET epoch=excluded.epoch",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_discord/messages/memory/sql/seed_epoch.sql
pub fn seed_epoch(
  db db: sqlight.Connection,
  session session: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO discord_memory_epochs(session,epoch) VALUES(@session,lower(hex(randomblob(16))))",
    on: db,
    with: [sqlight.nullable(sqlight.text, session)],
  )
}

/// Generated from src/albedo_ext_discord/messages/memory/sql/untracked_bots.sql
pub fn untracked_bots(
  db db: sqlight.Connection,
) -> Result(List(Option(String)), String) {
  albedo_sqlite.rows(
    "SELECT b.session FROM discord_bots b LEFT JOIN discord_memory_epochs e ON e.session=b.session WHERE e.session IS NULL",
    on: db,
    with: [],
    expecting: decode.field(0, decode.optional(decode.string), decode.success),
  )
}
