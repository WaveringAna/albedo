//// Short names for what Discord identifies by snowflake. A channel the bot
//// sees is `c<N>`, and each message in it is a number counted in the order
//// the daemon first met it, so the model reads "your message 413" and writes
//// `react("c3", 413, "👍")` instead of handling 19-digit ids. Both are kept
//// per bot, so they mean the same after a restart.

import albedo_ext_discord/generated/sql/channel_matches_sql
import albedo_ext_discord/generated/sql/messages/refs_sql
import albedo_sqlite
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// A channel's handle number, and the names recorded for it.
pub type Channel {
  Channel(ref: Int, name: Option(String), guild: Option(String))
}

/// A message's number, and what was recorded of it when it was met.
pub type Message {
  Message(
    number: Int,
    author_id: Option(String),
    author: Option(String),
    excerpt: Option(String),
  )
}

/// What was recorded of a message before the bot acts on it.
pub type Recorded {
  Recorded(author_id: Option(String), deleted: Bool)
}

pub type Resolved {
  Found(String)
  Unknown
  /// The handles and names of every channel the text could mean.
  Ambiguous(List(String))
}

pub fn handle(ref: Int) -> String {
  "c" <> int.to_string(ref)
}

/// The channel's handle, numbering it when it is new and recording any
/// observed names.
pub fn channel(
  connection: sqlight.Connection,
  bot: String,
  id: String,
  name: Option(String),
  guild: Option(String),
) -> Result(Channel, String) {
  number_channel(connection, bot, id, name, guild, observed: True)
}

/// Number a configured channel, using its subscription labels only to fill
/// missing names.
pub fn configured_channel(
  connection: sqlight.Connection,
  bot: String,
  id: String,
  name: Option(String),
  guild: Option(String),
) -> Result(Channel, String) {
  number_channel(connection, bot, id, name, guild, observed: False)
}

fn number_channel(
  connection: sqlight.Connection,
  bot: String,
  id: String,
  name: Option(String),
  guild: Option(String),
  observed observed: Bool,
) -> Result(Channel, String) {
  refs_sql.upsert_channel(
    db: connection,
    bot:,
    channel: id,
    guild:,
    name:,
    observed: case observed {
      True -> 1
      False -> 0
    },
  )
  |> albedo_sqlite.first(missing: "channel not numbered")
  |> result.map(fn(row) { Channel(row.ref, row.channel_name, row.guild_name) })
}

/// The message's number in its channel, numbering it when it is new. What is
/// known of its author and text is kept once, and never the text of a message
/// `mark_deleted` marked.
pub fn message(
  connection: sqlight.Connection,
  bot: String,
  channel: String,
  id: String,
  author_id: Option(String),
  author: Option(String),
  excerpt: Option(String),
) -> Result(Message, String) {
  refs_sql.upsert_message(
    db: connection,
    bot: bot,
    channel: channel,
    message: id,
    author_id: author_id,
    author: author,
    excerpt: excerpt,
  )
  |> albedo_sqlite.first(missing: "message not numbered")
  |> result.map(fn(row) {
    Message(row.number, row.author_id, row.author_name, row.excerpt)
  })
}

/// A message from someone the bot is set up to listen to, with its channel.
pub type PersonMessage {
  PersonMessage(channel: String, author: String, named: Bool)
}

/// The newest one `bot` knows of, in any channel.
pub fn last_person_message(
  connection: sqlight.Connection,
  bot: String,
) -> Result(Option(PersonMessage), String) {
  case
    refs_sql.last_person_message(db: connection, bot:)
    |> albedo_sqlite.optional_first
  {
    Ok(Some(row)) -> {
      let author = case row.author_id {
        Some(author) -> author
        None -> ""
      }
      Ok(Some(PersonMessage(row.channel_id, author, row.named == 1)))
    }
    Ok(None) -> Ok(None)
    Error(error) -> Error(error)
  }
}

