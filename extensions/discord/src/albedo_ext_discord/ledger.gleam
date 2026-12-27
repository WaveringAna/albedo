//// Durable Discord bots: one per session, the channels each one sees, the
//// people allowed to DM it or give it instructions, refused DMs, and the
//// newest message seen in each channel. Bot tokens are staged in `creds.json` under top-level `"discord"`
//// (`credentials.replace`), and `discord_bots.token` holds the reference that
//// selects the active one, with a copy in `token_ref` that marks it as a
//// reference. A token write that fails or is interrupted before its SQLite
//// commit leaves the bot on its previous token. A token saved by an older
//// build stays in `token` with no matching marker and is read as it is. Tokens
//// leave this module only through `runnable` / `runnable_at` (for the bot
//// process environment) and `tokens_at` with `resolve_token` (for ingest and
//// memory checks). The handles and message numbers the session uses are in
//// `refs`.

import albedo_clock
import albedo_ext_discord/generated/sql/bots_sql
import albedo_ext_discord/generated/sql/channels_sql
import albedo_ext_discord/generated/sql/ledger_sql
import albedo_ext_discord/generated/sql/messages/memory_sql
import albedo_sqlite

import albedo_bytes/scalars
import albedo_ext_discord/generated/sql/messages/refs_sql
import albedo_sdk/credentials
import albedo_sdk/input
import albedo_sdk/mail
import albedo_sdk/session_info
import albedo_sdk/sessions
import albedo_sdk/settings
import albedo_sdk/storage
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import sqlight

/// The tables this extension keeps its bots, channels, people, requests,
/// cursors, and refs in.
pub const tables = [
  "discord_bots", "discord_channels", "discord_allowed", "discord_instructors",
  "discord_requests", "discord_cursors", "discord_channel_refs",
  "discord_message_refs", "discord_memory_epochs", "discord_memory_routes",
  "discord_question_cards",
]

pub type Bot {
  Bot(
    id: String,
    session: String,
    name: String,
    owner_id: String,
    enabled: Bool,
    /// From READY, or before that the bot user id the token carries.
    application_id: Option(String),
    user_id: Option(String),
    username: Option(String),
    revision: Int,
  )
}

pub type Overview {
  Overview(bot: Bot, channels: Int, allowed: Int, requests: Int)
}

/// What the manager needs to run a bot.
/// A bot to keep connected. `token` is its token, or why it could not be
/// read; one unreadable token never hides the other bots.
pub type Runnable {
  Runnable(
    id: String,
    session: String,
    token: Result(String, String),
    enabled: Bool,
  )
}

pub type Channel {
  Channel(
    channel_id: String,
    guild_id: Option(String),
    guild_name: Option(String),
    channel_name: Option(String),
    delivery: String,
    mentions_only: Bool,
  )
}

/// Someone the owner listed by Discord user id. `dm` lets them DM the bot;
/// `instructions` makes what they send instructions (`Standing`).
pub type Person {
  Person(
    user_id: String,
    name: Option(String),
    added_at: Int,
    dm: Bool,
    instructions: Bool,
  )
}

/// The switches a write sets; None keeps the stored one. A new person may DM
/// and does not give instructions.
pub type Access {
  Access(dm: Option(Bool), instructions: Option(Bool))
}

/// How the session takes a message: an instructor's carries the owner's
/// standing, anyone else's is conversation.
pub type Standing {
  Instructor
  Conversation
}

pub type Request =
  ledger_sql.RequestsRow

/// Changes a PATCH asks for; None keeps the stored value.
pub type Patch {
  Patch(
    name: Option(String),
    token: Option(String),
    owner_id: Option(String),
    enabled: Option(Bool),
  )
}

pub type Error {
  Invalid(String)
  NotFound
  SessionNotFound
  Exists
  Conflict
  Storage(String)
}

/// Refused DMs kept per bot; the oldest go first.
const request_limit = 50

