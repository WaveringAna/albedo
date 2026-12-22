import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_discord/card_store/sql/card.sql
///   src/albedo_ext_discord/card_store/sql/open_cards.sql
pub type CardRow {
  CardRow(
    set_id: String,
    bot: String,
    channel_id: String,
    message_id: String,
    draft: String,
    open: Int,
    session: String,
    owner_id: String,
  )
}

fn card_row_decoder() -> decode.Decoder(CardRow) {
  use set_id <- decode.field(0, decode.string)
  use bot <- decode.field(1, decode.string)
  use channel_id <- decode.field(2, decode.string)
  use message_id <- decode.field(3, decode.string)
  use draft <- decode.field(4, decode.string)
  use open <- decode.field(5, decode.int)
  use session <- decode.field(6, decode.string)
  use owner_id <- decode.field(7, decode.string)
  decode.success(CardRow(
    set_id:,
    bot:,
    channel_id:,
    message_id:,
    draft:,
    open:,
    session:,
    owner_id:,
  ))
}

/// Generated from src/albedo_ext_discord/card_store/sql/card.sql
pub fn card(
  db db: sqlight.Connection,
  set_id set_id: String,
) -> Result(List(CardRow), String) {
  albedo_sqlite.rows(
    "SELECT c.set_id AS set_id, c.bot, c.channel_id, c.message_id, c.draft, c.open, b.session, b.owner_id FROM discord_question_cards c JOIN discord_bots b ON b.id = c.bot WHERE c.set_id = @set_id",
    on: db,
    with: [sqlight.text(set_id)],
    expecting: card_row_decoder(),
  )
}

/// Generated from src/albedo_ext_discord/card_store/sql/close_card.sql
pub fn close_card(
  db db: sqlight.Connection,
  set_id set_id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE discord_question_cards SET open=0 WHERE set_id=@set_id",
    on: db,
    with: [sqlight.text(set_id)],
  )
}

/// Generated from src/albedo_ext_discord/card_store/sql/insert_card.sql
pub fn insert_card(
  db db: sqlight.Connection,
  set_id set_id: String,
  bot bot: String,
  channel_id channel_id: String,
  message_id message_id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO discord_question_cards(set_id,bot,channel_id,message_id) VALUES(@set_id,@bot,@channel_id,@message_id) ON CONFLICT(set_id) DO UPDATE SET bot=excluded.bot,channel_id=excluded.channel_id,message_id=excluded.message_id,draft='{}',open=1",
    on: db,
    with: [
      sqlight.text(set_id),
      sqlight.text(bot),
      sqlight.text(channel_id),
      sqlight.text(message_id),
    ],
  )
}

/// Generated from src/albedo_ext_discord/card_store/sql/open_cards.sql
pub fn open_cards(
  db db: sqlight.Connection,
  limit limit: Int,
) -> Result(List(CardRow), String) {
  albedo_sqlite.rows(
    "SELECT c.set_id AS set_id, c.bot, c.channel_id, c.message_id, c.draft, c.open, b.session, b.owner_id FROM discord_question_cards c JOIN discord_bots b ON b.id = c.bot WHERE c.open = 1 ORDER BY c.set_id LIMIT @limit",
    on: db,
    with: [sqlight.int(limit)],
    expecting: card_row_decoder(),
  )
}

/// Generated from src/albedo_ext_discord/card_store/sql/save_draft.sql
pub fn save_draft(
  db db: sqlight.Connection,
  draft draft: String,
  set_id set_id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE discord_question_cards SET draft=@draft WHERE set_id=@set_id AND open=1",
    on: db,
    with: [sqlight.text(draft), sqlight.text(set_id)],
  )
}

/// Generated from src/albedo_ext_discord/card_store/sql/shown_in.sql
pub fn shown_in(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
  message message: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT set_id FROM discord_question_cards WHERE bot=@bot AND channel_id=@channel AND message_id=@message",
    on: db,
    with: [sqlight.text(bot), sqlight.text(channel), sqlight.text(message)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}
