//// The session's `discord` binding: it acts only through its own bot, DMs
//// only the owner and allowed people, and reads or writes only channels the
//// bot sees. Channels and messages are named as `refs` numbers them (a
//// snowflake is still accepted).

import albedo_ext_discord/cards
import albedo_ext_discord/generated/sql/memory_sql
import albedo_ext_discord/ingest
import albedo_ext_discord/interactions
import albedo_ext_discord/ledger
import albedo_ext_discord/manager
import albedo_ext_discord/media_refs
import albedo_ext_discord/refs
import albedo_ext_discord/service
import albedo_json
import albedo_questions/asking
import albedo_questions/ledger as questions
import albedo_questions/types as question_types
import albedo_sdk/family
import albedo_sdk/host
import albedo_sdk/rpc
import albedo_sdk/settings
import albedo_sdk/storage
import gleam/bit_array
import gleam/bool
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

type Error {
  Refused(code: String, message: String)
  Stored(ledger.Error)
  Asked(questions.Error)
}

pub fn handle(
  gateway: manager.Manager,
  db: storage.Storage,
  session: String,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  dispatch(gateway, db, session, method, args)
  |> result.map_error(describe)
}

fn describe(error: Error) -> #(String, String) {
  case error {
    Refused(code, message) -> #(code, message)
    Stored(ledger.NotFound) -> #(
      "not_found",
      "this session has no discord bot; add one on the Discord page (/discord)",
    )
    Stored(ledger.Invalid(message)) -> #("invalid", message)
    Stored(ledger.Storage(message)) -> #("storage", message)
    Stored(_) -> #("conflict", "the bot changed; try again")
    Asked(questions.Invalid(message)) -> #("invalid", message)
    Asked(questions.Forbidden(message)) -> #("forbidden", message)
    Asked(questions.Conflict(message)) -> #("conflict", message)
    Asked(questions.Full) -> #(
      "full",
      "this session has too many open question sets; wait for or withdraw some first",
    )
    Asked(questions.NotFound) -> #("not_found", "no such question set")
    Asked(questions.Storage(message)) -> #("storage", message)
  }
}

/// `discord.ask`: asks the person a question set, as `questions.ask` does,
/// and shows it as a card in the owner's DM. The set is announced to the
/// session's clients, and a blocking one ends the turn, only once the card
/// is up. A card that cannot be posted withdraws the set.
pub fn ask_owner(
  gateway: manager.Manager,
  context: host.Context,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  {
    use bot <- result.try(
      stored(ledger.for_session(context.storage, context.session)),
    )
    use #(raw, blocking, title) <- result.try(
      parse(args, ["questions", "blocking", "title"], {
        use raw <- decode.field("questions", decode.dynamic)
        use blocking <- decode.optional_field("blocking", True, decode.bool)
        use title <- decode.optional_field(
          "title",
          "",
          decode.optional(decode.string) |> decode.map(option.unwrap(_, "")),
        )
        decode.success(#(raw, blocking, title))
      }),
    )
    use member <- result.try(
      family.get(context.storage, context.session)
      |> result.map_error(Refused("storage", _)),
    )
    use set <- result.try(
      asking.create(
        context.storage,
        context.inbox,
        context.session,
        option.is_some(member),
        raw,
        title,
        blocking,
      )
      |> result.map_error(Asked),
    )
    let shown = {
      use answer <- result.try(
        ask(gateway, bot, [
          #("op", json.string("card")),
          #("user_id", json.string(bot.owner_id)),
          #("components", cards.message(set, cards.new())),
        ]),
      )
      use #(message, channel) <- result.try(
        decode.run(answer, {
          use message <- decode.field("id", decode.string)
          use channel <- decode.field("channel_id", decode.string)
          decode.success(#(message, channel))
        })
        |> result.replace_error(Refused("discord", unexpected)),
      )
      interactions.record(context.storage, bot.id, set.id, channel, message)
      |> result.map_error(Refused("storage", _))
    }
    case shown {
      Ok(Nil) -> {
        asking.announce(context.session_state, set)
        Ok(question_types.set_to_json(set))
      }
      Error(refused) -> {
        let _withdrawn =
          questions.withdraw(
            context.storage,
            context.inbox,
            context.session,
            set.id,
            "could not be shown in Discord",
          )
        Error(refused)
      }
    }
  }
  |> result.map_error(describe)
}