/// Creates the Discord tables, after the inbox they refer to.
pub fn initialise(
  db: storage.Storage,
  inbox: input.Inbox,
) -> Result(Nil, String) {
  use _ <- result.try(inbox.initialise(db))
  storage.query(db, fn(connection) {
    use _ <- result.try(ledger_sql.initialise_schema(db: connection))
    // `token_ref` holds a copy of `token` when that is a staged-secret
    // reference (`credentials.SecretColumn`).
    use _ <- result.try(ledger_sql.add_token_ref(db: connection))
    use _ <- result.try(refs_sql.initialise_schema(db: connection))
    use _ <- result.try(memory_sql.initialise(connection))
    // A fresh install runs before the host creates sessions. Only existing
    // bots need an epoch backfilled from a previous database.
    use sessions <- result.try(memory_sql.untracked_bots(connection))
    list.try_each(sessions, memory_sql.seed_epoch(connection, _))
  })
}

const creds_section = "discord"

/// The bot tokens staged in `creds.json`, or why they could not be read. Read
/// them outside the writer: the file is read under the settings lock. Only a
/// bot whose column holds a reference needs them, so an unreadable file
/// leaves bots with legacy tokens working.
pub type Tokens =
  Result(credentials.Staged, String)

pub fn tokens_at(home: String) -> Tokens {
  credentials.staged(home, creds_section)
}

/// Whether a bot's column names a token `tokens` lacks, which a rotation
/// committing between the two reads also shows (`credentials.misses`).
pub fn token_misses(
  tokens: Tokens,
  bot: String,
  stored: String,
  marker: Option(String),
) -> Bool {
  credentials.misses(tokens, bot, credentials.SecretColumn(stored, marker))
}

/// Runs `attempt` with the staged tokens, and again with both read afresh
/// while it answers `Reread` (`credentials.consistently`).
pub fn with_tokens(
  home: String,
  attempt: fn(Tokens) -> Result(credentials.Read(a), e),
) -> Result(a, e) {
  credentials.consistently(home, creds_section, attempt)
}

pub fn no_tokens() -> Tokens {
  Ok(credentials.no_staged())
}

/// The token a bot's `discord_bots.token` and `token_ref` select: a staged
/// token, `""` when its reference names none (as after a move), or a legacy
/// token kept in SQLite. An error means the bot holds a reference and
/// `creds.json` could not be read.
pub fn resolve_token(
  tokens: Tokens,
  bot: String,
  stored: String,
  marker: Option(String),
) -> Result(String, String) {
  credentials.resolve(tokens, bot, credentials.SecretColumn(stored, marker))
}

/// The token for describing a bot, `""` when it cannot be read.
fn shown_token(
  tokens: Tokens,
  bot: String,
  stored: String,
  marker: Option(String),
) -> String {
  resolve_token(tokens, bot, stored, marker) |> result.unwrap("")
}

/// Removes the tokens in creds.json that no bot selects: those of deleted
/// bots, including the bots a session deletion cascaded, and those an
/// interrupted create or edit left. It reads the bots under the settings lock
/// that every token change holds until its cleanup.
pub fn sweep_tokens(db: storage.Storage, home: String) -> Result(Nil, String) {
  credentials.sweep(home, creds_section, fn() {
    use rows <- result.map(storage.reading(db, ledger_sql.token_refs(db: _)))
    dict.from_list(
      list.map(rows, fn(row) {
        #(row.id, credentials.SecretColumn(row.token, row.token_ref))
      }),
    )
  })
}

fn stored_bot(
  id: String,
  session: String,
  name: String,
  owner_id: String,
  enabled: Int,
  application_id: Option(String),
  user_id: Option(String),
  username: Option(String),
  revision: Int,
  token: String,
) -> Bot {
  let application = case application_id {
    Some(_) -> application_id
    None -> token_user(token) |> option.from_result
  }
  Bot(
    id,
    session,
    name,
    owner_id,
    enabled == 1,
    application,
    user_id,
    username,
    revision,
  )
}

fn bot_from_row_with_token(row: bots_sql.BotRow, token: String) -> Bot {
  stored_bot(
    row.id,
    row.session,
    row.name,
    row.owner_id,
    row.enabled,
    row.application_id,
    row.user_id,
    row.username,
    row.revision,
    token,
  )
}

fn bot_from_row_at(home: String, row: bots_sql.BotRow) -> Result(Bot, Error) {
  case row.application_id {
    Some(_) -> Ok(bot_from_row_with_token(row, ""))
    None ->
      Ok(bot_from_row_with_token(
        row,
        shown_token(tokens_at(home), row.id, row.token, row.token_ref),
      ))
  }
}

