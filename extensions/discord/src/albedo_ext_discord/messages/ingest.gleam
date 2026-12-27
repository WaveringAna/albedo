//// Messages the bot process saw become letters in the session's inbox, by
//// the ingest rules in extensions/discord/README.md: whitelisted DMs steer a running
//// turn, configured channels follow their row's delivery, and the rest is
//// ignored or recorded as a DM request.

import albedo_bytes/scalars
import albedo_clock
import albedo_ext_discord/generated/sql/ledger_sql
import albedo_ext_discord/generated/sql/messages/ingest_sql
import albedo_ext_discord/generated/sql/messages/memory_sql
import albedo_ext_discord/ledger
import albedo_ext_discord/messages/media_refs
import albedo_ext_discord/messages/memory
import albedo_ext_discord/messages/refs
import albedo_ext_discord/messages/spoilers
import albedo_protect
import albedo_sdk/credentials
import albedo_sdk/input
import albedo_sdk/letter as mail_value
import albedo_sdk/log
import albedo_sdk/mail
import albedo_sdk/selection as sdk_selection
import albedo_sdk/settings
import albedo_sdk/storage
import albedo_sdk/transfer
import albedo_sqlite
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Author {
  Author(id: String, username: String, global_name: Option(String), bot: Bool)
}

pub type Attachment {
  Attachment(filename: String, id: Option(String))
}

pub type StickerItem {
  StickerItem(id: String, name: String, format_type: Int)
}

pub type Reaction {
  Reaction(
    id: String,
    message_id: String,
    channel_id: String,
    guild_id: Option(String),
    guild_name: Option(String),
    channel_name: Option(String),
    parent_id: Option(String),
    author: Author,
    nick: Option(String),
    emoji: String,
    message_author_id: Option(String),
  )
}

pub type Message {
  Message(
    id: String,
    channel_id: String,
    guild_id: Option(String),
    guild_name: Option(String),
    channel_name: Option(String),
    parent_id: Option(String),
    is_dm: Bool,
    content: String,
    timestamp: Option(String),
    author: Author,
    nick: Option(String),
    mentions_me: Bool,
    reply_to: Option(String),
    attachments: List(Attachment),
    sticker_items: List(StickerItem),
  )
}

fn optional_text(
  name: String,
  next: fn(Option(String)) -> decode.Decoder(a),
) -> decode.Decoder(a) {
  decode.optional_field(name, None, decode.optional(decode.string), next)
}

fn author_decoder() -> decode.Decoder(Author) {
  use id <- decode.field("id", decode.string)
  use username <- decode.optional_field("username", "", decode.string)
  use global_name <- optional_text("global_name")
  use bot <- decode.optional_field("bot", False, decode.bool)
  decode.success(Author(id, username, global_name, bot))
}

pub fn reaction_decoder() -> decode.Decoder(Reaction) {
  use id <- decode.field("id", decode.string)
  use message_id <- decode.field("message_id", decode.string)
  use channel_id <- decode.field("channel_id", decode.string)
  use guild_id <- optional_text("guild_id")
  use guild_name <- optional_text("guild_name")
  use channel_name <- optional_text("channel_name")
  use parent_id <- optional_text("parent_id")
  use author <- decode.field("author", author_decoder())
  use nick <- optional_text("nick")
  use emoji <- decode.field("emoji", decode.string)
  use message_author_id <- optional_text("message_author_id")
  decode.success(Reaction(
    id,
    message_id,
    channel_id,
    guild_id,
    guild_name,
    channel_name,
    parent_id,
    author,
    nick,
    emoji,
    message_author_id,
  ))
}

