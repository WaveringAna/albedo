//// The Discord page's API under /extensions/discord/, for the human: bots,
//// the channels each one sees, the people who may DM it or give it
//// instructions, and its DM requests.

import albedo_bytes/scalars
import albedo_ext_discord/gateway/manager
import albedo_ext_discord/generated/discord_api/bot as bot_wire
import albedo_ext_discord/ledger
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_wire/discord as wire
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

pub fn routes(gateway: manager.Manager) -> api.Routes(extension.Daemon) {
  api.Routes("discord", fn(daemon, req, route, matched) {
    case route {
      router.ListDiscordBots -> list_bots(gateway, daemon)
      router.CreateDiscordBot -> create_bot(gateway, daemon, matched)
      router.GetDiscordBot(id) -> bot_reply(gateway, daemon, id)
      router.PatchDiscordBot(id) -> patch_bot(gateway, daemon, id, req, matched)
      router.DeleteDiscordBot(id) -> delete_bot(gateway, daemon, id, req)
      router.ListDiscordGuilds(id) -> list_guilds(gateway, daemon, id)
      router.PutDiscordChannel(id, channel) ->
        put_channel(daemon, id, channel, matched)
      router.GetDiscordDms(id) -> get_dms(daemon, id)
      router.PutDiscordDm(id, user) ->
        allow_dm(gateway, daemon, id, user, matched)
      router.DeleteDiscordDm(id, user) -> disallow_dm(daemon, id, user)
      router.DeleteDiscordRequest(id, user) -> dismiss_request(daemon, id, user)
      _ -> Error(api.not_found())
    }
  })
}

fn failure(error: ledger.Error) -> api.Failure {
  case error {
    ledger.Invalid(detail) -> api.invalid(detail)
    ledger.NotFound -> api.Failure(404, "not_found", "discord bot not found")
    ledger.SessionNotFound -> api.Failure(404, "not_found", "session not found")
    ledger.Exists ->
      api.Failure(409, "bot_exists", "this session already has a discord bot")
    ledger.Conflict ->
      api.Failure(412, "precondition_failed", "the bot changed; reload it")
    ledger.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

fn offline(detail: String) -> api.Failure {
  api.Failure(503, "bot_offline", detail)
}

fn stored(outcome: Result(a, ledger.Error)) -> Result(a, api.Failure) {
  result.map_error(outcome, failure)
}

fn list_bots(
  gateway: manager.Manager,
  daemon: extension.Daemon,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use found <- result.try(
    stored(ledger.list_all_at(daemon.storage, daemon.home)),
  )
  let statuses = manager.statuses(gateway)
  let items =
    list.map(found, fn(item) {
      let live =
        dict.get(statuses, item.bot.id) |> result.unwrap(manager.unknown())
      wire_bot(item, live)
    })
  Ok(api.reply(200, wire.encode_discord_bot_page(wire.DiscordBotPage(items))))
}

fn create_bot(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use body <- result.try(api.matched_schema(
    matched,
    wire.discord_bot_create_decoder(),
  ))
  use <- bool.guard(
    string.trim(body.session_id) == "" || scalars.length(body.session_id) > 256,
    Error(api.invalid("invalid session id")),
  )
  use bot <- result.try(
    stored(ledger.create_at(
      daemon.storage,
      daemon.home,
      body.session_id,
      body.name,
      body.token,
      body.owner_id,
    )),
  )
  manager.reconcile(gateway)
  manager.changed(daemon.invalidate, bot.id)
  created_bot_reply(gateway, daemon, bot.id)
}

fn patch_bot(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_patch_discord_bot_headers,
  ))
  use revision <- result.try(observed_revision(daemon, id, headers.if_match))
  use body <- result.try(api.matched_schema(
    matched,
    wire.discord_bot_patch_decoder(),
  ))
  let patch = ledger.Patch(body.name, body.token, body.owner_id, body.enabled)
  use bot <- result.try(
    stored(ledger.patch_at(daemon.storage, daemon.home, id, revision, patch)),
  )
  manager.reconcile(gateway)
  manager.changed(daemon.invalidate, bot.id)
  bot_reply(gateway, daemon, id)
}

fn delete_bot(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_delete_discord_bot_headers,
  ))
  use revision <- result.try(observed_revision(daemon, id, headers.if_match))
  use _ <- result.try(
    stored(ledger.delete_at(daemon.storage, daemon.home, id, revision)),
  )
  manager.reconcile(gateway)
  manager.changed(daemon.invalidate, id)
  Ok(api.reply(200, wire.encode_discord_deletion(wire.DiscordDeletion(id))))
}

