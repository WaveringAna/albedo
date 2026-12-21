//// Nexus: Fireworks router models as a provider. The endpoint's `/models`
//// list is both the picker's catalog and the authority for router tiers:
//// one base model served through `routers/<name>-ultrafast`, `spot-<name>`
//// and the rest of the family, chosen as a session tier.

import albedo_ext_nexus/accounts
import albedo_ext_nexus/tiers
import albedo_model as types
import albedo_model/cost
import albedo_model/refusal
import albedo_models_dev as models_dev
import albedo_openai
import albedo_openai/catalog as model_catalog
import albedo_openai/count
import albedo_openai/request as wire
import albedo_openai/request_coding
import albedo_openai/stream as reducer
import albedo_sdk/extension
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/model_lists
import albedo_sdk/network_context
import albedo_sdk/profiles as configuration
import albedo_sdk/settings
import albedo_sdk/token_count
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

const provider_name = "nexus"

const user_agent = "albedo"

const source = "the endpoint's /models list"

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider_name,
    "Fireworks router models as a provider, with their router tiers as selectable tiers",
    ["models"],
    [
      extension.ModelsPlugin(extension.ModelCatalog(lookup, list_models, None)),
      extension.ModelProviderPlugin(extension.ModelProvider(
        provider_name,
        resolve,
        None,
        Some(tiers_for),
      )),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// The ids the profile's own endpoint lists at `/models`.
fn list_models(
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> extension.Listing {
  case provider, endpoint {
    "nexus", Some(url) -> {
      let home = settings.home()
      let endpoint = model_catalog.root(string.trim(url))
      case endpoint {
        "" -> extension.Unlisted
        _ ->
          extension.Remote(
            listing_key(home, endpoint, keys),
            fn() { models(home, endpoint, keys) },
            [],
          )
      }
    }
    _, _ -> extension.Unlisted
  }
}

fn listing_key(home: String, endpoint: String, keys: KeyEnvironment) -> String {
  endpoint <> "\u{0000}" <> accounts.discovery_key(home, endpoint, keys)
}

fn fetch_models(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> Result(#(Int, BitArray), String) {
  let endpoint = model_catalog.root(endpoint)
  case endpoint {
    "" -> Error("no endpoint")
    _ ->
      model_lists.fetch(
        endpoint,
        accounts.discovery_key(home, endpoint, keys),
        user_agent,
        45_000,
      )
  }
}

fn models(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> Result(List(String), String) {
  use #(status, body) <- result.try(fetch_models(home, endpoint, keys))
  case status {
    200 -> model_catalog.ids(body, fn(id) { id != "auto" })
    _ -> Error("endpoint returned HTTP " <> int.to_string(status))
  }
}

fn lookup(
  model: String,
  endpoint: Option(String),
) -> Option(extension.ModelInfo) {
  Some(models_dev.complete_model(
    extension.ModelInfo(
      ..extension.blank_model(model, provider_name),
      source: source,
    ),
    endpoint,
  ))
}

/// The tiers the endpoint's list offers for the session's model.
fn tiers_for(context: extension.ModelContext) -> extension.Tiers {
  case profile_endpoint(context.home, context.profile) {
    Error(reason) -> extension.TiersUnknown(reason)
    Ok(endpoint) ->
      case listed_ids(context.home, endpoint, context.keys) {
        [] ->
          extension.TiersUnknown(
            "the endpoint's model list is not available yet",
          )
        ids -> tiers.offer(ids, context.model)
      }
  }
}

fn listed_ids(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> List(String) {
  let endpoint = model_catalog.root(endpoint)
  case endpoint {
    "" -> []
    _ ->
      model_lists.ids(
        provider_name,
        listing_key(home, endpoint, keys),
        network_context.carried(fn() { models(home, endpoint, keys) }),
        [],
      )
  }
}

fn profile_endpoint(home: String, profile: String) -> Result(String, String) {
  use url <- result.try(
    configuration.settings(
      home,
      profile,
      decode.optional_field("baseUrl", "", decode.string, decode.success),
    )
    |> result.map(string.trim),
  )
  case url {
    "" -> Error("the nexus profile has no baseUrl")
    _ -> Ok(model_catalog.root(url))
  }
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- bool.guard(context.provider != provider_name, None)
  Some({
    use _ <- result.try(profile_endpoint(context.home, context.profile))
    let session = case string.trim(context.session) {
      "" -> "albedo"
      id -> id
    }
    let account_profile =
      key_accounts.Profile(
        context.home,
        provider_name,
        context.profile,
        context.keys,
      )
    let pool =
      key_accounts.pool(
        fn() { accounts.select(account_profile, session) },
        fn(account) {
          let endpoint = key_accounts.endpoint(account)
          let key = key_accounts.key(account)
          use <- bool.guard(
            endpoint == ""
              || string.contains(key, "\r")
              || string.contains(key, "\n"),
            Error("Nexus provider configuration is invalid; run /login"),
          )
          Ok(albedo_openai.client(context.protocol, endpoint, key))
        },
        fn(client, request, on_event) {
          use request <- result.try(tier_request(
            context,
            client.base_url,
            request,
          ))
          let request =
            lookup(request.model, Some(client.base_url))
            |> option.lazy_or(fn() {
              models_dev.lookup(request.model, Some(client.base_url))
            })
            |> extension.within_listed_efforts(request, _)
          use exchange <- result.try(albedo_openai.encode_request(
            client,
            request,
            encoder(client),
          ))
          albedo_openai.exchange(
            albedo_openai.Exchange(
              ..exchange,
              headers: list.flatten([
                exchange.headers,
                identity_headers(context.session),
              ]),
            ),
            network_context.transport(),
            reducer.reducer_with(client.protocol, cost.gateway),
            on_event,
          )
        },
      )
    use connection <- result.map(pool.current())
    let upstream =
      key_accounts.upstream(pool, connection, explain(
        connection.client.api_key == "",
        _,
      ))
    extension.Upstream(..upstream, count: case connection.client.protocol {
      types.Responses ->
        Some(key_accounts.count(
          pool,
          token_count.responses_endpoint(_, refusal.openai),
          count.responses_body,
        ))
      types.ChatCompletions -> None
    })
  })
}

/// `request` sent as the tier's endpoint model id, when the session chose one.
fn tier_request(
  context: extension.ModelContext,
  base_url: String,
  request: types.Request,
) -> Result(types.Request, types.Error) {
  case context.tier {
    None -> Ok(request)
    Some(tier) -> {
      let ids = listed_ids(context.home, base_url, context.keys)
      case tiers.model_for(ids, request.model, tier) {
        Ok(model) -> Ok(types.Request(..request, model: model))
        Error(reason) -> Error(types.InvalidRequest(reason))
      }
    }
  }
}

fn fireworks(endpoint: String) -> Bool {
  endpoint == "https://api.fireworks.ai/inference/v1"
  || endpoint == "https://api.fireworks.ai/inference/v1/"
}

/// Fireworks accepts gzip but rejects the zstd bodies OpenAI accepts.
fn encoder(
  client: albedo_openai.Client,
) -> fn(types.Protocol, types.Request) -> Result(StringTree, types.Error) {
  case client.protocol, fireworks(client.base_url) {
    types.Responses, True -> fn(protocol, request) {
      wire.encode(protocol, request)
      |> result.map(request_coding.encode(request_coding.Gzip, _))
    }
    _, _ -> wire.encode
  }
}

/// What a model request says about its sender: albedo's user agent, and the
/// session in `session-id` when it is plain header text.
fn identity_headers(session: String) -> List(#(String, String)) {
  let plain =
    session != ""
    && string.to_utf_codepoints(session)
    |> list.all(is_plain_session_codepoint)
  case plain {
    True -> [#("user-agent", user_agent), #("session-id", session)]
    False -> [#("user-agent", user_agent)]
  }
}

fn is_plain_session_codepoint(codepoint: UtfCodepoint) -> Bool {
  let value = string.utf_codepoint_to_int(codepoint)
  is_ascii_alnum_code(value) || value == 45 || value == 46 || value == 95
}

fn is_ascii_alnum_code(value: Int) -> Bool {
  { value >= 48 && value <= 57 }
  || { value >= 65 && value <= 90 }
  || { value >= 97 && value <= 122 }
}

fn explain(keyless: Bool, error: types.Error) -> Option(String) {
  case error {
    types.Refused(types.CredentialRejected, ..) ->
      Some(case keyless {
        True -> "This endpoint requires an API key; add a key in /login"
        False -> "The provider rejected this API key; update it in /login"
      })
    types.Refused(types.RateLimited(_), _, detail) ->
      Some("Provider limit reached: " <> detail)
    _ -> None
  }
}
