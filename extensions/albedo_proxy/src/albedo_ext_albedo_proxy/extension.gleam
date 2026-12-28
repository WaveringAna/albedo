//// Another albedo as a model provider: its proxy's address and key, the
//// models it lists, and requests that send only what is new.

import albedo_ext_albedo_proxy/wire
import albedo_model as types
import albedo_models_dev as models
import albedo_models_dev/endpoint_models
import albedo_openai
import albedo_sdk/extension
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/rotation
import albedo_sdk/settings
import gleam/bool
import gleam/option.{type Option, None, Some}
import gleam/result

/// The provider's id: its profiles' `extension`, and the store of its keys.
const provider = "albedo-proxy"

const missing_key = "No key for this albedo; add one in /login"

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider,
    "Another albedo's models, through its proxy",
    ["models"],
    [
      extension.ModelsPlugin(extension.ModelCatalog(lookup, list_models, None)),
      extension.ModelProviderPlugin(extension.chat_provider(provider, resolve)),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn lookup(
  model: String,
  endpoint: Option(String),
) -> Option(extension.ModelInfo) {
  endpoint_models.lookup(provider, model, option.map(endpoint, wire.base_url))
}

fn list_models(
  asked: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> extension.Listing {
  case asked == provider, endpoint {
    True, Some(address) -> {
      let home = settings.home()
      let key = endpoint_models.discovery_key(home, provider, address, keys)
      let base = wire.base_url(address)
      extension.Remote(
        base <> "\u{0000}" <> key,
        fn() { endpoint_models.list(home, base, key, wire.user_agent) },
        [],
      )
    }
    _, _ -> extension.Unlisted
  }
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- bool.guard(context.provider != provider, None)
  let profile =
    key_accounts.Profile(context.home, provider, context.profile, context.keys)
  let pool =
    key_accounts.pool(
      fn() {
        use selected <- result.try(key_accounts.select(profile, context.session))
        option.to_result(selected, missing_key)
      },
      fn(account) {
        let client =
          albedo_openai.client(
            types.Responses,
            wire.base_url(key_accounts.endpoint(account)),
            key_accounts.key(account),
          )
        albedo_openai.validate_client(client)
        |> result.replace(client)
        |> result.replace_error(
          "This albedo's address or key is invalid; run /login",
        )
      },
      fn(client, request, on_event) {
        let request =
          lookup(request.model, Some(client.base_url))
          |> option.lazy_or(fn() {
            models.lookup(request.model, Some(client.base_url))
          })
          |> extension.with_model_facts(
            provider,
            request.model,
            Some(client.base_url),
          )
          |> extension.within_listed_efforts(request, _)
        wire.stream(client, context.session, request, on_event)
      },
    )
  Some({
    use connection <- result.map(pool.current())
    let features =
      rotation.Features(
        ..rotation.defaults(),
        images: types.ImageLimits(
          types.max_image_edge,
          None,
          types.default_vision,
          // The proxy takes the clips Chat Completions names on every route.
          types.chat_audio,
          False,
          types.request_clip_budget,
          types.max_clip_bytes,
          types.full_fidelity,
        ),
        keeps_threads: True,
      )
    key_accounts.configured(pool, connection, explain, features)
  })
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.Refused(types.CredentialRejected, ..) ->
      Some("That albedo rejected this key; update it in /login")
    types.Refused(types.RateLimited(_), _, detail) ->
      Some("Provider limit reached: " <> detail)
    _ -> None
  }
}