fn list_guilds(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  id: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use _ <- result.try(stored(ledger.find_at(daemon.storage, daemon.home, id)))
  use channels <- result.try(stored(ledger.channels(daemon.storage, id)))
  use answer <- result.try(
    manager.request(
      gateway,
      id,
      bot_wire.guilds_request_fields(bot_wire.GuildsRequest),
    )
    |> result.map_error(offline),
  )
  use guilds <- result.try(
    decode.run(answer, bot_wire.guilds_decoder())
    |> result.replace_error(offline("the bot process answered unexpectedly")),
  )
  Ok(api.reply(
    200,
    wire.encode_discord_guild_list(
      wire.DiscordGuildList(list.map(guilds, wire_guild(channels, _))),
    ),
  ))
}

fn put_channel(
  daemon: extension.Daemon,
  id: String,
  channel: String,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use body <- result.try(api.matched_schema(
    matched,
    wire.discord_channel_setting_decoder(),
  ))
  let row =
    ledger.Channel(
      channel_id: channel,
      guild_id: option.flatten(body.guild_id),
      guild_name: option.flatten(body.guild_name),
      channel_name: option.flatten(body.channel_name),
      delivery: wire.discord_delivery_to_string(body.delivery),
      mentions_only: option.unwrap(body.mentions_only, False),
    )
  use _ <- result.try(stored(ledger.set_channel(daemon.storage, id, row)))
  manager.changed(daemon.invalidate, id)
  Ok(api.reply(
    200,
    wire.encode_discord_channel_state(wire.DiscordChannelState(
      channel_id: channel,
      delivery: body.delivery,
      mentions_only: body.delivery != wire.DiscordDeliveryOff
        && row.mentions_only,
    )),
  ))
}

fn get_dms(
  daemon: extension.Daemon,
  id: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use bot <- result.try(stored(ledger.find_at(daemon.storage, daemon.home, id)))
  use people <- result.try(stored(ledger.people(daemon.storage, id)))
  use requests <- result.try(stored(ledger.requests(daemon.storage, id)))
  Ok(api.reply(
    200,
    wire.encode_discord_dms(wire.DiscordDMs(
      owner: wire.DiscordOwner(bot.owner_id, None),
      allowed: list.map(people, wire_person),
      requests: list.map(requests, fn(item) {
        wire.DiscordRequest(
          user_id: item.user_id,
          username: item.username,
          preview: item.preview,
          last_at: item.last_at,
          count: item.count,
        )
      }),
    )),
  ))
}

fn allow_dm(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  id: String,
  user: String,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use body <- result.try(api.matched_schema(
    matched,
    wire.discord_allow_decoder(),
  ))
  use _ <- result.try(stored(ledger.find_at(daemon.storage, daemon.home, id)))
  let name =
    option.lazy_or(option.flatten(body.name), fn() {
      resolve_name(gateway, id, user)
    })
  let access = ledger.Access(body.dm, body.instructions)
  use person <- result.try(
    stored(ledger.set_person(daemon.storage, id, user, name, access)),
  )
  manager.changed(daemon.invalidate, id)
  Ok(api.reply(200, wire.encode_discord_allowed(wire_person(person))))
}

fn disallow_dm(
  daemon: extension.Daemon,
  id: String,
  user: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use bot <- result.try(stored(ledger.find_at(daemon.storage, daemon.home, id)))
  use _ <- result.try(case user == bot.owner_id {
    True -> Error(api.invalid("the owner can always DM the bot"))
    False -> Ok(Nil)
  })
  use _ <- result.try(stored(ledger.remove_person(daemon.storage, id, user)))
  manager.changed(daemon.invalidate, id)
  Ok(api.reply(
    200,
    wire.encode_discord_user_deletion(wire.DiscordUserDeletion(user)),
  ))
}

fn dismiss_request(
  daemon: extension.Daemon,
  id: String,
  user: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use _ <- result.try(stored(ledger.dismiss(daemon.storage, id, user)))
  manager.changed(daemon.invalidate, id)
  Ok(api.reply(
    200,
    wire.encode_discord_user_deletion(wire.DiscordUserDeletion(user)),
  ))
}

/// The person's Discord display name, when the bot can ask for it.
fn resolve_name(
  gateway: manager.Manager,
  bot: String,
  user: String,
) -> Option(String) {
  manager.request(
    gateway,
    bot,
    bot_wire.user_request_fields(bot_wire.UserRequest(user)),
  )
  |> result.try(fn(answer) {
    decode.run(answer, bot_wire.user_names_decoder())
    |> result.replace_error("")
  })
  |> option.from_result
  |> option.then(fn(names) {
    option.or(option.flatten(names.global_name), option.flatten(names.username))
  })
}

