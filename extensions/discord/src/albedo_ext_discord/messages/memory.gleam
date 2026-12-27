//// Trusted Discord IDs accompany only messages accepted by this bot's
//// existing access and channel rules. Native recall responses use the stored
//// source route, checked again immediately before handing them to the helper.

import albedo_ext_discord/generated/sql/messages/memory_sql as sql
import albedo_ext_discord/ledger
import albedo_sdk/credentials
import albedo_sdk/storage
import albedo_sqlite
import gleam/option.{type Option}
import gleam/result
import sqlight

pub type Event {
  Event(
    session: String,
    bot: String,
    author: String,
    channel: String,
    message: String,
    content: String,
    question: Option(String),
    created_at: Option(String),
  )
}

pub type Capture =
  fn(sqlight.Connection, Event) -> Result(Bool, String)

pub type Hooks {
  Hooks(
    /// True once the host has settled startup with Discord still active. The
    /// gateway manager starts no bot until then, so a quarantined Discord
    /// never runs bots and no message arrives that the memory peer could
    /// miss.
    settled: fn() -> Bool,
    /// Reads the settings capture depends on and answers the capture for one
    /// message. Ingest calls it before taking the writer, because those
    /// settings are read under the settings lock, and runs the answer inside
    /// its write transaction.
    prepare: fn() -> Capture,
    wake: fn(String) -> Nil,
  )
}

pub fn attachment(
  db: sqlight.Connection,
  session: String,
) -> Result(#(Option(String), String), String) {
  use row <- result.map(
    sql.attachment(db, session)
    |> albedo_sqlite.first("Unknown Discord session"),
  )
  #(row.bot, option.unwrap(row.epoch, ""))
}

pub fn allowed(
  db: sqlight.Connection,
  session: String,
  bot: String,
  channel: String,
  author: String,
  message: String,
) -> Result(Bool, String) {
  use rows <- result.try(sql.reply_route(
    db: db,
    session: session,
    bot: bot,
    channel: channel,
    message: message,
  ))
  case rows {
    [row] if row.author == author -> permitted(db, bot, channel, row)
    _ -> Ok(False)
  }
}

/// The token a recall reply to `message` sends with, read so that a rotation
/// committing between reading the tokens and the route is read again.
pub fn reply_token(
  db: storage.Storage,
  home: String,
  session: String,
  bot: String,
  channel: String,
  message: String,
) -> Result(String, String) {
  ledger.with_tokens(home, fn(tokens) {
    storage.reading(db, read_reply_token(
      _,
      session,
      bot,
      channel,
      message,
      tokens,
    ))
  })
  |> result.flatten
}

pub fn reply_token_with(
  db: sqlight.Connection,
  session: String,
  bot: String,
  channel: String,
  message: String,
  tokens: ledger.Tokens,
) -> Result(String, String) {
  use read <- result.try(read_reply_token(
    db,
    session,
    bot,
    channel,
    message,
    tokens,
  ))
  case read {
    credentials.Answer(token) | credentials.Reread(token) -> token
  }
}

fn read_reply_token(
  db: sqlight.Connection,
  session: String,
  bot: String,
  channel: String,
  message: String,
  tokens: ledger.Tokens,
) -> Result(credentials.Read(Result(String, String)), String) {
  use row <- result.try(
    sql.reply_route(
      db: db,
      session: session,
      bot: bot,
      channel: channel,
      message: message,
    )
    |> albedo_sqlite.first("Discord recall route is unavailable"),
  )
  use allowed <- result.try(permitted(db, bot, channel, row))
  let token =
    ledger.resolve_token(tokens, bot, row.token, row.token_ref)
    |> result.unwrap("")
  case allowed && row.recall == 1 && token != "" {
    True -> Ok(credentials.Answer(Ok(token)))
    False -> {
      let refused = Error("Discord recall route is no longer permitted")
      case ledger.token_misses(tokens, bot, row.token, row.token_ref) {
        True -> Ok(credentials.Reread(refused))
        False -> Ok(credentials.Answer(refused))
      }
    }
  }
}

fn permitted(
  db: sqlight.Connection,
  bot: String,
  channel: String,
  row: sql.ReplyRouteRow,
) -> Result(Bool, String) {
  case row.dm {
    1 -> ledger.whitelisted(db, bot, row.owner_id, row.author)
    _ -> {
      use channel <- result.map(ledger.channel_config(
        db,
        bot,
        channel,
        row.parent,
      ))
      case channel {
        option.Some(channel) -> !channel.mentions_only || row.mentioned == 1
        option.None -> False
      }
    }
  }
}