fn parse(
  args: dynamic.Dynamic,
  allowed: List(String),
  decoder: decode.Decoder(a),
) -> Result(a, Error) {
  rpc.args(
    args,
    allowed,
    decoder,
    Refused("invalid", "invalid discord arguments"),
  )
}

fn stored(outcome: Result(a, ledger.Error)) -> Result(a, Error) {
  result.map_error(outcome, Stored)
}

fn text(
  name: String,
  next: fn(String) -> decode.Decoder(a),
) -> decode.Decoder(a) {
  decode.field(name, decode.string, next)
}

fn optional_text(
  name: String,
  next: fn(option.Option(String)) -> decode.Decoder(a),
) -> decode.Decoder(a) {
  decode.optional_field(name, None, decode.optional(decode.string), next)
}

fn dispatch(
  gateway: manager.Manager,
  db: storage.Storage,
  session: String,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, Error) {
  use bot <- result.try(stored(ledger.for_session(db, session)))
  case method {
    "discord.send" -> rpc_send(db, args, gateway, bot)
    "discord.dm" -> rpc_dm(db, args, gateway, bot)
    "discord.history" -> rpc_history(db, args, gateway, bot)
    "discord.reveal" -> rpc_reveal(db, args, gateway, bot)
    "discord.edit" -> rpc_edit(db, args, gateway, bot)
    "discord.delete" -> rpc_delete(db, args, gateway, bot)
    "discord.react" -> {
      use #(channel, message, emoji) <- result.try(
        parse(args, ["channel", "message", "emoji"], {
          use channel <- text("channel")
          use message <- text("message")
          use emoji <- text("emoji")
          decode.success(#(channel, message, emoji))
        }),
      )
      use channel <- result.try(visible_channel(db, bot, channel))
      use message <- result.try(message_id(db, bot, channel, message))
      relay(gateway, bot, [
        #("op", json.string("react")),
        #("channel_id", json.string(channel)),
        #("message_id", json.string(message)),
        #("emoji", json.string(emoji)),
      ])
      |> result.replace(json.null())
    }
    "discord.channels" -> {
      use _ <- result.try(parse(args, [], decode.success(Nil)))
      use rows <- result.try(numbered(db, bot))
      Ok(
        json.array(rows, fn(entry) {
          let #(row, channel) = entry
          json.object([
            #("handle", json.string(refs.handle(channel.ref))),
            #("name", json.nullable(channel.name, json.string)),
            #("guild", json.nullable(channel.guild, json.string)),
            #("delivery", json.string(row.delivery)),
            #("mentions_only", json.bool(row.mentions_only)),
          ])
        }),
      )
    }
    "discord.status" -> {
      use _ <- result.try(parse(args, [], decode.success(Nil)))
      let status = manager.status(gateway, bot.id)
      let application = service.application(bot, status)
      Ok(
        json.object([
          #("name", json.string(bot.name)),
          #("state", json.string(status.state)),
          #("detail", json.nullable(status.detail, json.string)),
          #("user", json.nullable(service.user(bot, status), service.user_json)),
          #("owner", json.string(bot.owner_id)),
          #(
            "invite_url",
            json.nullable(
              option.map(application, service.invite_url),
              json.string,
            ),
          ),
        ]),
      )
    }
    _ -> Error(Refused("invalid", "unknown discord method"))
  }
}

fn rpc_send(
  db: storage.Storage,
  args: dynamic.Dynamic,
  gateway: manager.Manager,
  bot: ledger.Bot,
) -> Result(json.Json, Error) {
  use #(channel, content, reply_to, files) <- result.try(
    parse(args, ["channel", "text", "reply_to", "files"], {
      use channel <- text("channel")
      use content <- text("text")
      use reply_to <- optional_text("reply_to")
      use files <- decode.optional_field(
        "files",
        [],
        decode.list(decode.string),
      )
      decode.success(#(channel, content, reply_to, files))
    }),
  )
  use channel <- result.try(visible_channel(db, bot, channel))
  use reply_to <- result.try(optional_message(db, bot, channel, reply_to))
  sent(
    gateway,
    db,
    bot,
    [
      #("op", json.string("send")),
      #("channel_id", json.string(channel)),
      #("content", json.string(content)),
      #("reply_to", json.nullable(reply_to, json.string)),
      #("files", json.array(files, json.string)),
    ],
    content,
  )
}