fn overview_from_row_with_tokens(
  row: bots_sql.OverviewRow,
  tokens: Tokens,
) -> Overview {
  let token = shown_token(tokens, row.id, row.token, row.token_ref)
  Overview(
    stored_bot(
      row.id,
      row.session,
      row.name,
      row.owner_id,
      row.enabled,
      row.application_id,
      row.user_id,
      row.username,
      row.revision,
      token,
    ),
    row.channels,
    row.allowed,
    row.requests,
  )
}

pub fn list_all_at(
  db: storage.Storage,
  home: String,
) -> Result(List(Overview), Error) {
  use rows <- result.try(
    storage.snapshot(db, bots_sql.list_all(db: _))
    |> result.map_error(Storage),
  )
  let need_tokens =
    list.any(rows, fn(row) { option.is_none(row.application_id) })
  let tokens = case need_tokens {
    True -> tokens_at(home)
    False -> no_tokens()
  }
  Ok(list.map(rows, overview_from_row_with_tokens(_, tokens)))
}

pub fn overview_at(
  db: storage.Storage,
  home: String,
  id: String,
) -> Result(Overview, Error) {
  use row <- result.try(
    storage.snapshot(db, bots_sql.overview(db: _, id: id))
    |> result.map_error(Storage)
    |> albedo_sqlite.first(missing: NotFound),
  )
  let tokens = case row.application_id {
    Some(_) -> no_tokens()
    None -> tokens_at(home)
  }
  Ok(overview_from_row_with_tokens(row, tokens))
}

pub fn find_at(
  db: storage.Storage,
  home: String,
  id: String,
) -> Result(Bot, Error) {
  use row <- result.try(storage.snapshot(db, find_raw_on(_, id)))
  bot_from_row_at(home, row)
}

fn find_raw_on(
  connection: sqlight.Connection,
  id: String,
) -> Result(bots_sql.BotRow, Error) {
  bots_sql.find(db: connection, id: id)
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: NotFound)
}

/// The bot a session acts through.
pub fn for_session(db: storage.Storage, session: String) -> Result(Bot, Error) {
  for_session_at(db, settings.home(), session)
}

pub fn for_session_at(
  db: storage.Storage,
  home: String,
  session: String,
) -> Result(Bot, Error) {
  use row <- result.try(
    storage.snapshot(db, bots_sql.for_session(db: _, session: session))
    |> result.map_error(Storage)
    |> albedo_sqlite.first(missing: NotFound),
  )
  bot_from_row_at(home, row)
}

