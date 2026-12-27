//// Claude over Anthropic Messages: a subscription through Claude Code OAuth,
//// or a Console API key set as the profile's `apiKey`.

import albedo_clock
import albedo_ext_claude/accounts
import albedo_ext_claude/catalog
import albedo_ext_claude/fast
import albedo_ext_claude/search as claude_search
import albedo_ext_claude/wire
import albedo_model as types
import albedo_models_dev as models
import albedo_sdk/anthropic_files
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/oauth
import albedo_sdk/profiles as configuration
import albedo_sdk/rotation
import albedo_sdk/settings
import albedo_sdk/token_count
import albedo_sdk/usage_feed
import albedo_sdk/web_search
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

const endpoint = "https://api.anthropic.com"

const scope =
  "org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload"

pub fn extension() -> extension.Extension {
  extension.Extension(
    "claude",
    "Claude Pro/Max via Claude Code OAuth, or a Console API key, over Anthropic Messages",
    ["models"],
    [
      extension.LoginPlugin(login()),
      extension.ModelsPlugin(extension.ModelCatalog(lookup, list_models, None)),
      extension.ModelProviderPlugin(
        extension.ModelProvider(
          ..extension.chat_provider("anthropic", resolve),
          fast_mode: Some(fast.check),
        ),
      ),
      extension.SearchPlugin(web_search.Provider("claude", "Claude", search)),
      extension.SettingsPlugin(settings.declaration(search_settings())),
      extension.QuotaPlugin(
        usage_feed.Source(
          ..usage_feed.accounts_source("anthropic", accounts.quota),
          heal: accounts.heal,
        ),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn search_settings() -> settings.Section(Option(String)) {
  web_search.model_settings("claude", "Claude")
}

fn login() -> oauth.Login {
  oauth.Login(
    "claude",
    "Claude",
    "Claude Pro or Max",
    oauth.Model,
    "anthropic",
    oauth.Callback("localhost", 53_692, "/callback", []),
    fn(grant) {
      oauth.authorize_url("https://claude.ai/oauth/authorize", [
        #("code", "true"),
        #("client_id", accounts.client_id),
        #("response_type", "code"),
        #("redirect_uri", grant.redirect),
        #("scope", scope),
        #("code_challenge", grant.challenge),
        #("code_challenge_method", "S256"),
        #("state", grant.state),
      ])
      |> Ok
    },
    fn(grant, code, _progress) {
      accounts.exchange(code, grant.state, grant.verifier, grant.redirect)
      |> result.map(fn(value) {
        // The account and organization UUIDs name the subscription across
        // sign-ins, so signing in again replaces it in place; without them
        // the token names it.
        let found = accounts.subscriber(value.access)
        let reported =
          [
            #("email", found.email),
            #("plan", found.plan),
            #("accountUuid", found.account),
            #("organizationUuid", found.organization),
            #("organizationName", found.organization_name),
          ]
          |> list.filter_map(fn(field) {
            case field.1 {
              Some(text) -> Ok(#(field.0, dynamic.string(text)))
              None -> Error(Nil)
            }
          })
        dict.from_list([
          #("type", dynamic.string("oauth")),
          #("access", dynamic.string(value.access)),
          #("refresh", dynamic.string(value.refresh)),
          #("expires", dynamic.int(option.unwrap(value.expires, 0))),
          #(
            "accountId",
            dynamic.string(option.unwrap(
              accounts.subscription_identity(found),
              accounts.identity(value),
            )),
          ),
          ..reported
        ])
      })
    },
    account,
    Some(
      oauth.Terms(
        "Claude - Pro or Max subscription",
        "Anthropic treats this sign-in as a terms violation",
        [
          "albedo signs in through Claude Code's OAuth client and sends its requests as Claude Code. Anthropic's terms keep Pro and Max subscriptions to Claude Code and Anthropic's own apps.",
          "No bans for this are documented. A Console API key is allowed and avoids the question.",
        ],
      ),
    ),
    None,
  )
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- rotation.require_provider(
    context,
    "claude",
    "Claude",
    types.ChatCompletions,
  )
  use auth <- result.try(authenticate(context, None))
  let upstream =
    rotation.upstream(
      endpoint,
      types.ChatCompletions,
      rotation.Pool(
        current: fn() { authenticate(context, Some(auth.auth)) },
        // `stream` records a sign-in's limit from the 429's headers. The
        // request then moves to another ready account of the profile: the
        // session would move there on its next turn anyway, its prompt cache
        // is lost either way, and moving now saves sending the message again.
        // A Claude 429 is never waited out.
        mark: fn(connection, _) {
          let room = case connection.stored {
            Some(stored) -> accounts.room(context.home, context.profile, stored)
            None -> False
          }
          Some(rotation.Marked(types.Lasting, room))
        },
        same: fn(a, b) { a.auth == b.auth },
        stream: fn(connection, request, on_event) {
          stream_connection(context, connection, request, on_event)
        },
        reject: fn(connection) { expire(connection) },
        succeeded: fn(connection) {
          case connection.stored {
            Some(stored) -> credentials.lift(stored, None)
            None -> Nil
          }
        },
      ),
      auth,
      fn(connection, error, _) {
        case error, connection.auth {
          types.Refused(types.CredentialRejected, ..), wire.Subscription(..) -> {
            Some(
              "Claude rejected this access token; send your message again to refresh it, or run /login",
            )
          }
          types.Refused(types.CredentialRejected, ..), wire.ApiKey(_) ->
            Some(
              "Anthropic rejected this API key; check the profile's key in /login",
            )
          _, _ -> None
        }
      },
      fn(connection) { wire.owner(connection.auth) },
      types.ImageLimits(
        ..types.anthropic_images,
        vision: types.VisionProfile(..types.anthropic_vision, uploaded: True),
      ),
    )
  Ok(
    extension.Upstream(
      ..upstream,
      cache_marks: wire.cache_marks(auth.auth, _),
      count: Some(count(context, auth.auth, _)),
      files: Some(held_files(context, auth.auth)),
    ),
  )
}

/// Anthropic's Files API through the profile's current credential, for the
/// proxy's clients to upload pictures once and name them after.
fn held_files(
  context: extension.ModelContext,
  auth: wire.Auth,
) -> extension.Files {
  let api = fn() {
    authenticate(context, Some(auth))
    |> result.map(fn(connection) { wire.files_api(connection.auth) })
    |> result.map_error(extension.FileFailure(None, _))
  }
  let failure = fn(failure: anthropic_files.Failure) {
    extension.FileFailure(failure.status, failure.detail)
  }
  extension.Files(
    upload: fn(name, mime, bytes) {
      use api <- result.try(api())
      anthropic_files.upload(api, name, mime, bytes)
      |> result.map_error(failure)
    },
    delete: fn(id) {
      use api <- result.try(api())
      anthropic_files.delete(api, id) |> result.map_error(failure)
    },
  )
}

fn validate_fast_mode(
  enabled: Bool,
  model: String,
  auth: wire.Auth,
) -> Result(Nil, types.Error) {
  use <- bool.guard(!enabled, Ok(Nil))
  case fast.for_model(model), auth {
    Some(_), wire.ApiKey(_) -> Ok(Nil)
    Some(_), _ ->
      Error(types.InvalidRequest(
        "Claude Fast mode is available only for Console API key profiles; Claude Code OAuth support is not documented",
      ))
    None, _ ->
      Error(types.InvalidRequest(
        "Claude Fast mode is not documented for this exact model id",
      ))
  }
}

fn stream_connection(
  context: extension.ModelContext,
  connection: Connection,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  let auth = connection.auth
  let owner = wire.owner(auth)
  use _ <- result.try(validate_fast_mode(context.fast, request.model, auth))
  anthropic_files.ensure(
    wire.store(context.home),
    wire.files_api(auth),
    owner,
    request,
  )
  let refused = process.new_subject()
  let outcome =
    wire.stream_for_mode(
      context.home,
      auth,
      extension.within_listed_efforts(request, lookup(request.model, None)),
      context.fast,
      fn(event) {
        case event {
          types.RefusalHeaders(429, headers) -> process.send(refused, headers)
          _ -> Nil
        }
        on_event(event)
      },
    )
  case outcome, connection.stored {
    Error(types.Refused(_, Some(429), _)), Some(stored) ->
      process.receive(refused, 0)
      |> result.unwrap([])
      |> accounts.limit_until(albedo_clock.system_ms())
      |> accounts.limit(stored, _)
    _, _ -> Nil
  }
  outcome
}

/// Anthropic's own count of a request, through the profile's current
/// credential and Claude's identity encoder.
fn count(
  context: extension.ModelContext,
  auth: wire.Auth,
  request: types.Request,
) -> Result(Int, types.Error) {
  use connection <- result.try(
    authenticate(context, Some(auth)) |> result.map_error(types.InvalidRequest),
  )
  use body <- result.try(wire.count_body(context.home, connection.auth, request))
  token_count.ask(wire.count_endpoint(connection.auth, request), body)
}

/// `query` searched by the session's Claude account, with the model the
/// `searchModel` setting names, else the newest listed model.
fn search(query: web_search.Query) -> Result(web_search.Answer, String) {
  let home = settings.home()
  // Signed out fails here, before listing models can reach the network.
  // Claude reads only its sign-in accounts, never a key account.
  use auth <- result.try(authenticate(
    extension.ModelContext(
      home,
      query.session,
      "",
      "claude",
      "",
      types.ChatCompletions,
      None,
      None,
      False,
      None,
      key_environment.empty(),
      query.storage,
    ),
    None,
  ))
  use model <- result.try(case web_search.configured_model(search_settings()) {
    Some(model) -> Ok(model)
    None ->
      extension.listed(
        "claude",
        list_models("anthropic", None, key_environment.empty()),
      )
      |> list.first
      |> result.replace_error("Anthropic lists no models for this account")
  })
  claude_search.run(home, auth.auth, model, query)
}

type Connection {
  Connection(
    auth: wire.Auth,
    stored: Option(credentials.Stored(accounts.Account)),
  )
}

fn expire(connection: Connection) -> Nil {
  case connection.stored {
    Some(stored) -> {
      let _expired = credentials.expire(stored)
      Nil
    }
    None -> Nil
  }
}

fn authenticate(
  context: extension.ModelContext,
  known: Option(wire.Auth),
) -> Result(Connection, String) {
  let api_key =
    decode.optional_field("apiKey", "", decode.string, decode.success)
  case configuration.settings(context.home, context.profile, api_key) {
    Ok(key) if key != "" -> Ok(Connection(wire.ApiKey(key), None))
    _ -> {
      use stored <- result.try(accounts.select(
        context.home,
        context.session,
        context.profile,
      ))
      let access = credentials.value(stored).access
      // The pool reselects in the stream process. Reuse the verified profile
      // only when that selection still uses the same access token.
      use auth <- result.map(case known {
        Some(wire.Subscription(access: previous, ..) as auth)
          if previous == access
        -> Ok(auth)
        _ ->
          accounts.profile(stored, context.session)
          |> result.map(fn(profile) {
            wire.Subscription(access, profile.0, profile.1, profile.2)
          })
      })
      Connection(auth, Some(stored))
    }
  }
}

/// Every model the Anthropic API lists for this account, newest first. Each
/// fetch also rewrites the facts lookups read; until one lands, the facts
/// file's list, else models.dev's.
fn list_models(
  provider: String,
  _endpoint: Option(String),
  _keys: KeyEnvironment,
) -> extension.Listing {
  case provider {
    "anthropic" -> {
      let home = settings.home()
      let ids = fn() { list.map(catalog.models(home), fn(model) { model.id }) }
      let fallback = case ids() {
        [] -> models.list("anthropic", None)
        listed -> listed
      }
      extension.Remote(
        "anthropic",
        fn() { catalog.reload(home) |> result.map(fn(_) { ids() }) },
        fallback,
      )
    }
    _ -> extension.Unlisted
  }
}

fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use <- bool.guard(
    case at {
      Some(url) -> url != endpoint
      None -> False
    },
    None,
  )
  let home = settings.home()
  case list.find(catalog.models(home), fn(model) { model.id == id }) {
    Ok(model) -> Some(listed_info(home, model))
    Error(_) -> unlisted_info(id)
  }
}

/// The API's own facts; models.dev fills in only a limit it leaves out. Its
/// efforts stand as listed, since none means the model takes no effort. The
/// default is Albedo's, high, rather than the provider's.
fn listed_info(home: String, model: catalog.Model) -> extension.ModelInfo {
  let info =
    extension.ModelInfo(
      ..extension.blank_model(model.id, "claude"),
      display_name: model.display_name,
      context_tokens: model.context,
      max_output_tokens: model.output,
      input_modalities: case model.images {
        True -> ["text", "image"]
        False -> ["text"]
      },
      endpoint: Some(endpoint),
      source: "Anthropic models API cached in " <> home,
    )
  extension.ModelInfo(
    ..models.complete_model(info, Some(endpoint)),
    environment: [],
    efforts: model.efforts,
  )
  |> extension.with_albedo_default
}

/// What models.dev knows of a model the API list does not name, such as an
/// alias a session picked before the list was fetched.
fn unlisted_info(id: String) -> Option(extension.ModelInfo) {
  use found <- option.map(models.lookup_provider("anthropic", id))
  extension.ModelInfo(
    ..extension.served_model(
      found,
      model: found.model,
      provider: "claude",
      endpoint: endpoint,
      environment: [],
    ),
    input_modalities: list.filter(found.input_modalities, fn(mode) {
      mode == "text" || mode == "image"
    }),
  )
  |> extension.with_albedo_default
}

/// Login shares the account identity rule with refresh and selection.
fn account(credential: Dynamic) -> oauth.Account {
  case decode.run(credential, decode.dict(decode.dynamic, decode.dynamic)) {
    Error(_) -> oauth.account("", "invalid Claude account", "", False)
    Ok(_) -> {
      // A stored id that is not text has no name /login can show.
      let id = accounts.login_identity(credential)
      oauth.Account(
        ..oauth.account(
          id,
          "Claude Pro/Max",
          credentials.text(credential, "organizationName"),
          oauth.selected(credential),
        ),
        email: oauth.reported(credential, "email"),
        plan: oauth.reported(credential, "plan"),
        workspace: oauth.reported(credential, "organizationName"),
      )
    }
  }
}
