//// Mistral's own API as a model provider, with an API key or the browser
//// sign-in Mistral Vibe uses, which mints one for a Le Chat Pro account.
////
//// Requests go to Chat Completions through the shared client under Mistral's
//// policy; `wire.gleam` reads thinking chunks and rewrites replayed history.
//// models.dev's `mistral` namespace answers what is known about each model,
//// its reasoning efforts included, and the picker lists the chat models the
//// API itself publishes.

import albedo_ext_mistral/accounts
import albedo_ext_mistral/generated/models as models_wire
import albedo_ext_mistral/generated/unreferenced as sub_wire
import albedo_ext_mistral/sign_in
import albedo_ext_mistral/wire
import albedo_model as types
import albedo_models_dev as models
import albedo_openai
import albedo_openai/count
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/model_lists
import albedo_sdk/oauth
import albedo_sdk/rotation
import albedo_sdk/settings
import albedo_sdk/token_count
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const provider_name = "mistral"

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider_name,
    "Mistral models through Mistral's own API, with an API key or a browser sign-in to a Mistral account",
    ["models"],
    [
      extension.LoginPlugin(login()),
      extension.ModelsPlugin(extension.ModelCatalog(lookup, list_models, None)),
      extension.ModelProviderPlugin(extension.chat_provider(
        provider_name,
        resolve,
      )),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn login() -> oauth.Login {
  oauth.Login(
    provider_name,
    "Mistral",
    "creates an API key for your Mistral account",
    oauth.Model,
    provider_name,
    oauth.Device(sign_in.device_start),
    fn(_) { Ok("") },
    fn(_, _, _) { Error("Mistral uses browser sign-in") },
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
    "Mistral",
    types.ChatCompletions,
  )
  let pool = pool(context.home, context.profile, context.session, context.keys)
  use client <- result.map(pool.current())
  // Mistral streams Chat Completions but counts on its Responses endpoint,
  // `/v1/responses/input_tokens`, which takes the history as Responses input.
  let features =
    rotation.Features(
      ..rotation.defaults(),
      count: Some(key_accounts.count(
        pool,
        token_count.responses_endpoint(_, wire.refusal),
        count.portable_responses_body,
      )),
    )
  key_accounts.configured(pool, client, explain, features)
}

/// The profile's own key, pinned account or rotation, else the saved or
/// environment key.
fn pool(
  home: String,
  profile: String,
  session: String,
  keys: KeyEnvironment,
) -> rotation.Pool(key_accounts.Connection) {
  let session = case string.trim(session) {
    "" -> "albedo"
    id -> id
  }
  key_accounts.pool(
    fn() { accounts.select(home, profile, session, keys) },
    fn(account) {
      use endpoint <- result.map(accounts.endpoint(home, profile, account))
      albedo_openai.client(
        types.ChatCompletions,
        endpoint,
        key_accounts.key(account),
      )
    },
    fn(client, request, on_event) {
      wire.stream(
        wire.Client(client, session),
        models.lookup_provider(provider_name, request.model)
          |> extension.with_model_facts(
            provider_name,
            request.model,
            Some(client.base_url),
          )
          |> extension.within_listed_efforts(request, _),
        on_event,
      )
    },
  )
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.Refused(types.CredentialRejected, ..) ->
      Some(
        "Mistral rejected the credential; run /login to sign in again or save a Mistral API key",
      )
    types.Refused(types.RateLimited(_), _, detail) ->
      Some("Mistral rate limited this request: " <> detail)
    types.Refused(types.ModelUnavailable, ..) -> unsupported_model()
    types.Refused(_, Some(400), detail) ->
      Some("Mistral refused this request: " <> detail)
    types.Refused(_, Some(status), detail) ->
      Some("Mistral error (" <> int.to_string(status) <> "): " <> detail)
    _ -> None
  }
}

fn unsupported_model() -> Option(String) {
  Some(
    "Mistral does not serve this model to this key; choose another in /model",
  )
}

/// Facts for a model at Mistral's endpoint, or at the endpoint a Mistral
/// profile names, from models.dev's `mistral` namespace. Elsewhere the same
/// id is another catalog's to describe.
fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use url <- option.then(at)
  // An id models.dev's `mistral` namespace lacks needs no endpoint check, so a
  // turn on another provider's model does not load the native module.
  use found <- option.then(models.lookup_provider(provider_name, id))
  use <- bool.guard(!accounts.serves(settings.home(), url), None)
  Some(
    extension.served_model(
      found,
      model: found.model,
      provider: provider_name,
      endpoint: url,
      environment: ["MISTRAL_API_KEY"],
    ),
  )
}

/// The chat models the API lists, or models.dev's list without the
/// embedding, OCR, moderation and audio models until the API answers.
fn list_models(
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> extension.Listing {
  use <- bool.guard(provider != "mistral", extension.Unlisted)
  let home = settings.home()
  let url = option.unwrap(endpoint, "")
  let fallback =
    models.list(provider_name, None)
    |> list.filter(fn(id) {
      !list.any(["embed", "ocr", "moderation", "voxtral"], fn(kind) {
        string.contains(id, kind)
      })
    })
  case listing(home, url, keys) {
    Ok(key) -> extension.Remote(key, fn() { models(home, url, keys) }, fallback)
    Error(Nil) -> extension.Local(fallback)
  }
}

/// How /login names a saved key: its label, else its masked key.
fn account(credential: Dynamic) -> oauth.Account {
  case credentials.text(credential, "apiKey") {
    "" -> oauth.account("", "invalid Mistral account", "", False)
    key -> {
      let id = rotation.key_label(key)
      let label = case credentials.text(credential, "label") {
        "" -> id
        label -> label
      }
      oauth.account(id, label, "", oauth.selected(credential))
    }
  }
}

fn listing(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> Result(String, Nil) {
  let endpoint = accounts.base_url(endpoint)
  use key <- result.map(
    accounts.discovery_key(home, endpoint, keys) |> result.replace_error(Nil),
  )
  endpoint <> "\u{0000}" <> key
}

fn fetch_models(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> Result(#(Int, BitArray), String) {
  let endpoint = accounts.base_url(endpoint)
  use key <- result.try(accounts.discovery_key(home, endpoint, keys))
  model_lists.fetch(endpoint, key, "albedo", 10_000)
}

fn models(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> Result(List(String), String) {
  use #(status, body) <- result.try(fetch_models(home, endpoint, keys))
  case status {
    200 -> chat_model_ids(body)
    401 -> Error("Mistral refused the API key")
    _ -> Error("endpoint returned HTTP " <> int.to_string(status))
  }
}

/// The ids that chat and call tools, sorted and deduplicated. Invalid JSON and
/// a body without a `data` list are both refused as the wrong shape.
pub fn chat_model_ids(body: BitArray) -> Result(List(String), String) {
  use response <- result.try(
    json.parse_bits(body, models_wire.model_list_response_decoder())
    |> result.replace_error("unexpected /models response shape"),
  )
  case
    list.filter_map(response.data, model_id)
    |> list.sort(string.compare)
    |> list.unique
  {
    [] -> Error("endpoint listed no chat models")
    ids -> Ok(ids)
  }
}

fn model_id(row: Dynamic) -> Result(String, Nil) {
  // Embedding, OCR, moderation and audio models cannot run a session.
  use card <- result.try(
    decode.run(row, sub_wire.model_card_decoder())
    |> result.replace_error(Nil),
  )
  use <- bool.guard(
    !card.capabilities.completion_chat || !card.capabilities.function_calling,
    Error(Nil),
  )
  Ok(card.id)
}