pub fn decoder() -> decode.Decoder(Message) {
  use id <- decode.field("id", decode.string)
  use channel <- decode.field("channel_id", decode.string)
  use guild <- optional_text("guild_id")
  use guild_name <- optional_text("guild_name")
  use channel_name <- optional_text("channel_name")
  use parent <- optional_text("parent_id")
  use is_dm <- decode.optional_field("is_dm", False, decode.bool)
  use content <- decode.optional_field("content", "", decode.string)
  use timestamp <- optional_text("timestamp")
  use author <- decode.field("author", author_decoder())
  use nick <- optional_text("nick")
  use mentions_me <- decode.optional_field("mentions_me", False, decode.bool)
  use reply_to <- optional_text("reply_to")
  use attachments <- decode.optional_field(
    "attachments",
    [],
    decode.list({
      use filename <- decode.optional_field("filename", "file", decode.string)
      use id <- optional_text("id")
      decode.success(Attachment(filename, id))
    }),
  )
  use sticker_items <- decode.optional_field(
    "sticker_items",
    [],
    decode.list({
      use id <- decode.field("id", decode.string)
      use name <- decode.optional_field("name", "", decode.string)
      use format_type <- decode.optional_field("format_type", 0, decode.int)
      decode.success(StickerItem(id, name, format_type))
    }),
  )
  decode.success(Message(
    id,
    channel,
    guild,
    guild_name,
    channel_name,
    parent,
    is_dm,
    content,
    timestamp,
    author,
    nick,
    mentions_me,
    reply_to,
    attachments,
    sticker_items,
  ))
}

pub fn letter_id(bot: String, message: String) -> String {
  "discord-" <> bot <> "-" <> message
}

pub fn reaction_letter_id(bot: String, event: String) -> String {
  "discord-" <> bot <> "-reaction-" <> event
}

/// Applies the reaction ingest rules without advancing a message cursor.
pub fn ingest_reaction(
  db: storage.Storage,
  inbox: input.Inbox,
  bot: String,
  self_id: Option(String),
  reaction: Reaction,
) -> Result(Bool, String) {
  storage.query(db, fn(connection) {
    storage.transaction(connection, fn() {
      use found <- result.try(recipient(connection, bot))
      case found {
        None -> Ok(False)
        Some(row) ->
          ingest_reaction_for_recipient(
            db,
            connection,
            inbox,
            bot,
            self_id,
            row,
            reaction,
          )
      }
    })
  })
}

fn ingest_reaction_for_recipient(
  db: storage.Storage,
  connection: sqlight.Connection,
  inbox: input.Inbox,
  bot: String,
  self_id: Option(String),
  row: ingest_sql.RecipientRow,
  reaction: Reaction,
) -> Result(Bool, String) {
  let ingest_sql.RecipientRow(session, owner, stored_self, _, _) = row
  use <- bool.guard(
    when: !sdk_selection.deliverable_in(db, connection, session, "discord"),
    return: Ok(False),
  )
  let self_id = option.or(self_id, stored_self)
  use <- bool.guard(
    when: self_id == Some(reaction.author.id),
    return: Ok(False),
  )
  use delivery <- result.try(reaction_delivery(
    db,
    connection,
    bot,
    self_id,
    owner,
    reaction,
  ))
  case delivery {
    None -> Ok(False)
    Some(delivery) -> {
      use channel <- result.try(refs.channel(
        connection,
        bot,
        reaction.channel_id,
        reaction.channel_name,
        reaction.guild_name,
      ))
      use target <- result.try(refs.message(
        connection,
        bot,
        reaction.channel_id,
        reaction.message_id,
        reaction.message_author_id,
        None,
        None,
      ))
      store_event_letter(
        db,
        connection,
        inbox,
        reaction_letter_id(bot, reaction.id),
        session,
        delivery,
        reaction_body(reaction, self_id, channel.ref, target),
        None,
      )
    }
  }
}

/// A reaction in a server channel never starts a turn: it joins a running
/// one, or waits for the next. In a DM it can be the person's whole answer,
/// so there it wakes the session as a message would.
fn reaction_delivery(
  db: storage.Storage,
  connection: sqlight.Connection,
  bot: String,
  self_id: Option(String),
  owner: String,
  reaction: Reaction,
) -> Result(Option(mail_value.Delivery), String) {
  case reaction.guild_id {
    None -> {
      use allowed <- result.map(ledger.whitelisted(
        connection,
        bot,
        owner,
        reaction.author.id,
      ))
      use <- bool.guard(when: !allowed, return: None)
      Some(mail_value.Steer)
    }
    Some(_) -> guild_reaction_delivery(db, connection, bot, self_id, reaction)
  }
}

fn guild_reaction_delivery(
  db: storage.Storage,
  connection: sqlight.Connection,
  bot: String,
  self_id: Option(String),
  reaction: Reaction,
) -> Result(Option(mail_value.Delivery), String) {
  use config <- result.try(ledger.channel_config(
    connection,
    bot,
    reaction.channel_id,
    reaction.parent_id,
  ))
  case config {
    None -> Ok(None)
    Some(config) -> {
      use allowed <- result.map(reaction_allowed(
        db,
        connection,
        bot,
        self_id,
        config.mentions_only,
        reaction,
      ))
      use <- bool.guard(when: !allowed, return: None)
      Some(mail_value.NextTurn)
    }
  }
}