/// The enabled bots of `sessions`, each with the names of the channels it
/// sees.
pub fn armed(
  db: storage.Storage,
  sessions: List(String),
) -> Result(List(#(Bot, List(String))), String) {
  armed_at(db, settings.home(), sessions)
}

fn armed_at(
  db: storage.Storage,
  home: String,
  sessions: List(String),
) -> Result(List(#(Bot, List(String))), String) {
  use entries <- result.try(
    storage.snapshot(db, fn(connection) {
      use bots <- result.try(bots_sql.armed_bots(
        db: connection,
        sessions: json.to_string(json.array(sessions, json.string)),
      ))
      list.try_map(bots, fn(bot) {
        ledger_sql.armed(db: connection, id: bot.id)
        |> result.map(fn(channels) { #(bot, channels) })
      })
    }),
  )
  let need_tokens =
    list.any(entries, fn(entry) { option.is_none({ entry.0 }.application_id) })
  let tokens = case need_tokens {
    True -> tokens_at(home)
    False -> no_tokens()
  }
  Ok(
    list.map(entries, fn(entry) {
      let #(row, channels) = entry
      let token = shown_token(tokens, row.id, row.token, row.token_ref)
      #(bot_from_row_with_token(row, token), channels)
    }),
  )
}

/// Turns a session's bot off on this daemon, for a session that moved; its
/// name when it was still on.
pub fn retire(
  db: storage.Storage,
  session: String,
) -> Result(Option(String), String) {
  storage.query(db, ledger_sql.retire(db: _, session: session))
  |> albedo_sqlite.optional_first
}

/// Bots the manager keeps connected; a session still being imported has none.
pub fn runnable_at(
  db: storage.Storage,
  home: String,
) -> Result(List(Runnable), Error) {
  // The tokens are read before the rows, and both again when a rotation
  // committed between the two reads.
  use bots <- result.try({
    use tokens <- with_tokens(home)
    use rows <- result.map(
      storage.reading(db, ledger_sql.runnable(db: _))
      |> result.map_error(Storage),
    )
    let bots =
      list.map(rows, fn(row) {
        let token = resolve_token(tokens, row.id, row.token, row.token_ref)
        #(row.session, Runnable(row.id, row.session, token, row.enabled == 1))
      })
    case
      list.any(rows, fn(row) {
        token_misses(tokens, row.id, row.token, row.token_ref)
      })
    {
      True -> credentials.Reread(bots)
      False -> credentials.Answer(bots)
    }
  })
  use importing <- result.map(
    sessions.importing(db, list.map(bots, fn(bot) { bot.0 }))
    |> result.map_error(Storage),
  )
  list.filter_map(bots, fn(bot) {
    case set.contains(importing, bot.0) {
      True -> Error(Nil)
      False -> Ok(bot.1)
    }
  })
}

pub fn create_at(
  db: storage.Storage,
  home: String,
  session: String,
  name: String,
  token: String,
  owner_id: String,
) -> Result(Bot, Error) {
  use _ <- result.try(validate_name(name))
  use _ <- result.try(validate_token(token))
  use _ <- result.try(validate_owner(owner_id))
  use _ <- result.try(storage.snapshot(db, check_create_slot(db, _, session)))
  let id = mail.new_id()
  // The token is staged in creds.json and the row that stores its reference
  // is inserted under the settings lock. A failed insert drops the token; a
  // crash between the two leaves an orphan that `sweep_tokens` removes.
  use row <- result.map(
    replace_token(home, id, token, fn(reference) {
      storage.query(db, fn(connection) {
        use <- storage.transaction_with(connection, Storage)
        use _ <- result.try(check_create_slot(db, connection, session))
        use _ <- result.try(
          ledger_sql.insert_bot(
            db: connection,
            id: Some(id),
            session: session,
            name: name,
            token: reference,
            token_ref: Some(reference),
            owner_id: owner_id,
            created_at: Some(albedo_clock.system_ms()),
          )
          |> result.map_error(Storage),
        )
        find_raw_on(connection, id)
      })
    }),
  )
  bot_from_row_with_token(row, token)
}

fn replace_token(
  home: String,
  id: String,
  token: String,
  commit: fn(String) -> Result(a, Error),
) -> Result(a, Error) {
  credentials.replace(home, creds_section, id, token, commit, Storage)
}

fn check_create_slot(
  db: storage.Storage,
  connection: sqlight.Connection,
  session: String,
) -> Result(Nil, Error) {
  use standing <- result.try(
    sessions.standing_in(db, connection, session)
    |> result.map_error(Storage),
  )
  use existing <- result.try(
    ledger_sql.count_session_bots(db: connection, session: session)
    |> result.map_error(Storage)
    |> albedo_sqlite.optional_first
    |> result.map(option.unwrap(_, 0)),
  )
  case standing, existing {
    None, _ -> Error(SessionNotFound)
    // Its activation replaces every imported token, so a bot created now
    // would lose the one it was given.
    Some(session_info.Standing(importing: True, ..)), _ -> Error(Conflict)
    _, 0 -> Ok(Nil)
    _, _ -> Error(Exists)
  }
}

/// One revision guards the whole edit. A new token is a new bot user, so
/// what READY recorded for the old one is cleared and the memory epoch rotates.
pub fn patch_at(
  db: storage.Storage,
  home: String,
  id: String,
  revision: Int,
  patch: Patch,
) -> Result(Bot, Error) {
  use _ <- result.try(check(patch.name, validate_name))
  use _ <- result.try(check(patch.token, validate_token))
  use _ <- result.try(check(patch.owner_id, validate_owner))
  case patch.token {
    None -> {
      use row <- result.try(
        storage.query(db, fn(connection) {
          use <- storage.transaction_with(connection, Storage)
          apply_patch(db, connection, id, revision, patch, None)
        }),
      )
      bot_from_row_at(home, row)
    }
    Some(token) -> {
      use _ <- result.try(storage.snapshot(db, check_revision(_, id, revision)))
      // The new token is staged under a fresh name while the bot keeps its
      // old one, and the revision-checked update, which also rotates the
      // memory epoch, selects it. The settings lock is held from the stage
      // to the cleanup, so cleanup and sweeps order by that commit, never by
      // a clock.
      use row <- result.map(
        replace_token(home, id, token, fn(reference) {
          storage.query(db, fn(connection) {
            use <- storage.transaction_with(connection, Storage)
            apply_patch(db, connection, id, revision, patch, Some(reference))
          })
        }),
      )
      bot_from_row_with_token(row, token)
    }
  }
}

fn check_revision(
  connection: sqlight.Connection,
  id: String,
  revision: Int,
) -> Result(bots_sql.BotRow, Error) {
  use current <- result.try(find_raw_on(connection, id))
  case current.revision == revision {
    True -> Ok(current)
    False -> Error(Conflict)
  }
}

fn apply_patch(
  db: storage.Storage,
  connection: sqlight.Connection,
  id: String,
  revision: Int,
  patch: Patch,
  stored_token: Option(String),
) -> Result(bots_sql.BotRow, Error) {
  use current <- result.try(check_revision(connection, id, revision))
  use _ <- result.try(case stored_token {
    Some(_) -> ensure_settled(db, connection, current.session)
    None -> Ok(Nil)
  })
  use _ <- result.try(
    ledger_sql.update_bot(
      db: connection,
      name: patch.name,
      token: stored_token,
      token_ref: stored_token,
      owner_id: patch.owner_id,
      enabled: option.map(patch.enabled, fn(enabled) {
        case enabled {
          True -> 1
          False -> 0
        }
      }),
      id: id,
      revision: revision,
    )
    |> result.map_error(Storage),
  )
  use _ <- result.try(case stored_token {
    Some(_) ->
      memory_sql.rotate_epoch(db: connection, session: current.session)
      |> result.map_error(Storage)
    None -> Ok(Nil)
  })
  find_raw_on(connection, id)
}

/// Refuses a token edit to a session a transfer is still importing, as
/// `Conflict`: its activation replaces every imported token, so the edit
/// would be lost. Checked in the writer transaction that saves the token, so
/// it orders with the activation.
fn ensure_settled(
  db: storage.Storage,
  connection: sqlight.Connection,
  session: String,
) -> Result(Nil, Error) {
  use standing <- result.try(
    sessions.standing_in(db, connection, session)
    |> result.map_error(Storage),
  )
  case standing {
    Some(session_info.Standing(importing: True, ..)) -> Error(Conflict)
    _ -> Ok(Nil)
  }
}

fn check(
  value: Option(a),
  validate: fn(a) -> Result(Nil, Error),
) -> Result(Nil, Error) {
  case value {
    Some(value) -> validate(value)
    None -> Ok(Nil)
  }
}

pub fn delete_at(
  db: storage.Storage,
  home: String,
  id: String,
  revision: Int,
) -> Result(Bot, Error) {
  // Read before the delete, which the reply describes, and before the
  // writer, since creds.json is read under the settings lock. The delete
  // does not need it: an unreadable file only blanks the token it describes.
  let tokens = tokens_at(home)
  use row <- result.map(
    storage.query(db, fn(connection) {
      use <- storage.transaction_with(connection, Storage)
      use row <- result.try(check_revision(connection, id, revision))
      ledger_sql.delete(db: connection, id: id)
      |> result.map_error(Storage)
      |> result.replace(row)
    }),
  )
  // The bot keeps its token until its row is gone. A failure to remove the
  // token here leaves it for `sweep_tokens`.
  let _forgotten =
    credentials.forget(
      home,
      creds_section,
      id,
      credentials.SecretColumn(row.token, row.token_ref),
    )
  bot_from_row_with_token(
    row,
    shown_token(tokens, id, row.token, row.token_ref),
  )
}

/// What READY said the bot is.
pub fn record_identity(
  db: storage.Storage,
  id: String,
  user_id: String,
  username: String,
  application_id: Option(String),
) -> Result(Nil, Error) {
  storage.query(db, ledger_sql.record_identity(
    db: _,
    user_id: Some(user_id),
    username: Some(username),
    application_id: application_id,
    id: id,
  ))
  |> result.map_error(Storage)
}

fn channel_from_row(row: channels_sql.ChannelRow) -> Channel {
  Channel(
    row.channel_id,
    row.guild_id,
    row.guild_name,
    row.channel_name,
    row.delivery,
    row.mentions_only == 1,
  )
}

pub fn channels(
  db: storage.Storage,
  bot: String,
) -> Result(List(Channel), Error) {
  storage.snapshot(db, channels_sql.channels(db: _, bot: bot))
  |> result.map(list.map(_, channel_from_row))
  |> result.map_error(Storage)
}

/// The row a guild message in `channel` follows: its own, else its parent's
/// (a thread follows the channel it hangs off).
pub fn channel_config(
  connection: sqlight.Connection,
  bot: String,
  channel: String,
  parent: Option(String),
) -> Result(Option(Channel), String) {
  channels_sql.channel_config(
    db: connection,
    bot: bot,
    channel: channel,
    parent_channel: option.unwrap(parent, channel),
  )
  |> albedo_sqlite.optional_first
  |> result.map(option.map(_, channel_from_row))
}

/// "off" removes the row: no row means the bot does not see the channel.
/// A configuration write to the bot other than its own fields, a channel or
/// an allowed person, is a new revision, so a client's older copy no longer
/// matches.
fn bump(connection: sqlight.Connection, bot: String) -> Result(Nil, Error) {
  ledger_sql.bump_revision(db: connection, id: bot)
  |> result.map_error(Storage)
}

pub fn set_channel(
  db: storage.Storage,
  bot: String,
  channel: Channel,
) -> Result(Nil, Error) {
  use _ <- result.try(case channel.delivery {
    "off" | "turn" | "tool" -> Ok(Nil)
    _ -> Error(Invalid("delivery must be off, turn or tool"))
  })
  use _ <- result.try(validate_snowflake(channel.channel_id, "channel id"))
  storage.query(db, fn(connection) {
    use <- storage.transaction_with(connection, Storage)
    use _ <- result.try(find_raw_on(connection, bot))
    use _ <- result.try(bump(connection, bot))
    case channel.delivery {
      "off" ->
        ledger_sql.delete_channel(
          db: connection,
          bot: bot,
          channel_id: channel.channel_id,
        )
        |> result.map_error(Storage)
      _ ->
        ledger_sql.upsert_channel(
          db: connection,
          bot: bot,
          channel_id: channel.channel_id,
          guild_id: channel.guild_id,
          guild_name: channel.guild_name,
          channel_name: channel.channel_name,
          delivery: channel.delivery,
          mentions_only: case channel.mentions_only {
            True -> 1
            False -> 0
          },
        )
        |> result.map_error(Storage)
    }
  })
}

pub fn people(db: storage.Storage, bot: String) -> Result(List(Person), Error) {
  storage.snapshot(db, people_on(_, bot))
  |> result.map_error(Storage)
}

fn people_on(
  connection: sqlight.Connection,
  bot: String,
) -> Result(List(Person), String) {
  use rows <- result.map(ledger_sql.people(db: connection, bot: bot))
  list.map(rows, fn(row) {
    Person(
      row.user_id,
      row.name,
      row.added_at,
      row.dm == 1,
      row.instructions == 1,
    )
  })
}

/// Newest first.
pub fn requests(
  db: storage.Storage,
  bot: String,
) -> Result(List(Request), Error) {
  storage.snapshot(db, ledger_sql.requests(db: _, bot: bot))
  |> result.map_error(Storage)
}

/// Adds, renames or changes a person, refusing one left with neither switch
/// on. Letting them DM drops their pending request; a rename keeps when they
/// were first added.
pub fn set_person(
  db: storage.Storage,
  bot: String,
  user_id: String,
  name: Option(String),
  access: Access,
) -> Result(Person, Error) {
  use _ <- result.try(validate_snowflake(user_id, "user id"))
  storage.query(db, fn(connection) {
    use <- storage.transaction_with(connection, Storage)
    use _ <- result.try(find_raw_on(connection, bot))
    use stored <- result.try(
      person_on(connection, bot, user_id) |> result.map_error(Storage),
    )
    let #(dm, instructions) = case stored {
      Some(person) -> #(person.dm, person.instructions)
      None -> #(True, False)
    }
    let dm = option.unwrap(access.dm, dm)
    let instructions = option.unwrap(access.instructions, instructions)
    // The name moves with the person when a switch moves them between tables.
    let name = option.or(name, option.then(stored, fn(person) { person.name }))
    use <- bool.guard(
      when: !dm && !instructions,
      return: Error(Invalid(
        "a person needs DMs or instructions on; remove them instead",
      )),
    )
    use _ <- result.try(bump(connection, bot))
    use _ <- result.try(
      write_switches(connection, bot, user_id, name, dm, instructions)
      |> result.map_error(Storage),
    )
    person_on(connection, bot, user_id)
    |> result.map_error(Storage)
    |> result.try(option.to_result(_, NotFound))
  })
}

/// Puts a person in the table of each switch that is on and takes them out
/// of the other.
fn write_switches(
  connection: sqlight.Connection,
  bot: String,
  user_id: String,
  name: Option(String),
  dm: Bool,
  instructions: Bool,
) -> Result(Nil, String) {
  let added_at = albedo_clock.system_ms()
  use _ <- result.try(case dm {
    True -> {
      use _ <- result.try(ledger_sql.upsert_allowed_user(
        db: connection,
        bot:,
        user_id:,
        name:,
        added_at:,
      ))
      ledger_sql.dismiss(db: connection, bot:, user_id:)
    }
    False -> ledger_sql.disallow(db: connection, bot:, user_id:)
  })
  case instructions {
    True ->
      ledger_sql.upsert_instructor(
        db: connection,
        bot:,
        user_id:,
        name:,
        added_at:,
      )
    False ->
      ledger_sql.unlist_instructor(db: connection, bot:, user_id:)
      |> result.replace(Nil)
  }
}

fn person_on(
  connection: sqlight.Connection,
  bot: String,
  user_id: String,
) -> Result(Option(Person), String) {
  use people <- result.map(people_on(connection, bot))
  list.find(people, fn(person) { person.user_id == user_id })
  |> option.from_result
}

/// Deletes one row of the bot's; with `configuration`, the row is part of
/// the bot's configuration, so its revision advances with the delete.
fn remove(
  db: storage.Storage,
  bot: String,
  configuration: Bool,
  delete: fn(sqlight.Connection) -> Result(List(String), String),
) -> Result(Nil, Error) {
  storage.query(db, fn(connection) {
    use <- storage.transaction_with(connection, Storage)
    use _ <- result.try(find_raw_on(connection, bot))
    use _ <- result.try(
      delete(connection)
      |> result.map_error(Storage)
      |> albedo_sqlite.first(missing: NotFound),
    )
    case configuration {
      True -> bump(connection, bot)
      False -> Ok(Nil)
    }
  })
}

/// Takes a person off the list, both switches at once.
pub fn remove_person(
  db: storage.Storage,
  bot: String,
  user_id: String,
) -> Result(Nil, Error) {
  remove(db, bot, True, fn(connection) {
    use dm <- result.try(ledger_sql.disallow(db: connection, bot:, user_id:))
    use instructor <- result.map(ledger_sql.unlist_instructor(
      db: connection,
      bot:,
      user_id:,
    ))
    list.append(dm, instructor)
  })
}

/// A pending request is not configuration, so dismissing one leaves the
/// revision.
pub fn dismiss(
  db: storage.Storage,
  bot: String,
  user_id: String,
) -> Result(Nil, Error) {
  remove(db, bot, False, ledger_sql.dismiss(db: _, bot: bot, user_id: user_id))
}

/// Whether `user_id` may DM the bot, and so be DMed by it.
pub fn whitelisted(
  connection: sqlight.Connection,
  bot: String,
  owner_id: String,
  user_id: String,
) -> Result(Bool, String) {
  use <- bool.guard(when: user_id == owner_id, return: Ok(True))
  ledger_sql.whitelisted(db: connection, bot: bot, user_id: user_id)
  |> result.map(fn(rows) { rows != [] })
}

/// How the session takes a message from `user_id`: the owner and the people
/// listed as instructors by id give instructions, everyone else, bots
/// included, is conversation.
pub fn standing(
  connection: sqlight.Connection,
  bot: String,
  owner_id: String,
  user_id: String,
) -> Result(Standing, String) {
  use <- bool.guard(when: user_id == owner_id, return: Ok(Instructor))
  use rows <- result.map(ledger_sql.instructs(db: connection, bot:, user_id:))
  case rows {
    [] -> Conversation
    _ -> Instructor
  }
}

pub fn may_dm(
  db: storage.Storage,
  bot: Bot,
  user_id: String,
) -> Result(Bool, Error) {
  storage.snapshot(db, whitelisted(_, bot.id, bot.owner_id, user_id))
  |> result.map_error(Storage)
}

/// A refused DM: its sender joins the requests the human can allow, at most
/// `request_limit` per bot.
pub fn refuse(
  connection: sqlight.Connection,
  bot: String,
  user_id: String,
  username: String,
  content: String,
) -> Result(Nil, String) {
  use _ <- result.try(ledger_sql.upsert_access_request(
    db: connection,
    bot: bot,
    user_id: user_id,
    username: username,
    preview: scalars.take(content, 200),
    last_at: albedo_clock.system_ms(),
  ))
  ledger_sql.prune_access_requests(
    db: connection,
    bot: bot,
    request_limit: request_limit,
  )
}

pub fn note_sent(
  db: storage.Storage,
  bot: String,
  channel: String,
  message: String,
) -> Result(Nil, Error) {
  storage.query(db, ledger_sql.upsert_cursor(db: _, bot:, channel:, message:))
  |> result.map_error(Storage)
}

pub fn cursors(
  db: storage.Storage,
  bot: String,
) -> Result(List(#(String, String)), Error) {
  storage.snapshot(db, ledger_sql.cursors(db: _, bot: bot))
  |> result.map(list.map(_, fn(row) { #(row.channel_id, row.last_seen) }))
  |> result.map_error(Storage)
}

/// Channels the session may act in: configured ones, and channels a message
/// was delivered or sent in (threads under them, whitelisted DMs).
pub fn visible(
  db: storage.Storage,
  bot: String,
  channel: String,
) -> Result(Bool, Error) {
  storage.snapshot(db, fn(connection) {
    ledger_sql.visible(db: connection, bot: bot, channel: channel)
    |> result.map_error(Storage)
    |> albedo_sqlite.optional_first
    |> result.map(option.unwrap(_, 0))
  })
  |> result.map(fn(found) { found > 0 })
}

fn validate_name(name: String) -> Result(Nil, Error) {
  use <- bool.guard(
    when: string.trim(name) != "" && scalars.length(name) <= 64,
    return: Ok(Nil),
  )
  Error(Invalid("name must be 1–64 characters"))
}

fn validate_token(token: String) -> Result(Nil, Error) {
  let parts = string.split(token, ".")
  case
    list.length(parts) == 3
    && list.all(parts, fn(part) { part != "" && ascii(part, token_characters) })
    && string.code_unit_size(token) <= 256
  {
    True -> Ok(Nil)
    False ->
      Error(Invalid(
        "token must be a bot token: three dot-separated parts from the developer portal's Bot page",
      ))
  }
}

const token_characters =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"

fn validate_owner(owner: String) -> Result(Nil, Error) {
  validate_snowflake(owner, "owner_id")
}

fn validate_snowflake(value: String, label: String) -> Result(Nil, Error) {
  let length = scalars.length(value)
  case length >= 17 && length <= 20 && ascii(value, "0123456789") {
    True -> Ok(Nil)
    False -> Error(Invalid(label <> " must be a Discord id of 17–20 digits"))
  }
}

fn ascii(text: String, allowed: String) -> Bool {
  text |> string.to_graphemes |> list.all(string.contains(allowed, _))
}

/// The bot user id a token carries in its first segment, as unpadded
/// base64url digits.
fn token_user(token: String) -> Result(String, Nil) {
  let first = case string.split_once(token, ".") {
    Ok(#(first, _)) -> first
    Error(Nil) -> token
  }
  use bytes <- result.try(bit_array.base64_url_decode(first))
  use id <- result.try(bit_array.to_string(bytes))
  case id != "" && list.all(string.to_graphemes(id), is_digit) {
    True -> Ok(id)
    False -> Error(Nil)
  }
}

fn is_digit(grapheme: String) -> Bool {
  string.contains("0123456789", grapheme)
}