/// The bot's ETag: its configuration revision, which every configuration
/// write advances, a token change included though the token is never shown.
/// Live gateway state and pending requests are not configuration and leave
/// it, so a reconnect never refuses an edit.
fn bot_etag(bot: ledger.Bot) -> String {
  api.revision_etag_key("discord_bot", bot.id, bot.revision)
}

fn observed_revision(
  daemon: extension.Daemon,
  id: String,
  etag: String,
) -> Result(Int, api.Failure) {
  use bot <- result.try(stored(ledger.find_at(daemon.storage, daemon.home, id)))
  case bot_etag(bot) == etag {
    True -> Ok(bot.revision)
    False -> Error(failure(ledger.Conflict))
  }
}

fn bot_reply(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  id: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use item <- result.try(
    stored(ledger.overview_at(daemon.storage, daemon.home, id)),
  )
  let live = manager.status(gateway, id)
  Ok(api.reply_with_etag(
    200,
    bot_etag(item.bot),
    wire.encode_discord_bot(wire_bot(item, live)),
  ))
}

fn created_bot_reply(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  id: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use item <- result.try(
    stored(ledger.overview_at(daemon.storage, daemon.home, id)),
  )
  let live = manager.status(gateway, id)
  Ok(api.created_with_etag(
    router.path(router.GetDiscordBot(id)),
    bot_etag(item.bot),
    wire.encode_discord_bot(wire_bot(item, live)),
  ))
}

pub fn invite_url(application: String) -> String {
  "https://discord.com/oauth2/authorize?client_id="
  <> application
  <> "&scope=bot&permissions=274878024768"
}

/// The bot user, live from the process or as READY last recorded it.
pub fn user(bot: ledger.Bot, status: manager.Status) -> Option(manager.User) {
  case status.user, bot.user_id {
    Some(user), _ -> Some(user)
    None, Some(id) -> Some(manager.User(id, option.unwrap(bot.username, "")))
    None, None -> None
  }
}

pub fn application(bot: ledger.Bot, status: manager.Status) -> Option(String) {
  option.or(status.application_id, bot.application_id)
}

fn wire_bot(item: ledger.Overview, status: manager.Status) -> wire.DiscordBot {
  let bot = item.bot
  let application = application(bot, status)
  wire.DiscordBot(
    etag: bot_etag(bot),
    id: bot.id,
    session_id: bot.session,
    name: bot.name,
    owner_id: bot.owner_id,
    enabled: bot.enabled,
    state: wire.discord_bot_state_from_string(status.state)
      |> result.unwrap(wire.DiscordBotStateFailed),
    detail: status.detail,
    user: option.map(user(bot, status), wire_user),
    application_id: application,
    invite_url: option.map(application, invite_url),
    channels: item.channels,
    allowed: item.allowed,
    requests: item.requests,
  )
}

fn wire_user(user: manager.User) -> wire.DiscordBotUser {
  wire.DiscordBotUser(user.id, user.username)
}

pub fn user_json(user: manager.User) -> json.Json {
  wire.encode_discord_bot_user(wire_user(user))
}

fn wire_person(person: ledger.Person) -> wire.DiscordAllowed {
  wire.DiscordAllowed(
    user_id: person.user_id,
    name: person.name,
    added_at: person.added_at,
    dm: person.dm,
    instructions: person.instructions,
  )
}

// The bot process supplies the channel listing. Delivery comes from the ledger.
fn wire_guild(
  rows: List(ledger.Channel),
  guild: bot_wire.Guild,
) -> wire.DiscordGuild {
  wire.DiscordGuild(
    guild.id,
    option.unwrap(guild.name, ""),
    list.map(option.unwrap(guild.channels, []), wire_channel(rows, _)),
  )
}

fn wire_channel(
  rows: List(ledger.Channel),
  channel: bot_wire.Channel,
) -> wire.DiscordChannel {
  let #(delivery, mentions_only) = case
    list.find(rows, fn(row) { row.channel_id == channel.id })
  {
    Ok(row) -> #(
      wire.discord_delivery_from_string(row.delivery)
        |> result.unwrap(wire.DiscordDeliveryOff),
      row.mentions_only,
    )
    Error(_) -> #(wire.DiscordDeliveryOff, False)
  }
  wire.DiscordChannel(
    id: channel.id,
    name: option.unwrap(channel.name, ""),
    type_: option.unwrap(channel.type_, 0),
    parent_id: option.flatten(channel.parent_id),
    position: option.unwrap(channel.position, 0),
    delivery:,
    mentions_only:,
  )
}
