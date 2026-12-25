//// ChatGPT Codex subscription provider layered on the OpenAI transport.

import albedo_clock
import albedo_ext_codex/accounts
import albedo_ext_codex/catalog
import albedo_ext_codex/imagegen
import albedo_ext_codex/imagegen_config
import albedo_ext_codex/search as codex_search
import albedo_ext_codex/wire
import albedo_model as types
import albedo_models_dev as models
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/oauth
import albedo_sdk/rotation
import albedo_sdk/settings
import albedo_sdk/usage_feed
import albedo_sdk/web_search
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const base_url = "https://chatgpt.com/backend-api"

const scope =
  "openid profile email offline_access api.connectors.read api.connectors.invoke"

pub type Access {
  Access(token: String, account_id: String)
}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "codex",
    "Codex models through ChatGPT Plus/Pro, across multiple accounts when one hits its limit",
    ["openai"],
    [
      extension.ModelProviderPlugin(
        extension.ModelProvider(
          ..extension.blank_provider("codex"),
          resolve: Some(resolve),
          fast_mode: Some(fast_mode),
        ),
      ),
      extension.CyberAccessPlugin(blue_mode),
      extension.CyberCatalogPlugin(blue_catalog),
      extension.LoginPlugin(login()),
      extension.ModelsPlugin(extension.ModelCatalog(lookup, list_models, None)),
      extension.SearchPlugin(web_search.Provider("codex", "ChatGPT", search)),
      extension.SettingsPlugin(settings.declaration(imagegen_config.section())),
      extension.ImagegenPlugin(
        imagegen.provider(fn(home, session, profile) {
          account(home, session, profile)
          |> result.map(fn(access) { #(access.token, access.account_id) })
        }),
      ),
      extension.QuotaPlugin(usage_feed.accounts_source(
        "openai-codex",
        accounts.quota,
      )),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// What the ChatGPT backend reports about a model a Codex session uses;
/// models.dev fills in what it leaves out, such as the output limit.
fn lookup(
  model: String,
  endpoint: Option(String),
) -> Option(extension.ModelInfo) {
  let at = option.unwrap(endpoint, base_url)
  use <- bool.guard(!string.starts_with(at, base_url), None)
  catalog.lookup(settings.home(), at, model)
  |> option.map(models.complete_model(_, Some(at)))
}

/// The models the ChatGPT backend offers the selected account. Each fetch also
/// rewrites the facts lookups read. While no account can be selected, the
/// last lists of the saved accounts stay; with no saved account, the picker
/// shows only the profile's own model.
fn list_models(
  provider: String,
  _endpoint: Option(String),
  _keys: KeyEnvironment,
) -> extension.Listing {
  use <- bool.guard(when: provider != "codex", return: extension.Unlisted)
  let home = settings.home()
  case account(home, "", "") {
    Ok(selected) ->
      extension.Remote(
        selected.account_id,
        fn() {
          catalog.reload(home, selected.token, selected.account_id)
          |> result.map(fn(_) { listed(home) })
        },
        listed(home),
      )
    Error(_) -> extension.Local(listed(home))
  }
}

/// The models the signed-in accounts list. An account that signed out leaves
/// its list in the cache, and offers none of it.
fn listed(home: String) -> List(String) {
  catalog.listed(home, accounts.signed_in(home))
}

/// `query` searched by the session's ChatGPT account, with the model the
/// `searchModel` setting names, else the account's first listed model.
fn search(query: web_search.Query) -> Result(web_search.Answer, String) {
  let home = settings.home()
  use access <- result.try(account(home, query.session, ""))
  use model <- result.try(search_model(home, access))
  // The Codex policy refuses a request without a session id.
  let session = case query.session {
    "" -> "web-search"
    session -> session
  }
  codex_search.run(client_for(access, session), model, query)
}

fn search_model(home: String, access: Access) -> Result(String, String) {
  use <- option.lazy_unwrap(imagegen_config.search_model() |> option.map(Ok))
  let _refreshed = catalog.refresh(home, access.token, access.account_id)
  listed(home)
  |> list.first
  |> result.replace_error("ChatGPT lists no models for this account")
}

fn first_profile(
  home: String,
  credential: Dynamic,
) -> Option(#(String, String)) {
  use account <- option.then(
    decode.run(credential, accounts.decoder()) |> option.from_result,
  )
  let id = accounts.account_id(account)
  let _refresh = catalog.refresh(home, account.access, id)
  catalog.listed(home, [id])
  |> list.first
  |> option.from_result
  |> option.map(fn(model) { #(model, "responses") })
}

/// The Codex CLI browser flow, with its endpoints and its 127.0.0.1:1455
/// redirect: the address the callback listener binds, so a browser that
/// resolves `localhost` to ::1 cannot miss it. OpenAI allowlists 1455 and
/// 1457 alone, the ports the Codex CLI uses.
fn login() -> oauth.Login {
  oauth.Login(
    "codex",
    "ChatGPT",
    "supports multiple accounts",
    oauth.ModelWithCatalog(first_profile),
    "openai-codex",
    oauth.Callback("127.0.0.1", 1455, "/auth/callback", [1457]),
    fn(grant) {
      oauth.authorize_url("https://auth.openai.com/oauth/authorize", [
        #("response_type", "code"),
        #("client_id", accounts.client_id),
        #("redirect_uri", grant.redirect),
        #("scope", scope),
        #("code_challenge", grant.challenge),
        #("code_challenge_method", "S256"),
        #("state", grant.state),
        #("id_token_add_organizations", "true"),
        #("codex_cli_simplified_flow", "true"),
        #("originator", "albedo"),
      ])
      |> Ok
    },
    fn(grant, code, _progress) {
      accounts.exchange(code, grant.verifier, grant.redirect)
      |> result.map(fn(value) {
        dict.from_list([
          #("type", dynamic.string("oauth")),
          #("access", dynamic.string(value.access)),
          #("refresh", dynamic.string(value.refresh)),
          #("expires", dynamic.int(option.unwrap(value.expires, 0))),
          #("accountId", dynamic.string(value.account_id)),
          ..list.filter_map(
            [#("accountUserId", value.user_id), #("email", value.email)],
            fn(field) {
              case field.1 {
                "" -> Error(Nil)
                text -> Ok(#(field.0, dynamic.string(text)))
              }
            },
          )
        ])
      })
    },
    login_account,
    None,
    None,
  )
}

fn fast_mode(context: extension.ModelContext) -> extension.FastMode {
  case account(context.home, context.session, context.profile) {
    Ok(access) ->
      catalog.fast_mode(
        context.home,
        access.token,
        access.account_id,
        context.model,
      )
    Error(reason) ->
      extension.FastUnknown(
        "could not select a ChatGPT account to verify fast mode: " <> reason,
      )
  }
}

fn blue_catalog(
  context: extension.ModelContext,
) -> Result(List(#(String, Option(Bool))), String) {
  use access <- result.try(account(
    context.home,
    context.session,
    context.profile,
  ))
  catalog.blue_statuses(context.home, access.token, access.account_id)
}

fn blue_mode(context: extension.ModelContext) -> Result(Bool, String) {
  use access <- result.try(account(
    context.home,
    context.session,
    context.profile,
  ))
  catalog.blue_model(
    context.home,
    access.token,
    access.account_id,
    context.model,
  )
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- rotation.require_provider(context, "codex", "Codex", types.Responses)
  use connection <- result.map(connect(
    context.home,
    context.session,
    context.profile,
  ))
  let access =
    Access(connection.client.connection.api_key, connection.client.account_id)
  // The list refreshes here, once per resolved session, and not in the rotation
  // pool: a pool reconnect is not a reason to reach the network again.
  catalog.refresh_later(context.home, access.token, access.account_id)
  // `count` stays None: the ChatGPT backend a Codex sign-in token reaches has
  // no count endpoint; `/responses/input_tokens` belongs to the OpenAI API,
  // which that token is not issued for.
  let upstream =
    rotation.upstream(
      base_url,
      types.Responses,
      profile_pool_with_fast(
        context.home,
        context.session,
        context.profile,
        context.fast,
        context.cyber_access,
        // The ChatGPT backend names no charge.
        fn(client, request, on_event) {
          catalog.lookup(context.home, base_url, request.model)
          |> extension.within_listed_efforts(request, _)
          |> wire.stream(client, _, on_event)
        },
      ),
      connection,
      fn(client, error, summary) {
        case error {
          types.Refused(types.RateLimited(_), ..) ->
            option.map(summary, limit_message)
          types.Refused(types.CredentialRejected, ..) ->
            Some("ChatGPT sign-in was revoked; run /login")
          _ -> profile_failure(context.home, context.profile, client, error)
        }
      },
      account_label,
      types.ImageLimits(
        types.max_image_edge,
        None,
        types.openai_vision,
        // `runtime.upstream` keeps these only for a model the backend lists
        // with audio input; the backend refuses audio to the others.
        types.responses_audio,
        False,
        types.request_clip_budget,
        types.max_clip_bytes,
        types.full_fidelity,
      ),
    )
  // The ChatGPT backend answers `Unsupported parameter: max_output_tokens`
  // and applies its own ceiling.
  extension.Upstream(..upstream, output: extension.ProviderCeiling)
}

pub type Connection {
  Connection(stored: credentials.Stored(accounts.Account), client: wire.Client)
}

fn account_label(connection: Connection) -> String {
  connection.client.account_id
}

fn connect(
  home: String,
  session: String,
  profile: String,
) -> Result(Connection, String) {
  use stored <- result.map(accounts.select(home, session, profile))
  let value = credentials.value(stored)
  Connection(
    stored,
    wire.client(base_url, value.access, accounts.account_id(value), session),
  )
}

fn client_for(access: Access, session: String) -> wire.Client {
  wire.client(base_url, access.token, access.account_id, session)
}

fn account(
  home: String,
  session: String,
  profile: String,
) -> Result(Access, String) {
  accounts.select(home, session, profile)
  |> result.map(fn(stored) {
    let value = credentials.value(stored)
    Access(value.access, accounts.account_id(value))
  })
}

/// The ChatGPT accounts in creds.json as a rotation pool. A usage limit is
/// lasting; a rate limit, including the edge's burst answer, is brief.
pub fn pool(
  home: String,
  session: String,
  fast: Bool,
  stream: fn(wire.Client, types.Request, fn(types.Event) -> types.Control) ->
    Result(types.Turn, types.Error),
) -> rotation.Pool(Connection) {
  profile_pool_with_fast(home, session, "", fast, None, stream)
}

/// The profile's pinned account, explicit rotation, or single plain account.
pub fn profile_pool(
  home: String,
  session: String,
  profile: String,
  stream: fn(wire.Client, types.Request, fn(types.Event) -> types.Control) ->
    Result(types.Turn, types.Error),
) -> rotation.Pool(Connection) {
  profile_pool_with_fast(home, session, profile, False, None, stream)
}

fn profile_pool_with_fast(
  home: String,
  session: String,
  profile: String,
  fast: Bool,
  cyber_access: Option(String),
  stream: fn(wire.Client, types.Request, fn(types.Event) -> types.Control) ->
    Result(types.Turn, types.Error),
) -> rotation.Pool(Connection) {
  rotation.Pool(
    current: fn() { connect(home, session, profile) },
    mark: fn(client, limit) {
      limited(home, profile, client, limit) |> rotation.mark_limit
    },
    same: fn(a, b) {
      rotation.same_client(a.client.connection, b.client.connection)
    },
    stream: fn(connection, request, on_event) {
      let client = connection.client
      request_for_mode(home, client, request, fast)
      |> result.try(fn(request) {
        request_for_cyber(home, client, request, cyber_access)
      })
      |> result.try(fn(request) { stream(client, request, on_event) })
    },
    reject: fn(client) {
      use <- bool.guard(when: !accounts.explicit(home, profile), return: Nil)
      let _revoked = accounts.revoke(client.stored)
      Nil
    },
    succeeded: fn(client) { credentials.lift(client.stored, None) },
  )
}

fn request_for_mode(
  home: String,
  client: wire.Client,
  request: types.Request,
  fast: Bool,
) -> Result(types.Request, types.Error) {
  use <- bool.lazy_guard(when: !fast, return: fn() {
    Ok(
      types.Request(
        ..request,
        options: types.Options(..request.options, service_tier: None),
      ),
    )
  })
  case
    catalog.fast_mode(
      home,
      client.connection.api_key,
      client.account_id,
      request.model,
    )
  {
    extension.FastAvailable(mode, _) ->
      Ok(
        types.Request(
          ..request,
          options: types.Options(..request.options, service_tier: Some(mode)),
        ),
      )
    extension.FastUnavailable(reason) | extension.FastUnknown(reason) ->
      Error(types.InvalidRequest(
        "cannot use fast mode with selected ChatGPT account: " <> reason,
      ))
  }
}

fn request_for_cyber(
  home: String,
  client: wire.Client,
  request: types.Request,
  intent: Option(String),
) -> Result(types.Request, types.Error) {
  request_for_cyber_with(home, client, request, intent, catalog.blue_model)
}

/// Per-attempt Blue gate; the verifier is injectable for offline rotation tests.
pub fn request_for_cyber_with(
  home: String,
  client: wire.Client,
  request: types.Request,
  intent: Option(String),
  verify: fn(String, String, String, String) -> Result(Bool, String),
) -> Result(types.Request, types.Error) {
  case intent {
    None ->
      Ok(
        types.Request(
          ..request,
          options: types.Options(..request.options, cyber_access: None),
        ),
      )
    Some("daybreak_blue") ->
      case
        verify(
          home,
          client.connection.api_key,
          client.account_id,
          request.model,
        )
      {
        Ok(eligible) ->
          case eligible {
            True ->
              Ok(
                types.Request(
                  ..request,
                  options: types.Options(
                    ..request.options,
                    cyber_access: Some("daybreak_blue"),
                  ),
                ),
              )
            False ->
              Error(types.InvalidRequest(
                "Daybreak Blue unavailable for attempted ChatGPT account/model",
              ))
          }
        Error(reason) ->
          Error(types.InvalidRequest(
            "cannot verify Daybreak Blue for attempted ChatGPT account: "
            <> reason,
          ))
      }
    _ -> Error(types.InvalidRequest("Daybreak Blue requires a Codex account"))
  }
}

/// Records the limit a 429 reports against this client's account.
fn limited(
  home: String,
  profile: String,
  client: Connection,
  limit: types.RateLimit,
) -> Result(rotation.Limited, Nil) {
  accounts.limited(home, profile, client.stored, limit)
  |> result.replace_error(Nil)
}

/// Explains a Codex failure that changes which account should be used.
///
/// A 401 means the ChatGPT sign-in was revoked or expired server-side;
/// refreshing cannot recover it. The account is marked as needing sign-in and
/// the message ends in "run /login", which clients treat as a prompt to sign
/// in again.
///
/// A limit 429 marks the account limited until its reset. By the time this
/// explains one, the rotation has already tried every sibling with room.
pub fn account_failure(
  home: String,
  client: Connection,
  error: types.Error,
) -> Option(String) {
  profile_failure(home, "", client, error)
}

/// Explains a failure using only accounts the profile can request.
pub fn profile_failure(
  home: String,
  profile: String,
  client: Connection,
  error: types.Error,
) -> Option(String) {
  case error {
    types.Refused(types.CredentialRejected, ..) -> {
      use <- bool.guard(
        !accounts.explicit(home, profile),
        Some("ChatGPT sign-in was revoked; run /login"),
      )
      let message = case accounts.revoke(client.stored) {
        Ok("") -> "ChatGPT sign-in was revoked and needs signing in again"
        Ok(email) ->
          "ChatGPT sign-in for "
          <> email
          <> " was revoked and needs signing in again"
        Error(reason) ->
          "ChatGPT sign-in was revoked but could not be marked ("
          <> reason
          <> ")"
      }
      Some(message <> "; run /login")
    }
    types.Refused(types.RateLimited(limit), ..) ->
      limited(home, profile, client, limit)
      |> option.from_result
      |> option.map(limit_message)
    _ -> None
  }
}

fn limit_message(limit: rotation.Limited) -> String {
  let account = case limit.account {
    "" -> "this ChatGPT account"
    account -> account
  }
  let kind = case limit.lasting {
    True -> "usage limit"
    False -> "rate limit"
  }
  rotation.limit_message(
    "ChatGPT " <> kind <> " reached for " <> account <> " until " <> limit.until,
    limit.next,
    "no other ChatGPT account has usage left. Add one with /login or wait for the reset",
  )
}

/// How /login lists a stored Codex account.
fn login_account(credential: Dynamic) -> oauth.Account {
  case
    decode.run(credential, decode.dict(decode.dynamic, decode.dynamic)),
    decode.run(credential, accounts.fields())
  {
    Ok(_), Ok(account) -> {
      let name = case accounts.email(account), accounts.account_id(account) {
        "", "" -> "chatgpt account"
        "", account_id -> account_id
        email, _ -> email
      }
      let label = case accounts.plan(account) {
        "" -> name
        plan -> name <> " · " <> plan
      }
      oauth.Account(
        ..oauth.account(
          id: accounts.identity(account),
          label:,
          detail: oauth.limit_detail(credential, albedo_clock.system_ms()),
          selected: oauth.selected(credential),
        ),
        email: case accounts.email(account) {
          "" -> None
          email -> Some(email)
        },
        plan: oauth.plan(accounts.plan(account)),
      )
    }
    _, _ -> oauth.account("", "invalid chatgpt account", "", False)
  }
}