fn rpc_dm(
  db: storage.Storage,
  args: dynamic.Dynamic,
  gateway: manager.Manager,
  bot: ledger.Bot,
) -> Result(json.Json, Error) {
  use #(user, content, files) <- result.try(
    parse(args, ["user", "text", "files"], {
      use user <- text("user")
      use content <- text("text")
      use files <- decode.optional_field(
        "files",
        [],
        decode.list(decode.string),
      )
      decode.success(#(user, content, files))
    }),
  )
  use allowed <- result.try(stored(ledger.may_dm(db, bot, user)))
  use _ <- result.try(case allowed {
    True -> Ok(Nil)
    False ->
      Error(Refused(
        "denied",
        "the bot only DMs its owner and people allowed on the Discord page",
      ))
  })
  sent(
    gateway,
    db,
    bot,
    [
      #("op", json.string("dm")),
      #("user_id", json.string(user)),
      #("content", json.string(content)),
      #("files", json.array(files, json.string)),
    ],
    content,
  )
}

fn rpc_reveal(
  db: storage.Storage,
  args: dynamic.Dynamic,
  gateway: manager.Manager,
  bot: ledger.Bot,
) -> Result(json.Json, Error) {
  use #(channel, number) <- result.try(
    parse(args, ["channel", "message"], {
      use channel <- text("channel")
      use message <- text("message")
      decode.success(#(channel, message))
    }),
  )
  use channel <- result.try(visible_channel(db, bot, channel))
  use id <- result.try(message_id(db, bot, channel, number))
  use message <- result.try(
    ask_message(gateway, bot, "reveal", channel, id, []),
  )
  use row <- result.try(
    storage.query(db, fn(connection) {
      storage.transaction(connection, fn() {
        use target <- result.try(refs.channel(
          connection,
          bot.id,
          channel,
          None,
          None,
        ))
        visible_history_row(connection, bot, target.ref, message, True)
      })
    })
    |> stored_text,
  )
  case row {
    Some(value) -> Ok(value)
    None -> Error(Refused("not_found", "message unavailable"))
  }
}

fn rpc_edit(
  db: storage.Storage,
  args: dynamic.Dynamic,
  gateway: manager.Manager,
  bot: ledger.Bot,
) -> Result(json.Json, Error) {
  use #(channel, number, content) <- result.try(
    parse(args, ["channel", "message", "text"], {
      use channel <- text("channel")
      use message <- text("message")
      use content <- text("text")
      decode.success(#(channel, message, content))
    }),
  )
  use #(channel, id) <- result.try(own_message(
    db,
    gateway,
    bot,
    channel,
    number,
  ))
  use card <- result.try(
    interactions.is_card(db, bot.id, channel, id) |> stored_text,
  )
  use <- bool.guard(
    card,
    Error(Refused(
      "invalid",
      "message " <> number <> " is a question card, which cannot be edited",
    )),
  )
  use message <- result.try(
    ask_message(gateway, bot, "edit", channel, id, [
      #("content", json.string(content)),
    ]),
  )
  storage.query(db, refs.message(
    _,
    bot.id,
    channel,
    id,
    Some(message.author.id),
    None,
    ingest.excerpt(ingest.masked(message)),
  ))
  |> stored_text
  |> result.replace(json.null())
}

fn rpc_delete(
  db: storage.Storage,
  args: dynamic.Dynamic,
  gateway: manager.Manager,
  bot: ledger.Bot,
) -> Result(json.Json, Error) {
  use #(channel, number) <- result.try(
    parse(args, ["channel", "message"], {
      use channel <- text("channel")
      use message <- text("message")
      decode.success(#(channel, message))
    }),
  )
  use #(channel, id) <- result.try(own_message(
    db,
    gateway,
    bot,
    channel,
    number,
  ))
  use _ <- result.try(
    ask(gateway, bot, [
      #("op", json.string("delete")),
      #("channel_id", json.string(channel)),
      #("message_id", json.string(id)),
    ]),
  )
  storage.query(db, refs.mark_deleted(_, bot.id, channel, id))
  |> stored_text
  |> result.replace(json.null())
}

