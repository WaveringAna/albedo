//// A moved session's bot with its channels, people, cursors and refs, and
//// the source's bot a move turns off.

import albedo_ext_discord/gateway/manager
import albedo_ext_discord/generated/sql/transfer_sql
import albedo_ext_discord/ledger as discord
import albedo_sdk/credentials
import albedo_sdk/storage
import albedo_sdk/transfer.{Table}
import gleam/bool
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub fn adapter(gateway: manager.Manager) -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "discord",
      [
        Table("discord_memory_epochs", 1, transfer.session_scope),
        Table("discord_bots", 1, transfer.session_scope),
        Table("discord_channels", 1, transfer_sql.bot_scope),
        Table("discord_allowed", 1, transfer_sql.bot_scope),
        Table("discord_instructors", 1, transfer_sql.bot_scope),
        Table("discord_requests", 1, transfer_sql.bot_scope),
        Table("discord_cursors", 1, transfer_sql.bot_scope),
        Table("discord_question_cards", 1, transfer_sql.bot_scope),
        Table("discord_channel_refs", 1, transfer_sql.bot_scope),
        Table("discord_message_refs", 1, transfer_sql.bot_scope),
        Table("discord_memory_routes", 1, transfer.session_scope),
      ],
      [],
    ),
    // The archive carries no token: `token` becomes a reference to no token.
    // A build from before staged references would try to log in with that
    // value, which Discord refuses, so unlike a webhook's key it lets no one
    // act through the bot and the bot keeps its enabled flag.
    redacted: [#("discord_bots", "token"), #("discord_bots", "token_ref")],
    // A source from before staged references exports its token, so the
    // import replaces it too, with a reference to no token that `activate`
    // marks as one.
    rewrites: [
      transfer.Rewrite("discord_bots", "token", fn(_, _) {
        Ok(<<credentials.unusable():utf8>>)
      }),
    ],
    bindings:,
    disarm: fn(db, binding) { disarm(gateway, db, binding) },
    refuse: fn(db, arrival) { refuse(gateway, db, arrival) },
    activate:,
  )
}

/// Marks each imported bot's token as the reference to no token the import
/// wrote, and names the bots to set up again here. This daemon names them,
/// so a move from a build that did not list them still shows them.
fn activate(
  context: transfer.Activation,
  connection: sqlight.Connection,
) -> Result(List(String), String) {
  use imported <- result.map(transfer_sql.mark_imported(
    db: connection,
    sessions: json.to_string(json.array(context.sessions, json.string)),
    unusable: credentials.unusable(),
  ))
  // The id tells apart bots of one name in different moved sessions, which
  // the move's report would otherwise merge.
  list.map(imported, fn(bot) {
    "Discord bot "
    <> bot.name
    <> " ("
    <> bot.id
    <> "): enter its token here to bring it online"
  })
}

/// The enabled bots of `sessions`, each with the channels it sees.
fn bindings(
  context: transfer.BindingsContext,
) -> Result(List(transfer.Binding), String) {
  use found <- result.try(discord.armed(context.storage, context.sessions))
  Ok(
    list.map(found, fn(found) {
      let #(bot, channels) = found
      let seen = case channels {
        [] -> "no channels"
        channels -> string.join(channels, ", ")
      }
      transfer.Binding(
        kind: transfer.discord,
        id: bot.id,
        session: bot.session,
        label: bot.name,
        // The move carries no token, so the bot stays offline on the
        // target until its token is entered there.
        detail: bot.name
          <> " · "
          <> seen
          <> " · re-enter its token on the target to bring it online",
        old_url: None,
        new_url: None,
        locate: None,
      )
    }),
  )
}

/// Turns the session's bot off here and stops it.
fn disarm(
  gateway: manager.Manager,
  db: storage.Storage,
  binding: transfer.Binding,
) -> Result(Nil, String) {
  retire(gateway, db, binding.session) |> result.replace(Nil)
}

/// A discord message a moved session refused turns its bot off here; named
/// the first time.
fn refuse(
  gateway: manager.Manager,
  db: storage.Storage,
  arrival: transfer.Arrival,
) -> Result(Option(String), String) {
  use <- bool.guard(when: arrival.kind != transfer.Discord, return: Ok(None))
  retire(gateway, db, arrival.session)
  |> result.map(option.map(_, fn(bot) { "A message to discord bot " <> bot }))
}

fn retire(
  gateway: manager.Manager,
  db: storage.Storage,
  session: String,
) -> Result(Option(String), String) {
  use retired <- result.try(discord.retire(db, session))
  case retired {
    Some(_) -> manager.reconcile(gateway)
    None -> Nil
  }
  Ok(retired)
}
