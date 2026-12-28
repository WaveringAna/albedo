//// OpenCode Go subscription provider over Chat Completions, Responses,
//// Anthropic Messages, and Gemini wire formats.

import albedo_clock
import albedo_ext_opencode_go/accounts
import albedo_ext_opencode_go/catalog
import albedo_ext_opencode_go/wire
import albedo_model as types
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/oauth
import albedo_sdk/rotation
import albedo_sdk/usage_feed
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const provider_name = "opencode-go"

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider_name,
    "OpenCode Go subscription provider via OpenCode Console OAuth or API key for Qwen, GLM, Kimi, DeepSeek, MiMo, MiniMax, Claude, GPT, Grok, and Gemini models; multiple keys rotate when one is rate-limited",
    ["models"],
    [
      extension.LoginPlugin(login()),
      extension.ModelsPlugin(catalog.catalog()),
      extension.ModelProviderPlugin(extension.chat_provider(
        provider_name,
        resolve,
      )),
      extension.QuotaPlugin(
        usage_feed.Source(
          ..usage_feed.accounts_source(provider_name, accounts.quota),
          profile: profile_quota,
        ),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// A key profile polls the first key it resolves to.
fn profile_quota(
  home: String,
  name: String,
  keys: KeyEnvironment,
) -> Result(usage_feed.Target, Nil) {
  use resolved <- result.try(
    key_accounts.resolve(key_accounts.Profile(home, provider_name, name, keys))
    |> result.replace_error(Nil),
  )
  use account <- result.try(list.first(resolved))
  usage_feed.key_target(provider_name, name, key_accounts.key(account))
}

fn login() -> oauth.Login {
  oauth.Login(
    provider_name,
    "OpenCode Go",
    "Qwen, GLM, Kimi, DeepSeek, MiMo, MiniMax",
    oauth.Model,
    provider_name,
    oauth.device(accounts.device_flow),
    fn(_) { Ok("") },
    fn(_, _, _) { Error("OpenCode Go uses device authorization") },
    account,
    None,
    None,
  )
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- rotation.require_provider(
    context,
    provider_name,
    "OpenCode Go",
    types.ChatCompletions,
  )
  let pool = pool(context.home, context.profile, context.session, context.keys)
  use client <- result.map(pool.current())
  let route = wire.route_on(client.client, context.model)
  // The route this request was prepared on. Rotation can move to a sibling
  // account on another endpoint, which may serve the model on another api;
  // re-encoding there would send a wire the media limits and cache marks above
  // do not describe, so that hop is refused rather than quietly switched.
  let pool =
    rotation.Pool(
      ..pool,
      stream: fn(
        connection: Connection,
        request: types.Request,
        on_event: fn(types.Event) -> types.Control,
      ) -> Result(types.Turn, types.Error) {
        case wire.route_on(connection.client, request.model) == route {
          True -> pool.stream(connection, request, on_event)
          False ->
            Error(types.InvalidRequest(
              "the next OpenCode Go account serves "
              <> request.model
              <> " on another route",
            ))
        }
      },
    )
  // `count` stays None: OpenCode Go publishes no token-count endpoint for its
  // Chat Completions, Responses or Messages routes.
  rotation.configured(
    client.client.connection.base_url,
    client.client.connection.protocol,
    pool,
    client,
    fn(_, error, summary) { explain_marked(error, summary) },
    fn(client) {
      rotation.key_label(accounts.access(credentials.value(client.account)))
    },
    rotation.Features(
      ..rotation.defaults(),
      images: types.ImageLimits(
        ..types.any_images,
        media: wire.media(route),
        frame_rate: wire.frame_rate(route),
        clip_budget: wire.clip_budget,
      ),
      // A model served on the Messages route caches only the prefixes a request
      // marks; the gateway's other routes cache on their own.
      cache_marks: wire.cache_marks(route, _),
    ),
  )
}

pub type Connection {
  Connection(account: credentials.Stored(accounts.Account), client: wire.Client)
}

/// The profile's pinned account, explicit rotation, or single plain credential.
pub fn pool(
  home: String,
  profile: String,
  session: String,
  keys: KeyEnvironment,
) -> rotation.Pool(Connection) {
  rotation.Pool(
    current: fn() { connect(home, profile, session, keys) },
    mark: fn(connection, limit) {
      limited(home, profile, keys, connection, limit) |> rotation.mark_limit
    },
    same: fn(a, b) {
      rotation.same_client(a.client.connection, b.client.connection)
    },
    stream: fn(connection, request, on_event) {
      let endpoint = connection.client.connection.base_url
      let route = wire.route_on(connection.client, request.model)
      catalog.catalog().lookup(request.model, Some(endpoint))
      |> extension.with_model_facts(
        "opencode-go",
        request.model,
        Some(endpoint),
      )
      |> extension.within_listed_efforts(request, _)
      |> wire.stream_on(route, connection.client, _, on_event)
    },
    reject: fn(connection) {
      let _expired = credentials.expire(connection.account)
      Nil
    },
    succeeded: fn(connection) { credentials.lift(connection.account, None) },
  )
}

fn connect(
  home: String,
  profile: String,
  session: String,
  keys: KeyEnvironment,
) -> Result(Connection, String) {
  use account <- result.try(accounts.select(home, profile, session, keys))
  let value = credentials.value(account)
  use base_url <- result.try(accounts.endpoint(home, profile, value))
  case base_url {
    "" -> Error("OpenCode Go base URL is invalid")
    _ -> {
      let session_id = case string.trim(session) {
        "" -> "opencode-go"
        id -> id
      }
      Ok(Connection(
        account,
        wire.client(
          base_url,
          accounts.access(value),
          session_id,
          accounts.org_id(value),
          catalog.saved_apis(home, base_url),
        ),
      ))
    }
  }
}

fn limited(
  home: String,
  profile: String,
  keys: KeyEnvironment,
  client: Connection,
  limit: types.RateLimit,
) -> Result(rotation.Limited, Nil) {
  accounts.limited(home, profile, keys, client.account, limit)
  |> result.replace_error(Nil)
}

fn explain_marked(
  error: types.Error,
  summary: Option(rotation.Limited),
) -> Option(String) {
  case summary {
    Some(limit) if limit.next != "" ->
      Some(rotation.next_turn_message(
        "OpenCode Go limit reached until " <> limit.until,
        limit.next,
      ))
    _ -> explain(error)
  }
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.Refused(types.CredentialRejected, ..) ->
      Some(
        "OpenCode Go rejected the credential; run /login to reconnect your OpenCode Go account or check OPENCODE_API_KEY",
      )
    types.Refused(types.AccountBlocked(types.NotEntitled), _, detail) ->
      Some(with_detail("OpenCode Go access refused", detail))
    types.Refused(types.RateLimited(_), _, detail) ->
      Some(with_detail("OpenCode Go request limit reached", detail))
    types.Refused(_, Some(status), detail) ->
      Some(with_detail(
        "OpenCode Go error (" <> int.to_string(status) <> ")",
        detail,
      ))
    _ -> None
  }
}

fn with_detail(prefix: String, detail: String) -> String {
  case string.trim(detail) {
    "" -> prefix
    detail -> prefix <> ": " <> detail
  }
}

/// Login uses the account policy while retaining incomplete legacy rows.
fn account(credential: Dynamic) -> oauth.Account {
  case decode.run(credential, decode.dict(decode.dynamic, decode.dynamic)) {
    Error(_) -> oauth.account("", "invalid OpenCode Go account", "", False)
    Ok(_) ->
      oauth.Account(
        ..oauth.account(
          id: accounts.login_identity(credential),
          label: accounts.login_label(credential),
          detail: oauth.limit_detail(credential, albedo_clock.system_ms()),
          selected: oauth.selected(credential),
        ),
        email: oauth.reported(credential, "email"),
      )
  }
}