/// The snowflakes of the channel and message written, once the message is
/// known to be this bot's. Its author id decides: the recorded one, or the
/// one Discord gives when none is recorded. A bot that may manage messages
/// could delete anyone's, so this check cannot be left to Discord.
fn own_message(
  db: storage.Storage,
  gateway: manager.Manager,
  bot: ledger.Bot,
  channel: String,
  number: String,
) -> Result(#(String, String), Error) {
  use channel <- result.try(visible_channel(db, bot, channel))
  use #(id, author) <- result.try(known_message(db, bot, channel, number))
  use author <- result.try(case author {
    Some(author) -> Ok(author)
    None ->
      ask_message(gateway, bot, "reveal", channel, id, [])
      |> result.map(fn(message) { message.author.id })
  })
  let self = service.user(bot, manager.status(gateway, bot.id))
  use <- bool.guard(
    option.map(self, fn(user) { user.id }) == Some(author),
    Ok(#(channel, id)),
  )
  Error(Refused("denied", "message " <> number <> " was not sent by this bot"))
}

fn rpc_history(
  db: storage.Storage,
  args: dynamic.Dynamic,
  gateway: manager.Manager,
  bot: ledger.Bot,
) -> Result(json.Json, Error) {
  use #(channel, limit, before) <- result.try(
    parse(args, ["channel", "limit", "before"], {
      use channel <- text("channel")
      use limit <- decode.optional_field("limit", 20, decode.int)
      use before <- optional_text("before")
      decode.success(#(channel, limit, before))
    }),
  )
  use _ <- result.try(case limit >= 1 && limit <= 100 {
    True -> Ok(Nil)
    False -> Error(Refused("invalid", "limit must be 1–100"))
  })
  use channel <- result.try(visible_channel(db, bot, channel))
  // Only a position, so a deleted message serves as well as any other.
  use before <- result.try(case before {
    Some(written) ->
      recorded_message(db, bot, channel, written)
      |> result.map(fn(found) { Some(found.0) })
    None -> Ok(None)
  })
  history(gateway, db, bot, channel, [
    #("op", json.string("history")),
    #("channel_id", json.string(channel)),
    #("limit", json.int(limit)),
    #("before", json.nullable(before, json.string)),
  ])
}

/// The snowflake of the channel `written` names, once the session may act
/// in it.
fn visible_channel(
  db: storage.Storage,
  bot: ledger.Bot,
  written: String,
) -> Result(String, Error) {
  use _ <- result.try(numbered(db, bot))
  use resolved <- result.try(
    storage.query(db, refs.resolve_channel(_, bot.id, written)) |> stored_text,
  )
  use channel <- result.try(case resolved {
    refs.Found(channel) -> Ok(channel)
    refs.Unknown ->
      Error(Refused(
        "not_found",
        "no channel is called "
          <> written
          <> "; discord.channels() lists the ones you can use",
      ))
    refs.Ambiguous(choices) ->
      Error(Refused(
        "invalid",
        written
          <> " could be "
          <> string.join(choices, " or ")
          <> "; write its handle, such as c1",
      ))
  })
  check_visible(db, bot, channel, written)
}

fn check_visible(
  db: storage.Storage,
  bot: ledger.Bot,
  channel: String,
  written: String,
) -> Result(String, Error) {
  use visible <- result.try(stored(ledger.visible(db, bot.id, channel)))
  case visible {
    True -> Ok(channel)
    False ->
      Error(Refused(
        "denied",
        "the bot does not see "
          <> written
          <> "; turn it on in the Discord page, or use a channel a message came from",
      ))
  }
}

/// The configured channels with their handles, which numbers any that are
/// not numbered yet.
fn numbered(
  db: storage.Storage,
  bot: ledger.Bot,
) -> Result(List(#(ledger.Channel, refs.Channel)), Error) {
  use rows <- result.try(stored(ledger.channels(db, bot.id)))
  storage.query(db, fn(connection) {
    list.try_map(rows, fn(row) {
      refs.configured_channel(
        connection,
        bot.id,
        row.channel_id,
        row.channel_name,
        row.guild_name,
      )
      |> result.map(fn(channel) { #(row, channel) })
    })
  })
  |> stored_text
}

/// The snowflake of message `written` in `channel`: a message number, or a
/// snowflake itself.
fn message_id(
  db: storage.Storage,
  bot: ledger.Bot,
  channel: String,
  written: String,
) -> Result(String, Error) {
  known_message(db, bot, channel, written)
  |> result.map(fn(known) { known.0 })
}

/// As `message_id`, with the author id when one is recorded.
fn known_message(
  db: storage.Storage,
  bot: ledger.Bot,
  channel: String,
  written: String,
) -> Result(#(String, Option(String)), Error) {
  use #(id, recorded) <- result.try(recorded_message(db, bot, channel, written))
  use <- bool.guard(
    recorded.deleted,
    Error(Refused("not_found", "message " <> written <> " was deleted")),
  )
  Ok(#(id, recorded.author_id))
}

/// The snowflake of message `written`, deleted or not, with what is recorded
/// of it.
fn recorded_message(
  db: storage.Storage,
  bot: ledger.Bot,
  channel: String,
  written: String,
) -> Result(#(String, refs.Recorded), Error) {
  use found <- result.try(
    storage.query(db, fn(connection) {
      use id <- result.try(refs.resolve_message(
        connection,
        bot.id,
        channel,
        written,
      ))
      case id {
        Some(id) ->
          refs.recorded(connection, bot.id, channel, id)
          |> result.map(fn(recorded) { Some(#(id, recorded)) })
        None -> Ok(None)
      }
    })
    |> stored_text,
  )
  case found {
    Some(found) -> Ok(found)
    None ->
      Error(Refused(
        "not_found",
        "no message "
          <> written
          <> " in that channel; message numbers come from events, send results and history",
      ))
  }
}

fn optional_message(
  db: storage.Storage,
  bot: ledger.Bot,
  channel: String,
  written: Option(String),
) -> Result(Option(String), Error) {
  case written {
    Some(written) -> message_id(db, bot, channel, written) |> result.map(Some)
    None -> Ok(None)
  }
}

fn stored_text(outcome: Result(a, String)) -> Result(a, Error) {
  result.map_error(outcome, fn(message) { Stored(ledger.Storage(message)) })
}

/// The process's reply, passed through as the binding's value.
fn relay(
  gateway: manager.Manager,
  bot: ledger.Bot,
  request: List(#(String, json.Json)),
) -> Result(json.Json, Error) {
  use answer <- result.try(ask(gateway, bot, request))
  Ok(albedo_json.to_json(answer))
}

fn ask(
  gateway: manager.Manager,
  bot: ledger.Bot,
  request: List(#(String, json.Json)),
) -> Result(dynamic.Dynamic, Error) {
  manager.request(gateway, bot.id, request)
  |> result.map_error(Refused("discord", _))
}

/// The one message `op` answers with, checked to be the one asked about.
fn ask_message(
  gateway: manager.Manager,
  bot: ledger.Bot,
  op: String,
  channel: String,
  id: String,
  fields: List(#(String, json.Json)),
) -> Result(ingest.Message, Error) {
  use answer <- result.try(
    ask(gateway, bot, [
      #("op", json.string(op)),
      #("channel_id", json.string(channel)),
      #("message_id", json.string(id)),
      ..fields
    ]),
  )
  use message <- result.try(
    decode.run(answer, ingest.decoder())
    |> result.replace_error(Refused("discord", unexpected)),
  )
  use <- bool.guard(
    message.channel_id != channel || message.id != id,
    Error(Refused("discord", unexpected)),
  )
  Ok(message)
}

/// What a process reply is when it is not what the daemon asked for.
const unexpected = "the bot process answered unexpectedly"

pub fn media(
  gateway: manager.Manager,
  db: storage.Storage,
  session: String,
  ref: String,
) -> Result(BitArray, #(String, String)) {
  media_at(gateway, db, settings.home(), session, ref)
}

pub fn media_at(
  gateway: manager.Manager,
  db: storage.Storage,
  home: String,
  session: String,
  ref: String,
) -> Result(BitArray, #(String, String)) {
  fetch_media(gateway, db, home, session, ref) |> result.map_error(describe)
}

pub fn media_chunk(
  gateway: manager.Manager,
  db: storage.Storage,
  session: String,
  ref: String,
  offset: Int,
) -> Result(#(BitArray, Option(Int)), #(String, String)) {
  media_chunk_at(gateway, db, settings.home(), session, ref, offset)
}

pub fn media_chunk_at(
  gateway: manager.Manager,
  db: storage.Storage,
  home: String,
  session: String,
  ref: String,
  offset: Int,
) -> Result(#(BitArray, Option(Int)), #(String, String)) {
  fetch_media_chunk(gateway, db, home, session, ref, offset)
  |> result.map_error(describe)
}

/// The most one reply carries: a kernel frame is at most 8 MiB, and base64
/// holds four thirds of the bytes it encodes.
pub const media_page_bytes = 5_242_880

const max_media_bytes = 20_971_520

fn prepare_media(
  db: storage.Storage,
  home: String,
  session: String,
  ref: String,
) -> Result(#(ledger.Bot, List(#(String, json.Json))), Error) {
  use bot <- result.try(stored(ledger.for_session_at(db, home, session)))
  use target <- result.try(
    media_refs.parse(ref, bot.id)
    |> result.replace_error(Refused(
      "invalid",
      "use a media ref from a discord event or discord.history()",
    )),
  )
  use fields <- result.map(media_fields(db, bot, target))
  #(bot, fields)
}

fn fetch_media_chunk(
  gateway: manager.Manager,
  db: storage.Storage,
  home: String,
  session: String,
  ref: String,
  offset: Int,
) -> Result(#(BitArray, Option(Int)), Error) {
  use _ <- result.try(require_nonnegative(offset))
  use #(bot, fields) <- result.try(prepare_media(db, home, session, ref))
  fetch_chunk(gateway, bot, fields, offset)
}

fn fetch_media(
  gateway: manager.Manager,
  db: storage.Storage,
  home: String,
  session: String,
  ref: String,
) -> Result(BitArray, Error) {
  use #(bot, fields) <- result.try(prepare_media(db, home, session, ref))
  fetch_media_pages(gateway, bot, fields, 0, [], 0)
}

fn fetch_media_pages(
  gateway: manager.Manager,
  bot: ledger.Bot,
  fields: List(#(String, json.Json)),
  offset: Int,
  pages: List(BitArray),
  total: Int,
) -> Result(BitArray, Error) {
  use #(page, next) <- result.try(fetch_chunk(gateway, bot, fields, offset))
  let total = total + bit_array.byte_size(page)
  use _ <- result.try(media_size(total, max_media_bytes))
  let pages = [page, ..pages]
  case next {
    Some(next_offset) ->
      fetch_media_pages(gateway, bot, fields, next_offset, pages, total)
    None -> Ok(bit_array.concat(list.reverse(pages)))
  }
}

fn require_nonnegative(offset: Int) -> Result(Nil, Error) {
  use <- bool.guard(when: offset >= 0, return: Ok(Nil))
  Error(Refused("invalid", "offset must be nonnegative"))
}

fn fetch_chunk(
  gateway: manager.Manager,
  bot: ledger.Bot,
  fields: List(#(String, json.Json)),
  offset: Int,
) -> Result(#(BitArray, Option(Int)), Error) {
  use _ <- result.try(require_nonnegative(offset))
  use answer <- result.try(
    ask(gateway, bot, [
      #("op", json.string("media")),
      #("offset", json.int(offset)),
      #("max_bytes", json.int(media_page_bytes)),
      ..fields
    ]),
  )
  use #(data, next_offset) <- result.try(
    decode.run(answer, {
      use data <- decode.field("data", decode.string)
      use next_offset <- decode.optional_field(
        "next_offset",
        None,
        decode.optional(decode.int),
      )
      decode.success(#(data, next_offset))
    })
    |> result.replace_error(Refused("discord", unexpected)),
  )
  let max_b64 = 4 * { { media_page_bytes + 2 } / 3 }
  use _ <- result.try(case string.code_unit_size(data) <= max_b64 {
    True -> Ok(Nil)
    False -> Error(Refused("discord", unexpected))
  })
  use bytes <- result.try(
    bit_array.base64_decode(data)
    |> result.replace_error(Refused("discord", unexpected)),
  )
  let size = bit_array.byte_size(bytes)
  use _ <- result.try(case size <= media_page_bytes {
    True -> Ok(Nil)
    False -> Error(Refused("discord", unexpected))
  })
  use _ <- result.try(media_size(offset + size, max_media_bytes))
  use _ <- result.try(case next_offset {
    None -> Ok(Nil)
    Some(next) ->
      case size > 0 && next == offset + size && next <= max_media_bytes {
        True -> Ok(Nil)
        False -> Error(Refused("discord", unexpected))
      }
  })
  Ok(#(bytes, next_offset))
}

fn media_size(size: Int, max: Int) -> Result(Nil, Error) {
  use <- bool.guard(when: size <= max, return: Ok(Nil))
  Error(Refused("invalid", "that discord file is bigger than 20 MiB"))
}

fn media_fields(
  db: storage.Storage,
  bot: ledger.Bot,
  target: media_refs.Target,
) -> Result(List(#(String, json.Json)), Error) {
  let #(kind, id, fields) = case target {
    media_refs.CustomEmote(id, animated) -> #(
      "emote",
      id,
      Ok([#("animated", json.bool(animated))]),
    )
    media_refs.MessageAsset(location, kind, id) -> #(
      media_refs.kind_name(kind),
      id,
      media_message_fields(db, bot, location),
    )
  }
  fields
  |> result.map(fn(fields) {
    [#("kind", json.string(kind)), #("asset_id", json.string(id)), ..fields]
  })
}

fn media_message_fields(
  db: storage.Storage,
  bot: ledger.Bot,
  location: media_refs.Location,
) -> Result(List(#(String, json.Json)), Error) {
  use channel <- result.try(
    storage.snapshot(db, refs.resolve_handle(_, bot.id, location.channel))
    |> stored_text,
  )
  use channel <- result.try(case channel {
    refs.Found(channel) ->
      check_visible(db, bot, channel, refs.handle(location.channel))
    _ ->
      Error(Refused(
        "not_found",
        "this bot doesn't know the channel for that media ref",
      ))
  })
  use message <- result.try(
    storage.snapshot(db, refs.resolve_number(
      _,
      bot.id,
      channel,
      location.message,
    ))
    |> stored_text,
  )
  use message <- result.try(case message {
    Some(message) -> Ok(message)
    None ->
      Error(Refused(
        "not_found",
        "this bot doesn't know the message for that media ref",
      ))
  })
  Ok([
    #("channel_id", json.string(channel)),
    #("message_id", json.string(message)),
  ])
}

/// Recent messages, oldest first, each with its number in the channel.
fn history(
  gateway: manager.Manager,
  db: storage.Storage,
  bot: ledger.Bot,
  channel: String,
  request: List(#(String, json.Json)),
) -> Result(json.Json, Error) {
  use answer <- result.try(ask(gateway, bot, request))
  use messages <- result.try(
    decode.run(answer, decode.list(ingest.decoder()))
    |> result.replace_error(Refused("discord", unexpected)),
  )
  storage.query(db, fn(connection) {
    storage.transaction(connection, fn() {
      use channel <- result.try(refs.channel(
        connection,
        bot.id,
        channel,
        None,
        None,
      ))
      use rows <- result.map(
        list.try_map(messages, visible_history_row(
          connection,
          bot,
          channel.ref,
          _,
          False,
        )),
      )
      option.values(rows)
    })
  })
  |> stored_text
  |> result.map(json.preprocessed_array)
}

fn visible_history_row(
  connection: sqlight.Connection,
  bot: ledger.Bot,
  channel_ref: Int,
  message: ingest.Message,
  reveal: Bool,
) -> Result(Option(json.Json), String) {
  let render = fn() {
    let masked = ingest.masked(message)
    let shown = case reveal {
      True -> message
      False -> masked
    }
    history_row(connection, bot.id, channel_ref, shown, ingest.excerpt(masked))
    |> result.map(Some)
  }
  case
    ingest.recall_question(
      message.content,
      option.or(bot.user_id, bot.application_id),
    ),
    message.reply_to,
    message.author.bot
  {
    Some(_), _, _ -> Ok(None)
    None, Some(source), True -> {
      use hidden <- result.try(memory_sql.private_reply(
        db: connection,
        channel: message.channel_id,
        source: source,
        author: message.author.id,
      ))
      case hidden {
        [] -> render()
        _ -> Ok(None)
      }
    }
    _, _, _ -> render()
  }
}

fn history_row(
  connection: sqlight.Connection,
  bot: String,
  channel: Int,
  message: ingest.Message,
  excerpt: Option(String),
) -> Result(json.Json, String) {
  // History carries no server nicknames, so it never overwrites the name a
  // live event recorded.
  use met <- result.try(refs.message(
    connection,
    bot,
    message.channel_id,
    message.id,
    Some(message.author.id),
    None,
    excerpt,
  ))
  let location = media_refs.Location(bot, channel, met.number)
  let name = option.unwrap(met.author, ingest.author_name(message))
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
  Ok(
    json.object([
      #("number", json.int(met.number)),
      #("author", json.string(name)),
      #("username", json.string(message.author.username)),
      #("bot", json.bool(message.author.bot)),
      #("content", json.string(message.content)),
      #("timestamp", json.nullable(message.timestamp, json.string)),
      #("reply_to", json.nullable(reply, json.int)),
      #(
        "attachments",
        json.array(message.attachments, fn(item) {
          json.object([
            #("filename", json.string(item.filename)),
            #(
              "ref",
              json.nullable(ingest.attachment_ref(location, item), json.string),
            ),
          ])
        }),
      ),
      #(
        "sticker_items",
        json.array(message.sticker_items, fn(item) {
          json.object([
            #("id", json.string(item.id)),
            #("name", json.string(item.name)),
            #("format_type", json.int(item.format_type)),
            #(
              "ref",
              json.nullable(ingest.sticker_ref(location, item), json.string),
            ),
          ])
        }),
      ),
      #(
        "emotes",
        json.array(media_refs.emotes(message.content), fn(item) {
          json.object([
            #("name", json.string(item.name)),
            #("animated", json.bool(item.animated)),
            #("ref", json.string(item.ref)),
          ])
        }),
      ),
    ]),
  )
}

/// A send or DM: `{messages, channel}` by number and handle, and the channel
/// joins the ones the session may act in. The first part of the text is what
/// a later reaction to the message quotes.
fn sent(
  gateway: manager.Manager,
  db: storage.Storage,
  bot: ledger.Bot,
  request: List(#(String, json.Json)),
  content: String,
) -> Result(json.Json, Error) {
  use answer <- result.try(ask(gateway, bot, request))
  use #(ids, channel) <- result.try(
    decode.run(answer, {
      use ids <- decode.field("ids", decode.list(decode.string))
      use channel <- decode.field("channel_id", decode.string)
      decode.success(#(ids, channel))
    })
    |> result.replace_error(Refused("discord", unexpected)),
  )
  manager.sent(gateway, bot.id, channel)
  use _ <- result.try(case list.last(ids) {
    Ok(last) -> stored(ledger.note_sent(db, bot.id, channel, last))
    Error(_) -> Ok(Nil)
  })
  use #(handle, numbers) <- result.try(
    storage.query(db, fn(connection) {
      storage.transaction(connection, fn() {
        use handle <- result.try(
          refs.channel(connection, bot.id, channel, None, None)
          |> result.map(fn(channel) { channel.ref }),
        )
        use numbers <- result.try(
          list.index_map(ids, fn(id, index) { #(id, index) })
          |> list.try_map(fn(entry) {
            let excerpt = case entry.1 {
              0 -> ingest.preview(content)
              _ -> None
            }
            refs.message(
              connection,
              bot.id,
              channel,
              entry.0,
              bot.user_id,
              bot.username,
              excerpt,
            )
            |> result.map(fn(met) { met.number })
          }),
        )
        Ok(#(handle, numbers))
      })
    })
    |> stored_text,
  )
  Ok(
    json.object([
      #("messages", json.array(numbers, json.int)),
      #("channel", json.string(refs.handle(handle))),
    ]),
  )
}