fn reaction_allowed(
  db: storage.Storage,
  connection: sqlight.Connection,
  bot: String,
  self_id: Option(String),
  mentions_only: Bool,
  reaction: Reaction,
) -> Result(Bool, String) {
  use <- bool.guard(when: !mentions_only, return: Ok(True))
  let authored_by_bot = case reaction.message_author_id, self_id {
    Some(author), Some(bot_id) -> author == bot_id
    _, _ -> False
  }
  use <- bool.guard(when: authored_by_bot, return: Ok(True))
  mail.statuses_in(db, connection, [letter_id(bot, reaction.message_id)])
  |> result.map(list.any(_, fn(letter) { option.is_some(letter.delivered_at) }))
}

/// Applies the ingest rules to one message in one store transaction and
/// answers the letter it stored, for the caller to deliver after commit.
/// `self_id` is the bot user from READY when the live process knows it.
pub fn ingest(
  db: storage.Storage,
  inbox: input.Inbox,
  bot: String,
  self_id: Option(String),
  message: Message,
  debounce_ms: Int,
) -> Result(Bool, String) {
  with_memory(db, inbox, bot, self_id, message, debounce_ms, None, None)
}

fn with_memory(
  db: storage.Storage,
  inbox: input.Inbox,
  bot: String,
  self_id: Option(String),
  message: Message,
  debounce_ms: Int,
  memory: Option(memory.Hooks),
  token: Option(String),
) -> Result(Bool, String) {
  with_memory_at(
    db,
    settings.home(),
    inbox,
    bot,
    self_id,
    message,
    debounce_ms,
    memory,
    token,
  )
}

pub fn with_memory_at(
  db: storage.Storage,
  home: String,
  inbox: input.Inbox,
  bot: String,
  self_id: Option(String),
  message: Message,
  debounce_ms: Int,
  memory: Option(memory.Hooks),
  token: Option(String),
) -> Result(Bool, String) {
  // The memory peer's settings come from files under the settings lock,
  // which a settings writer may hold while it waits for this store, so they
  // are read here, before the writer. The global default is read inside the
  // transaction from SQLite.
  let capture = option.map(memory, fn(hooks) { hooks.prepare() })
  // The tokens are read before the writer too, and both again when a
  // rotation committed between the two reads.
  let read_tokens = fn(attempt) {
    case token {
      Some(_) -> ledger.with_tokens(home, attempt)
      None ->
        attempt(ledger.no_tokens())
        |> result.map(fn(read) {
          case read {
            credentials.Answer(answer) | credentials.Reread(answer) -> answer
          }
        })
    }
  }
  use #(posted, session) <- result.map({
    use tokens <- read_tokens
    storage.query(db, fn(connection) {
      use <- storage.transaction(connection)
      use found <- result.try(recipient(connection, bot))
      case found {
        None -> Ok(credentials.Answer(#(ignored, "")))
        Some(row) ->
          ingest_for_recipient(
            db,
            connection,
            inbox,
            bot,
            self_id,
            message,
            debounce_ms,
            capture,
            token,
            tokens,
            row,
          )
      }
    })
  })
  wake_capture(posted.captured, memory, session)
  posted.letter
}

fn wake_capture(
  captured: Bool,
  memory: Option(memory.Hooks),
  session: String,
) -> Nil {
  case captured, memory {
    True, Some(hooks) -> {
      let _woken =
        albedo_protect.guarded(fn() {
          hooks.wake(session)
          Ok(Nil)
        })
      Nil
    }
    _, _ -> Nil
  }
}

