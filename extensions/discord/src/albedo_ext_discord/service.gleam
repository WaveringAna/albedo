//// The Discord page's API under /extensions/discord/, for the human: bots,
//// the channels each one sees, the people who may DM it or give it
//// instructions, and its DM requests.

import albedo_ext_discord/gateway/manager
import albedo_ext_discord/ledger
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/storage
import gleam/dict
import gleam/dynamic/decode
import gleam/http.{Delete, Get, Patch, Post, Put}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import mist

pub fn routes(
  gateway: manager.Manager,
  _daemon: extension.Daemon,
) -> List(api.Route(extension.Daemon)) {
  [
    api.Route(
      method: Get,
      path: [api.Lit("bots")],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.EmptyBody,
      handle: fn(daemon, _req, _matched) { list_bots(gateway, daemon) },
    ),
    api.Route(
      method: Post,
      path: [api.Lit("bots")],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.JsonBody,
      handle: fn(daemon, _req, matched) { create_bot(gateway, daemon, matched) },
    ),
    api.Route(
      method: Get,
      path: [api.Lit("bots"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.EmptyBody,
      handle: fn(daemon, _req, matched) { get_bot(gateway, daemon, matched) },
    ),
    api.Route(
      method: Patch,
      path: [api.Lit("bots"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.JsonBody,
      handle: fn(daemon, req, matched) {
        patch_bot(gateway, daemon, req, matched)
      },
    ),
    api.Route(
      method: Delete,
      path: [api.Lit("bots"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.EmptyBody,
      handle: fn(daemon, req, matched) {
        delete_bot(gateway, daemon, req, matched)
      },
    ),
  ]
  |> list.append(channel_routes(gateway))
}

fn channel_routes(
  gateway: manager.Manager,
) -> List(api.Route(extension.Daemon)) {
  [
    api.Route(
      method: Get,
      path: [api.Lit("bots"), api.Param, api.Lit("guilds")],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.EmptyBody,
      handle: fn(daemon, _req, matched) {
        list_guilds(gateway, daemon, matched)
      },
    ),
    api.Route(
      method: Put,
      path: [api.Lit("bots"), api.Param, api.Lit("channels"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.JsonBody,
      handle: fn(daemon, _req, matched) { put_channel(daemon, matched) },
    ),
    api.Route(
      method: Get,
      path: [api.Lit("bots"), api.Param, api.Lit("dms")],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.EmptyBody,
      handle: fn(daemon, _req, matched) { get_dms(daemon, matched) },
    ),
    api.Route(
      method: Put,
      path: [api.Lit("bots"), api.Param, api.Lit("dms"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.JsonBody,
      handle: fn(daemon, _req, matched) { allow_dm(gateway, daemon, matched) },
    ),
    api.Route(
      method: Delete,
      path: [api.Lit("bots"), api.Param, api.Lit("dms"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.EmptyBody,
      handle: fn(daemon, _req, matched) { disallow_dm(daemon, matched) },
    ),
    api.Route(
      method: Delete,
      path: [api.Lit("bots"), api.Param, api.Lit("requests"), api.Param],
      representation: api.JsonRepresentation,
      query: api.Query([]),
      body: api.EmptyBody,
      handle: fn(daemon, _req, matched) { dismiss_request(daemon, matched) },
    ),
  ]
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

fn single_param(matched: api.Matched) -> Result(String, api.Failure) {
  case matched.params {
    [id] -> Ok(id)
    _ -> Error(api.Failure(404, "not_found", "discord resource not found"))
  }
}

fn pair_params(matched: api.Matched) -> Result(#(String, String), api.Failure) {
  case matched.params {
    [first, second] -> Ok(#(first, second))
    _ -> Error(api.Failure(404, "not_found", "discord resource not found"))
  }
}

fn list_bots(
  gateway: manager.Manager,
  daemon: extension.Daemon,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use found <- result.try(
    stored(ledger.list_all_at(daemon.storage, daemon.home)),
  )
  let statuses = manager.statuses(gateway)
  Ok(api.reply(
    200,
    json.object([
      #(
        "items",
        json.array(found, fn(item) {
          bot_json(
            item,
            dict.get(statuses, item.bot.id)
              |> result.unwrap(manager.unknown()),
          )
        }),
      ),
    ]),
  ))
}

fn create_bot(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(session, name, token, owner) <- result.try(
    api.matched_body(matched, ["session_id", "name", "token", "owner_id"], {
      use session <- decode.field("session_id", api.bounded_string(256, True))
      use name <- decode.field("name", decode.string)
      use token <- decode.field("token", decode.string)
      use owner <- decode.field("owner_id", decode.string)
      decode.success(#(session, name, token, owner))
    }),
  )
  use bot <- result.try(
    stored(ledger.create_at(
      daemon.storage,
      daemon.home,
      session,
      name,
      token,
      owner,
    )),
  )
  manager.reconcile(gateway)
  manager.changed(daemon.invalidate, bot.id)
  created_bot_reply(gateway, daemon.storage, daemon.home, bot.id)
}

fn get_bot(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(single_param(matched))
  bot_reply(gateway, daemon.storage, daemon.home, id, 200)
}

fn patch_bot(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(single_param(matched))
  use observed <- result.try(api.if_match(req))
  use revision <- result.try(observed_revision(daemon, id, observed))
  use patch <- result.try(
    api.matched_body(matched, ["name", "token", "owner_id", "enabled"], {
      use name <- optional("name", decode.string)
      use token <- optional("token", decode.string)
      use owner <- optional("owner_id", decode.string)
      use enabled <- optional("enabled", decode.bool)
      decode.success(ledger.Patch(name, token, owner, enabled))
    }),
  )
  use bot <- result.try(
    stored(ledger.patch_at(daemon.storage, daemon.home, id, revision, patch)),
  )
  manager.reconcile(gateway)
  manager.changed(daemon.invalidate, bot.id)
  bot_reply(gateway, daemon.storage, daemon.home, id, 200)
}

fn delete_bot(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(single_param(matched))
  use observed <- result.try(api.if_match(req))
  use revision <- result.try(observed_revision(daemon, id, observed))
  use _ <- result.try(
    stored(ledger.delete_at(daemon.storage, daemon.home, id, revision)),
  )
  manager.reconcile(gateway)
  manager.changed(daemon.invalidate, id)
  Ok(api.reply(200, json.object([#("deleted", json.string(id))])))
}

fn list_guilds(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(single_param(matched))
  use _ <- result.try(stored(ledger.find_at(daemon.storage, daemon.home, id)))
  use channels <- result.try(stored(ledger.channels(daemon.storage, id)))
  use answer <- result.try(
    manager.request(gateway, id, [#("op", json.string("guilds"))])
    |> result.map_error(offline),
  )
  use guilds <- result.try(
    decode.run(answer, decode.list(guild_decoder()))
    |> result.replace_error(offline("the bot process answered unexpectedly")),
  )
  Ok(api.reply(
    200,
    json.object([
      #("guilds", json.array(guilds, guild_json(_, channels))),
    ]),
  ))
}

fn put_channel(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(id, channel) <- result.try(pair_params(matched))
  use row <- result.try(
    api.matched_body(
      matched,
      [
        "delivery",
        "mentions_only",
        "guild_id",
        "guild_name",
        "channel_name",
      ],
      {
        use delivery <- decode.field("delivery", decode.string)
        use mentions_only <- decode.optional_field(
          "mentions_only",
          False,
          decode.bool,
        )
        use guild <- nullable("guild_id")
        use guild_name <- nullable("guild_name")
        use channel_name <- nullable("channel_name")
        decode.success(ledger.Channel(
          channel,
          guild,
          guild_name,
          channel_name,
          delivery,
          mentions_only,
        ))
      },
    ),
  )
  use _ <- result.try(stored(ledger.set_channel(daemon.storage, id, row)))
  manager.changed(daemon.invalidate, id)
  Ok(api.reply(
    200,
    json.object([
      #("channel_id", json.string(channel)),
      #("delivery", json.string(row.delivery)),
      #("mentions_only", json.bool(row.delivery != "off" && row.mentions_only)),
    ]),
  ))
}

fn get_dms(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(single_param(matched))
  use bot <- result.try(stored(ledger.find_at(daemon.storage, daemon.home, id)))
  use people <- result.try(stored(ledger.people(daemon.storage, id)))
  use requests <- result.try(stored(ledger.requests(daemon.storage, id)))
  Ok(api.reply(
    200,
    json.object([
      #(
        "owner",
        json.object([
          #("user_id", json.string(bot.owner_id)),
          #("name", json.null()),
        ]),
      ),
      #("allowed", json.array(people, person_json)),
      #(
        "requests",
        json.array(requests, fn(item) {
          json.object([
            #("user_id", json.string(item.user_id)),
            #("username", json.string(item.username)),
            #("preview", json.string(item.preview)),
            #("last_at", json.int(item.last_at)),
            #("count", json.int(item.count)),
          ])
        }),
      ),
    ]),
  ))
}

fn allow_dm(
  gateway: manager.Manager,
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(id, user) <- result.try(pair_params(matched))
  use #(name, access) <- result.try(
    api.matched_body(matched, ["name", "dm", "instructions"], {
      use name <- nullable("name")
      use dm <- optional("dm", decode.bool)
      use instructions <- optional("instructions", decode.bool)
      decode.success(#(name, ledger.Access(dm:, instructions:)))
    }),
  )
  use _ <- result.try(stored(ledger.find_at(daemon.storage, daemon.home, id)))
  let name = case name {
    Some(_) -> name
    None -> resolve_name(gateway, id, user)
  }
  use person <- result.try(
    stored(ledger.set_person(daemon.storage, id, user, name, access)),
  )
  manager.changed(daemon.invalidate, id)
  Ok(api.reply(200, person_json(person)))
}

fn disallow_dm(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(id, user) <- result.try(pair_params(matched))
  use bot <- result.try(stored(ledger.find_at(daemon.storage, daemon.home, id)))
  use _ <- result.try(case user == bot.owner_id {
    True -> Error(api.invalid("the owner can always DM the bot"))
    False -> Ok(Nil)
  })
  use _ <- result.try(stored(ledger.remove_person(daemon.storage, id, user)))
  manager.changed(daemon.invalidate, id)
  Ok(api.reply(200, json.object([#("deleted", json.string(user))])))
}

fn dismiss_request(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(id, user) <- result.try(pair_params(matched))
  use _ <- result.try(stored(ledger.dismiss(daemon.storage, id, user)))
  manager.changed(daemon.invalidate, id)
  Ok(api.reply(200, json.object([#("deleted", json.string(user))])))
}

fn optional(
  name: String,
  decoder: decode.Decoder(a),
  next: fn(Option(a)) -> decode.Decoder(b),
) -> decode.Decoder(b) {
  decode.optional_field(name, None, decode.map(decoder, Some), next)
}

fn nullable(
  name: String,
  next: fn(Option(String)) -> decode.Decoder(b),
) -> decode.Decoder(b) {
  decode.optional_field(name, None, decode.optional(decode.string), next)
}

/// The person's Discord display name, when the bot can ask for it.
fn resolve_name(
  gateway: manager.Manager,
  bot: String,
  user: String,
) -> Option(String) {
  manager.request(gateway, bot, [
    #("op", json.string("user")),
    #("user_id", json.string(user)),
  ])
  |> result.try(fn(answer) {
    decode.run(answer, {
      use username <- decode.optional_field(
        "username",
        None,
        decode.optional(decode.string),
      )
      use global <- decode.optional_field(
        "global_name",
        None,
        decode.optional(decode.string),
      )
      decode.success(option.or(global, username))
    })
    |> result.replace_error("")
  })
  |> result.unwrap(None)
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
  db: storage.Storage,
  home: String,
  id: String,
  status: Int,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use item <- result.try(stored(ledger.overview_at(db, home, id)))
  let live = manager.status(gateway, id)
  Ok(api.reply_with_etag(status, bot_etag(item.bot), bot_json(item, live)))
}

fn created_bot_reply(
  gateway: manager.Manager,
  db: storage.Storage,
  home: String,
  id: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use item <- result.try(stored(ledger.overview_at(db, home, id)))
  let live = manager.status(gateway, id)
  Ok(api.created_with_etag(
    "/extensions/discord/bots/" <> id,
    bot_etag(item.bot),
    bot_json(item, live),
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

fn bot_json(item: ledger.Overview, status: manager.Status) -> json.Json {
  let bot = item.bot
  let application = application(bot, status)
  json.object([
    #("etag", json.string(bot_etag(bot))),
    #("id", json.string(bot.id)),
    #("session_id", json.string(bot.session)),
    #("name", json.string(bot.name)),
    #("owner_id", json.string(bot.owner_id)),
    #("enabled", json.bool(bot.enabled)),
    #("state", json.string(status.state)),
    #("detail", json.nullable(status.detail, json.string)),
    #("user", json.nullable(user(bot, status), user_json)),
    #("application_id", json.nullable(application, json.string)),
    #(
      "invite_url",
      json.nullable(option.map(application, invite_url), json.string),
    ),
    #("channels", json.int(item.channels)),
    #("allowed", json.int(item.allowed)),
    #("requests", json.int(item.requests)),
  ])
}

pub fn user_json(user: manager.User) -> json.Json {
  json.object([
    #("id", json.string(user.id)),
    #("username", json.string(user.username)),
  ])
}

fn person_json(person: ledger.Person) -> json.Json {
  json.object([
    #("user_id", json.string(person.user_id)),
    #("name", json.nullable(person.name, json.string)),
    #("added_at", json.int(person.added_at)),
    #("dm", json.bool(person.dm)),
    #("instructions", json.bool(person.instructions)),
  ])
}

type Listed {
  Listed(
    id: String,
    name: String,
    kind: Int,
    parent_id: Option(String),
    position: Int,
  )
}

type Guild {
  Guild(id: String, name: String, channels: List(Listed))
}

fn guild_decoder() -> decode.Decoder(Guild) {
  use id <- decode.field("id", decode.string)
  use name <- decode.optional_field("name", "", decode.string)
  use channels <- decode.optional_field(
    "channels",
    [],
    decode.list({
      use id <- decode.field("id", decode.string)
      use name <- decode.optional_field("name", "", decode.string)
      use kind <- decode.optional_field("type", 0, decode.int)
      use parent <- nullable("parent_id")
      use position <- decode.optional_field("position", 0, decode.int)
      decode.success(Listed(id, name, kind, parent, position))
    }),
  )
  decode.success(Guild(id, name, channels))
}

fn guild_json(guild: Guild, rows: List(ledger.Channel)) -> json.Json {
  json.object([
    #("id", json.string(guild.id)),
    #("name", json.string(guild.name)),
    #(
      "channels",
      json.array(guild.channels, fn(channel) {
        let row = list.find(rows, fn(row) { row.channel_id == channel.id })
        json.object([
          #("id", json.string(channel.id)),
          #("name", json.string(channel.name)),
          #("type", json.int(channel.kind)),
          #("parent_id", json.nullable(channel.parent_id, json.string)),
          #("position", json.int(channel.position)),
          #(
            "delivery",
            json.string(case row {
              Ok(row) -> row.delivery
              Error(_) -> "off"
            }),
          ),
          #(
            "mentions_only",
            json.bool(case row {
              Ok(row) -> row.mentions_only
              Error(_) -> False
            }),
          ),
        ])
      }),
    ),
  ])
}