/// What is recorded of message `id`; one never met has no author.
pub fn recorded(
  connection: sqlight.Connection,
  bot: String,
  channel: String,
  id: String,
) -> Result(Recorded, String) {
  refs_sql.recorded_message(db: connection, bot:, channel:, message: id)
  |> albedo_sqlite.optional_first
  |> result.map(fn(row) {
    case row {
      Some(row) -> Recorded(row.author_id, row.deleted == 1)
      None -> Recorded(None, False)
    }
  })
}

/// Drops the text kept of a deleted message. Its row stays, so its number is
/// never given to another message.
pub fn mark_deleted(
  connection: sqlight.Connection,
  bot: String,
  channel: String,
  id: String,
) -> Result(Nil, String) {
  refs_sql.mark_deleted(db: connection, bot:, channel:, message: id)
}

/// A channel written as its handle (`c3`), a name (`general`, `#general`, or
/// `Server/general`), or a snowflake.
pub fn resolve_channel(
  connection: sqlight.Connection,
  bot: String,
  text: String,
) -> Result(Resolved, String) {
  let text = string.trim(text)
  case snowflake(text), ref_of(text) {
    True, _ -> Ok(Found(text))
    False, Some(ref) -> resolve_handle(connection, bot, ref)
    False, None -> {
      let selected = case string.split_once(text, "/") {
        Ok(#(guild, name)) ->
          channel_matches_sql.channel_by_guild(
            db: connection,
            bot: bot,
            name: without_hash(name),
            guild: guild,
          )
        Error(_) ->
          channel_matches_sql.channel_by_name(
            db: connection,
            bot: bot,
            name: without_hash(text),
          )
      }
      selected |> result.map(one_of)
    }
  }
}

/// `c3 (#general in Server)`.
fn describe(ref: Int, name: Option(String), guild: Option(String)) -> String {
  let place = case name, guild {
    Some(name), Some(guild) -> " (#" <> name <> " in " <> guild <> ")"
    Some(name), None -> " (#" <> name <> ")"
    None, _ -> ""
  }
  handle(ref) <> place
}

fn one_of(rows: List(channel_matches_sql.ChannelMatchRow)) -> Resolved {
  case rows {
    [] -> Unknown
    [row] -> Found(row.channel_id)
    many ->
      Ambiguous(
        list.map(many, fn(row) {
          describe(row.ref, row.channel_name, row.guild_name)
        }),
      )
  }
}

/// The snowflake of message `text` in `channel`: `text` is one itself, or
/// the number (`413`, `#413`) the daemon gave a message there. None when
/// the channel has no such number.
pub fn resolve_message(
  connection: sqlight.Connection,
  bot: String,
  channel: String,
  text: String,
) -> Result(Option(String), String) {
  let text = string.trim(text)
  case snowflake(text), int.parse(without_hash(text)) {
    True, _ -> Ok(Some(text))
    False, Ok(number) -> resolve_number(connection, bot, channel, number)
    False, Error(_) -> Ok(None)
  }
}

pub fn resolve_handle(
  connection: sqlight.Connection,
  bot: String,
  ref: Int,
) -> Result(Resolved, String) {
  channel_matches_sql.channel_by_ref(db: connection, bot: bot, ref: ref)
  |> result.map(one_of)
}

pub fn resolve_number(
  connection: sqlight.Connection,
  bot: String,
  channel: String,
  number: Int,
) -> Result(Option(String), String) {
  refs_sql.resolve_message(db: connection, bot:, channel:, number:)
  |> albedo_sqlite.optional_first
}

fn without_hash(text: String) -> String {
  case text {
    "#" <> rest -> rest
    _ -> text
  }
}

/// Discord ids are 17 to 20 digits; anything shorter is a number or a handle.
pub fn snowflake(text: String) -> Bool {
  let length = string.code_unit_size(text)
  length >= 17
  && length <= 20
  && list.all(string.to_graphemes(text), fn(digit) {
    string.contains("0123456789", digit)
  })
}

fn ref_of(text: String) -> Option(Int) {
  case string.lowercase(text) {
    "c" <> digits -> int.parse(digits) |> option.from_result
    _ -> None
  }
}