fn ingest_for_recipient(
  db: storage.Storage,
  connection: sqlight.Connection,
  inbox: input.Inbox,
  bot: String,
  self_id: Option(String),
  message: Message,
  debounce_ms: Int,
  capture: Option(memory.Capture),
  token: Option(String),
  tokens: ledger.Tokens,
  row: ingest_sql.RecipientRow,
) -> Result(credentials.Read(#(Accepted, String)), String) {
  let ingest_sql.RecipientRow(
    session,
    owner,
    stored_self,
    stored_token,
    stored_marker,
  ) = row
  use <- bool.guard(
    when: !sdk_selection.deliverable_in(db, connection, session, "discord"),
    return: Ok(credentials.Answer(#(ignored, ""))),
  )
  // A token that cannot be read matches no message.
  let expected =
    ledger.resolve_token(tokens, bot, stored_token, stored_marker)
    |> result.unwrap("")
  use <- bool.lazy_guard(
    when: option.is_some(token) && { expected == "" || token != Some(expected) },
    return: fn() {
      case ledger.token_misses(tokens, bot, stored_token, stored_marker) {
        True -> Ok(credentials.Reread(#(ignored, "")))
        False -> Ok(credentials.Answer(#(ignored, "")))
      }
    },
  )
  let self_id = option.or(self_id, stored_self)
  let own = Some(message.author.id) == self_id
  let message = masked(message)
  let question = recall_question(message.content, self_id)
  // Only the sender's id decides: quoting, replying to or pasting an
  // instructor's words gives the message no standing.
  use standing <- result.try(ledger.standing(
    connection,
    bot,
    owner,
    message.author.id,
  ))
  use posted <- result.map(case message.is_dm {
    True ->
      direct(
        db,
        connection,
        inbox,
        bot,
        session,
        owner,
        own,
        message,
        standing,
        debounce_ms,
        capture,
        question,
      )
    False ->
      guild(
        db,
        connection,
        inbox,
        bot,
        session,
        own,
        message,
        standing,
        debounce_ms,
        capture,
        question,
      )
  })
  credentials.Answer(#(posted, session))
}

/// Someone other than the bot typing in `channel` holds the messages waiting
/// there, so a bot woken by the same message as another waits for its reply.
pub fn typing(
  db: storage.Storage,
  inbox: input.Inbox,
  bot: String,
  self_id: Option(String),
  channel: String,
  author: String,
) -> Result(Nil, String) {
  storage.query(db, fn(connection) {
    storage.transaction(connection, fn() {
      use found <- result.try(recipient(connection, bot))
      case found {
        Some(ingest_sql.RecipientRow(session, _, stored_self, _, _)) ->
          case
            Some(author) != option.or(self_id, stored_self)
            && sdk_selection.deliverable_in(db, connection, session, "discord")
          {
            True ->
              inbox.defer_events_in(
                connection,
                session,
                burst_group(bot, channel),
                input.Typing,
              )
            False -> Ok(Nil)
          }
        None -> Ok(Nil)
      }
    })
  })
}

fn burst_group(bot: String, channel: String) -> String {
  "discord-burst:" <> bot <> ":" <> channel
}

/// A guild channel's burst waits a random 0.5–2.5 s more than a DM's, so
/// bots woken by the same message start apart and the later one sees the
/// earlier one typing.
fn contended(debounce_ms: Int) -> Int {
  case debounce_ms {
    0 -> 0
    _ -> debounce_ms + 500 + int.random(2001)
  }
}

type Accepted {
  Accepted(letter: Bool, captured: Bool)
}

const ignored = Accepted(False, False)

fn recipient(
  connection: sqlight.Connection,
  bot: String,
) -> Result(Option(ingest_sql.RecipientRow), String) {
  ingest_sql.recipient(db: connection, bot:)
  |> albedo_sqlite.optional_first
}

fn direct(
  db: storage.Storage,
  connection: sqlight.Connection,
  inbox: input.Inbox,
  bot: String,
  session: String,
  owner: String,
  own: Bool,
  message: Message,
  standing: ledger.Standing,
  debounce_ms: Int,
  capture: Option(memory.Capture),
  question: Option(String),
) -> Result(Accepted, String) {
  use allowed <- result.try(ledger.whitelisted(
    connection,
    bot,
    owner,
    message.author.id,
  ))
  case own, allowed {
    True, _ ->
      ledger_sql.advance_existing_cursor(
        db: connection,
        bot:,
        channel: message.channel_id,
        message: message.id,
      )
      |> result.replace(ignored)
    False, True -> {
      use _ <- result.try(ledger_sql.upsert_cursor(
        db: connection,
        bot:,
        channel: message.channel_id,
        message: message.id,
      ))
      approved(
        question,
        capture,
        db,
        connection,
        inbox,
        bot,
        session,
        mail_value.Steer,
        message,
        standing,
        debounce_ms,
      )
    }
    False, False ->
      ledger.refuse(
        connection,
        bot,
        message.author.id,
        message.author.username,
        message.content,
      )
      |> result.replace(ignored)
  }
}

fn guild(
  db: storage.Storage,
  connection: sqlight.Connection,
  inbox: input.Inbox,
  bot: String,
  session: String,
  own: Bool,
  message: Message,
  standing: ledger.Standing,
  debounce_ms: Int,
  capture: Option(memory.Capture),
  question: Option(String),
) -> Result(Accepted, String) {
  use config <- result.try(ledger.channel_config(
    connection,
    bot,
    message.channel_id,
    message.parent_id,
  ))
  case config {
    None -> Ok(ignored)
    Some(config) -> {
      use _ <- result.try(ledger_sql.upsert_cursor(
        db: connection,
        bot:,
        channel: message.channel_id,
        message: message.id,
      ))
      use <- bool.guard(
        when: own || { config.mentions_only && !message.mentions_me },
        return: Ok(ignored),
      )
      let delivery = case config.delivery {
        "tool" -> mail_value.Steer
        _ -> mail_value.AfterTurn
      }
      approved(
        question,
        capture,
        db,
        connection,
        inbox,
        bot,
        session,
        delivery,
        message,
        standing,
        contended(debounce_ms),
      )
    }
  }
}

/// Run the optional consumer after Discord has accepted the original event. A
/// failing `capture` rolls back only its own writes.
fn approved(
  question: Option(String),
  capture: Option(memory.Capture),
  db: storage.Storage,
  conn: sqlight.Connection,
  inbox: input.Inbox,
  bot: String,
  session: String,
  delivery: mail_value.Delivery,
  message: Message,
  standing: ledger.Standing,
  debounce_ms: Int,
) -> Result(Accepted, String) {
  use posted <- result.try(case question {
    None ->
      store_letter(
        db,
        conn,
        inbox,
        bot,
        session,
        delivery,
        message,
        standing,
        debounce_ms,
      )
    Some(q) if q != "" && !message.author.bot ->
      // Consume the command even if Honcho is unavailable or disabled.
      // Replaying this ID after a later opt-in must not authorize its text.
      record_route(conn, bot, message, True)
    Some(_) -> Ok(False)
  })
  let letter = option.is_none(question) && posted
  case capture, posted, message.author.bot {
    Some(capture), True, False -> {
      let captured =
        storage.transaction(conn, fn() {
          use active <- result.try(
            albedo_protect.guarded(fn() {
              capture(
                conn,
                memory.Event(
                  session:,
                  bot:,
                  author: message.author.id,
                  channel: message.channel_id,
                  message: message.id,
                  content: message.content,
                  question:,
                  created_at: message.timestamp,
                ),
              )
            }),
          )
          use <- bool.guard(!active, Ok(False))
          case question {
            Some(_) -> Ok(True)
            None -> record_route(conn, bot, message, False)
          }
        })
      case captured {
        Error(_) -> {
          log.warning(
            "discord: memory capture failed for message " <> message.id,
          )
          Ok(Accepted(letter, False))
        }
        Ok(fresh) -> Ok(Accepted(letter, fresh))
      }
    }
    _, _, _ -> Ok(Accepted(letter, False))
  }
}

fn record_route(
  conn: sqlight.Connection,
  bot: String,
  message: Message,
  recall: Bool,
) -> Result(Bool, String) {
  use rows <- result.map(memory_sql.remember_route(
    db: conn,
    bot: bot,
    channel: message.channel_id,
    message: message.id,
    author: message.author.id,
    parent: message.parent_id,
    dm: flag(message.is_dm),
    mentioned: flag(message.mentions_me),
    recall: flag(recall),
  ))
  rows != []
}

fn flag(enabled: Bool) -> Int {
  use <- bool.guard(when: enabled, return: 1)
  0
}

pub fn recall_question(
  content: String,
  self_id: Option(String),
) -> Option(String) {
  let text = string.trim(content)
  let text = case self_id {
    None -> text
    Some(id) ->
      case string.split_once(text, ">") {
        Ok(#(prefix, rest)) ->
          case own_mention(prefix, id) {
            True -> string.trim_start(rest)
            False -> text
          }
        Error(_) -> text
      }
  }
  case string.split_once(text, "!recall") {
    Ok(#("", "")) -> Some("")
    Ok(#("", rest)) ->
      case string.trim_start(rest) == rest {
        True -> None
        False -> Some(string.trim(rest))
      }
    _ -> None
  }
}

/// The mention forms the bot answers to: raw and nickname mentions, plus the
/// named display form `<@username:id>` the helper rewrites content into.
/// A role mention never addresses the bot, even one naming its id.
fn own_mention(prefix: String, id: String) -> Bool {
  prefix == "<@" <> id
  || prefix == "<@!" <> id
  || {
    string.starts_with(prefix, "<@")
    && !string.starts_with(prefix, "<@&")
    && string.ends_with(prefix, ":" <> id)
  }
}

/// A message delivered once already (a catch-up replay) stores nothing; nor
/// does one past the session's full inbox.
fn store_letter(
  db: storage.Storage,
  connection: sqlight.Connection,
  inbox: input.Inbox,
  bot: String,
  session: String,
  delivery: mail_value.Delivery,
  message: Message,
  standing: ledger.Standing,
  debounce_ms: Int,
) -> Result(Bool, String) {
  use channel <- result.try(refs.channel(
    connection,
    bot,
    message.channel_id,
    message.channel_name,
    message.guild_name,
  ))
  use number <- result.try(
    refs.message(
      connection,
      bot,
      message.channel_id,
      message.id,
      Some(message.author.id),
      Some(author_name(message)),
      excerpt(message),
    )
    |> result.map(fn(met) { met.number }),
  )
  use reply <- result.try(case message.reply_to {
    Some(target) ->
      refs.message(
        connection,
        bot,
        message.channel_id,
        target,
        None,
        None,
        None,
      )
      |> result.map(fn(met) { Some(met.number) })
    None -> Ok(None)
  })
  store_event_letter(
    db,
    connection,
    inbox,
    letter_id(bot, message.id),
    session,
    delivery,
    body(
      message,
      media_refs.Location(bot, channel.ref, number),
      reply,
      standing,
    ),
    Some(#(burst_group(bot, message.channel_id), debounce_ms)),
  )
}

fn store_event_letter(
  db: storage.Storage,
  connection: sqlight.Connection,
  inbox: input.Inbox,
  id: String,
  session: String,
  delivery: mail_value.Delivery,
  body: String,
  burst: Option(#(String, Int)),
) -> Result(Bool, String) {
  // A letter the daemon this session moved from delivered after its export
  // counts as delivered here too (`transfers.record_occurrences`).
  use posted <- result.try(mail.statuses_in(db, connection, [id]))
  use <- bool.guard(posted != [], Ok(False))
  use moved <- result.try(transfer.occurred_in(
    db,
    connection,
    transfer.Letter,
    "",
    id,
  ))
  case moved {
    Some(_) -> Ok(False)
    None ->
      case
        inbox.post_in(
          connection,
          input.Input(
            session,
            input.Outside("discord"),
            mail_value.Event,
            body,
            body,
            delivery,
            case burst {
              Some(#(group, _)) -> input.Filed(id, group)
              None -> input.Once(id)
            },
          ),
        )
      {
        Ok(True) ->
          case burst {
            Some(#(group, ms)) ->
              inbox.defer_events_in(
                connection,
                session,
                group,
                input.Debounce(ms),
              )
              |> result.replace(True)
            None -> Ok(True)
          }
        Ok(False) -> Ok(False)
        Error(input.Full) -> Ok(False)
        Error(input.Failed(reason)) -> Error(reason)
      }
  }
}

fn reaction_body(
  reaction: Reaction,
  self_id: Option(String),
  channel: Int,
  target: refs.Message,
) -> String {
  let in_guild = option.is_some(reaction.guild_id)
  let name = display_name(reaction.author, reaction.nick, !in_guild)
  let mine = case self_id {
    Some(bot) -> target.author_id == Some(bot)
    None -> False
  }
  let whose = case mine, target.author {
    True, _ -> "your message"
    False, Some(author) -> author <> "'s message"
    False, None -> "message"
  }
  let quoted = case target.excerpt {
    Some(text) -> {
      // Older excerpts may have been clipped inside a spoiler before masking.
      case
        string.contains(text, "||") || string.starts_with(text, "[SPOILER_")
      {
        True -> ": [spoiler]"
        False -> ": \"" <> text <> "\""
      }
    }
    None -> ""
  }
  place(
    True,
    ledger.Conversation,
    in_guild,
    reaction.channel_name,
    reaction.guild_name,
    channel,
  )
  <> " "
  <> person(reaction.author, name)
  <> " reacted "
  <> reaction.emoji
  <> " to "
  <> whose
  <> " "
  <> int.to_string(target.number)
  <> quoted
  <> " · "
  <> local_stamp(None, albedo_clock.system_ms())
  <> case emote_lines(reaction.emoji) {
    [] -> ""
    lines -> "\n" <> string.join(lines, "\n")
  }
}

/// When a message was sent, in the daemon machine's local time with its
/// offset ("10:37am UTC-4"), dated when it was not today; `now_ms` stands in
/// for a missing timestamp.
pub fn local_stamp(sent: Option(String), now_ms: Int) -> String {
  let ms = case sent {
    Some(text) -> albedo_clock.parse_rfc3339(text) |> result.unwrap(now_ms)
    None -> now_ms
  }
  let albedo_clock.LocalParts(date, #(hour, minute, _), _, offset) =
    albedo_clock.local_parts(ms)
  let #(year, month_number, day) = date
  let today = albedo_clock.local_parts(now_ms).date
  let prefix = case date == today, year == today.0 {
    True, _ -> ""
    False, True -> month(month_number) <> " " <> int.to_string(day) <> " "
    False, False ->
      month(month_number)
      <> " "
      <> int.to_string(day)
      <> " "
      <> int.to_string(year)
      <> " "
  }
  prefix <> time_text(hour, minute, offset)
}

fn two(value: Int) -> String {
  string.pad_start(int.to_string(value), 2, "0")
}

fn month(value: Int) -> String {
  case value {
    1 -> "Jan"
    2 -> "Feb"
    3 -> "Mar"
    4 -> "Apr"
    5 -> "May"
    6 -> "Jun"
    7 -> "Jul"
    8 -> "Aug"
    9 -> "Sep"
    10 -> "Oct"
    11 -> "Nov"
    _ -> "Dec"
  }
}

fn time_text(hour: Int, minute: Int, offset: Int) -> String {
  let half = case hour < 12 {
    True -> "am"
    False -> "pm"
  }
  let hour = case hour % 12 {
    0 -> 12
    hour_12 -> hour_12
  }
  int.to_string(hour) <> ":" <> two(minute) <> half <> " " <> zone(offset)
}

fn zone(minutes: Int) -> String {
  case minutes {
    0 -> "UTC"
    _ -> {
      let sign = case minutes < 0 {
        True -> "-"
        False -> "+"
      }
      let minutes = int.absolute_value(minutes)
      "UTC"
      <> sign
      <> int.to_string(minutes / 60)
      <> case minutes % 60 {
        0 -> ""
        rest -> ":" <> two(rest)
      }
    }
  }
}

/// The leading `[discord …]` of an event: where it happened, and the
/// channel's handle for answering there. An instructor's message says so
/// first, ahead of every name someone on Discord chose, so no channel,
/// server or nickname can put the word there.
fn place(
  reaction: Bool,
  standing: ledger.Standing,
  in_guild: Bool,
  name: Option(String),
  guild: Option(String),
  channel: Int,
) -> String {
  let handle = refs.handle(channel)
  let opening = case standing {
    ledger.Instructor -> "[discord instructor "
    ledger.Conversation -> "[discord "
  }
  case in_guild, reaction {
    False, False -> opening <> "dm · " <> handle <> "]"
    False, True -> opening <> "dm reaction · " <> handle <> "]"
    True, _ ->
      opening
      <> case reaction {
        True -> "reaction "
        False -> ""
      }
      <> case name {
        Some(name) -> "#" <> name
        None -> "a channel"
      }
      <> " in "
      <> option.unwrap(guild, "a server")
      <> " · "
      <> handle
      <> "]"
  }
}

/// The name a person goes by where they spoke: their server nickname, else
/// the account's display name. Nothing in a DM but the display name.
fn display_name(
  author: Author,
  nick: Option(String),
  dm: Bool,
) -> Option(String) {
  case dm {
    True -> author.global_name
    False -> option.or(nick, author.global_name)
  }
}

/// `@username (name, bot)`; the parenthesis holds only what there is.
fn person(author: Author, name: Option(String)) -> String {
  let parenthesis = case name, author.bot {
    None, False -> ""
    None, True -> " (bot)"
    Some(name), False -> " (" <> name <> ")"
    Some(name), True -> " (" <> name <> ", bot)"
  }
  "@" <> author.username <> parenthesis
}

/// What a message's author is called in the session's view: the name they go
/// by in that place, else their username.
pub fn author_name(message: Message) -> String {
  display_name(message.author, message.nick, message.is_dm)
  |> option.unwrap(message.author.username)
}

const excerpt_limit = 80

/// A line of at most `excerpt_limit` scalars standing for `text`; None when
/// there is nothing to show.
pub fn preview(text: String) -> Option(String) {
  preview_visible(spoilers.hide(text))
}

fn preview_visible(text: String) -> Option(String) {
  let line =
    text
    |> string.replace("\n", " ")
    |> string.replace("\r", " ")
    |> string.replace("\t", " ")
    |> string.split(" ")
    |> list.filter(fn(word) { word != "" })
    |> string.join(" ")
  case line {
    "" -> None
    _ ->
      case scalars.length(line) > excerpt_limit {
        True -> Some(scalars.take(line, excerpt_limit) <> "…")
        False -> Some(line)
      }
  }
}

/// Project only what is visible before truncation, memory capture, and media
/// reference generation. Do not change the source message used for reveal.
pub fn masked(message: Message) -> Message {
  Message(
    ..message,
    content: spoilers.hide(message.content),
    attachments: list.map(message.attachments, fn(item) {
      case string.starts_with(item.filename, "SPOILER_") {
        True -> Attachment("[spoiler]", None)
        False -> item
      }
    }),
  )
}

pub fn excerpt(message: Message) -> Option(String) {
  case
    preview_visible(message.content),
    message.attachments,
    message.sticker_items
  {
    None, [first, ..], _ -> Some("[" <> first.filename <> "]")
    None, [], [first, ..] -> Some("[sticker: " <> first.name <> "]")
    shown, _, _ -> shown
  }
}

/// Content past this many scalars is cut, well inside mail's body limit.
const content_limit = 16_384

pub fn body(
  message: Message,
  location: media_refs.Location,
  reply: Option(Int),
  standing: ledger.Standing,
) -> String {
  let name = display_name(message.author, message.nick, message.is_dm)
  let reply = case reply {
    Some(target) -> " · reply to " <> int.to_string(target)
    None -> ""
  }
  let header =
    place(
      False,
      standing,
      !message.is_dm,
      message.channel_name,
      message.guild_name,
      location.channel,
    )
    <> " "
    <> person(message.author, name)
    <> " · message "
    <> int.to_string(location.message)
    <> reply
    <> " · "
    <> local_stamp(message.timestamp, albedo_clock.system_ms())
  let content = case message.content {
    "" -> "(no text)"
    text ->
      case scalars.length(text) > content_limit {
        True -> scalars.take(text, content_limit) <> "\n[truncated]"
        False -> text
      }
  }
  let attachments =
    list.map(message.attachments, fn(item) {
      media_line(
        "attachment: " <> item.filename,
        attachment_ref(location, item),
      )
    })
  let stickers =
    list.map(message.sticker_items, fn(item) {
      media_line("sticker: " <> item.name, sticker_ref(location, item))
    })
  [
    header,
    content,
    ..list.flatten([attachments, stickers, emote_lines(content)])
  ]
  |> string.join("\n")
}

pub fn attachment_ref(
  location: media_refs.Location,
  item: Attachment,
) -> Option(String) {
  option.then(item.id, fn(id) {
    media_refs.encode(location, media_refs.Attachment, id)
  })
}

pub fn sticker_ref(
  location: media_refs.Location,
  item: StickerItem,
) -> Option(String) {
  media_refs.encode(location, media_refs.Sticker, item.id)
}

fn emote_lines(content: String) -> List(String) {
  content
  |> media_refs.emotes
  |> list.map(fn(emote) {
    media_line("emote: :" <> emote.name <> ":", Some(emote.ref))
  })
}

fn media_line(label: String, ref: Option(String)) -> String {
  case ref {
    Some(ref) -> label <> " (" <> ref <> ")"
    None -> label
  }
}
