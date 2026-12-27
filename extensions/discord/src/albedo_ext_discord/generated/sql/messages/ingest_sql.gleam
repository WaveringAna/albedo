import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_discord/messages/ingest/sql/recipient.sql
pub type RecipientRow {
  RecipientRow(
    session: String,
    owner_id: String,
    user_id: Option(String),
    token: String,
    token_ref: Option(String),
  )
}

/// Generated from src/albedo_ext_discord/messages/ingest/sql/recipient.sql
pub fn recipient(
  db db: sqlight.Connection,
  bot bot: String,
) -> Result(List(RecipientRow), String) {
  albedo_sqlite.rows(
    "SELECT session,owner_id,user_id,token,token_ref FROM discord_bots WHERE id=@bot AND enabled=1",
    on: db,
    with: [sqlight.text(bot)],
    expecting: {
      use session <- decode.field(0, decode.string)
      use owner_id <- decode.field(1, decode.string)
      use user_id <- decode.field(2, decode.optional(decode.string))
      use token <- decode.field(3, decode.string)
      use token_ref <- decode.field(4, decode.optional(decode.string))
      decode.success(RecipientRow(
        session:,
        owner_id:,
        user_id:,
        token:,
        token_ref:,
      ))
    },
  )
}
