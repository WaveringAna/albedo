//// Perplexity as a model provider and as a web search backend, on one API key.
////
//// Models are the Agent API's, over the Responses protocol every other
//// endpoint here speaks, so a session replays across providers the usual way.
//// The model list is the one the Agent API itself publishes, and models.dev
//// still answers what it knows about each id. Searches go to the Search API;
//// see `search.gleam`.

import albedo_ext_perplexity/accounts
import albedo_ext_perplexity/fast
import albedo_ext_perplexity/search
import albedo_ext_perplexity/wire
import albedo_model as types
import albedo_models_dev as models
import albedo_openai
import albedo_openai/catalog as model_catalog
import albedo_sdk/extension
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/model_lists
import albedo_sdk/rotation
import albedo_sdk/settings
import albedo_sdk/web_search
import gleam/bool
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const provider_name = "perplexity"

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider_name,
    "Perplexity Agent API models with an API key, and its Search API as a web search provider",
    ["models"],
    [
      extension.ModelsPlugin(extension.ModelCatalog(lookup, list_models, None)),
      extension.ModelProviderPlugin(
        extension.ModelProvider(
          ..extension.chat_provider(provider_name, resolve),
          fast_mode: Some(fast_mode),
        ),
      ),
      extension.SearchPlugin(web_search.Provider(
        provider_name,
        "Perplexity",
        search.search,
      )),
      extension.SettingsPlugin(settings.declaration(search.section())),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  rotation.require_provider(
    context,
    provider_name,
    "Perplexity",
    types.Responses,
    fn() {
      let pool =
        pool_mode(
          context.home,
          context.profile,
          context.session,
          context.fast,
          context.keys,
        )
      use client <- result.try(pool.current())
      // `count` stays None: Perplexity's API has no token-count endpoint.
      Ok(key_accounts.upstream(pool, client, explain))
    },
  )
}

/// Every id the Agent API lists is `trainer/model`, and models.dev describes it
/// under its trainer, so a Perplexity endpoint answers with the trainer's facts.
/// Its output ceiling matters: the Agent API refuses an `anthropic/*` request
/// without `max_output_tokens`.
fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use url <- option.then(at)
  use #(trainer, model) <- option.then(
    string.split_once(id, "/") |> option.from_result,
  )
  use found <- option.then(models.lookup_provider(trainer, model))
  use <- bool.guard(!accounts.serves(settings.home(), url), None)
  Some(
    extension.served_model(
      found,
      model: id,
      provider: provider_name,
      endpoint: url,
      environment: [],
    ),
  )
}

fn fast_mode(context: extension.ModelContext) -> extension.FastMode {
  let pool = pool(context.home, context.profile, context.session, context.keys)
  use _ <- key_accounts.fast_mode(
    pool,
    selection_error_prefix: "could not select a Perplexity API key account: ",
  )
  case fast.supports(context.model) {
    True -> extension.FastAvailable(mode: fast.mode, source: fast.source)
    False ->
      extension.FastUnavailable(
        "Perplexity priority tier is documented only for listed Agent API models",
      )
  }
}

/// The profile's pinned account, explicit rotation, or single plain key.
fn pool(
  home: String,
  profile: String,
  session: String,
  keys: KeyEnvironment,
) -> rotation.Pool(key_accounts.Connection) {
  pool_mode(home, profile, session, False, keys)
}

fn pool_mode(
  home: String,
  profile: String,
  session: String,
  fast_enabled: Bool,
  keys: KeyEnvironment,
) -> rotation.Pool(key_accounts.Connection) {
  key_accounts.pool(
    fn() { accounts.select(home, profile, session, keys) },
    fn(account) {
      use endpoint <- result.try(accounts.endpoint(home, profile, account))
      // An agent run searches before answering, so its first event can take longer.
      Ok(
        albedo_openai.Client(
          ..albedo_openai.client(
            types.Responses,
            endpoint,
            key_accounts.key(account),
          ),
          timeout_ms: 180_000,
        ),
      )
    },
    fn(client, request, on_event) {
      let request =
        lookup(request.model, Some(client.base_url))
        |> extension.with_model_facts(
          "perplexity",
          request.model,
          Some(client.base_url),
        )
        |> extension.within_listed_efforts(request, _)
      wire.stream_for_mode(client, request, fast_enabled, on_event)
    },
  )
}

pub fn explain(error: types.Error) -> Option(String) {
  case error {
    types.Refused(types.CredentialRejected, ..) ->
      Some(
        "Perplexity rejected the credential; run /login and save a Perplexity API key",
      )
    types.Refused(types.AccountBlocked(types.OutOfCredit), ..) ->
      Some("Perplexity says this account has no credit left; check its billing")
    types.Refused(types.RateLimited(_), _, detail) ->
      Some("Perplexity rate limited this request: " <> detail)
    types.Refused(types.ModelUnavailable, ..) ->
      Some("Perplexity does not serve this model; choose another in /model")
    types.Refused(_, Some(400), detail) ->
      Some("Perplexity refused this request: " <> string.trim(detail))
    types.Refused(_, Some(status), detail) ->
      Some(
        "Perplexity error ("
        <> int.to_string(status)
        <> "): "
        <> string.trim(detail),
      )
    _ -> None
  }
}

/// The ids the Agent API lists at the profile's endpoint, for `/login` and the
/// model picker. An endpoint that cannot be reached leaves the picker to a
/// model id typed by hand.
fn list_models(
  provider: String,
  endpoint: Option(String),
  _keys: KeyEnvironment,
) -> extension.Listing {
  case provider, endpoint {
    // Only the endpoint a profile names is asked: guessing at the Agent API's
    // own would reach the network for a profile that named nothing.
    "perplexity", Some(url) -> {
      let home = settings.home()
      case listing(home, url) {
        Ok(key) -> extension.Remote(key, fn() { models(home, url) }, [])
        Error(Nil) -> extension.Unlisted
      }
    }
    _, _ -> extension.Unlisted
  }
}

fn listing(home: String, endpoint: String) -> Result(String, Nil) {
  let endpoint = accounts.base_url(endpoint)
  use key <- result.map(
    accounts.discovery_key(home, endpoint) |> result.replace_error(Nil),
  )
  endpoint <> "\u{0000}" <> key
}

fn models(home: String, endpoint: String) -> Result(List(String), String) {
  let endpoint = accounts.base_url(endpoint)
  use key <- result.try(accounts.discovery_key(home, endpoint))
  use #(status, body) <- result.try(model_lists.fetch(
    endpoint,
    key,
    "albedo",
    10_000,
  ))
  case status {
    200 -> model_ids(body)
    401 -> Error("Perplexity refused the API key")
    _ -> Error("endpoint returned HTTP " <> int.to_string(status))
  }
}

pub fn model_ids(body: BitArray) -> Result(List(String), String) {
  use ids <- result.try(model_catalog.ids(body, fn(id) { id != "" }))
  case ids {
    [] -> Error("endpoint listed no models")
    ids -> Ok(ids)
  }
}
