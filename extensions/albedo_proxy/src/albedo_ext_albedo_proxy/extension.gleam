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
import albedo_sdk/network
import albedo_sdk/profiles
import albedo_sdk/rotation
import albedo_sdk/settings
import gleam/bool
import gleam/dict
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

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
      extension.AgentProxyPlugin(agent),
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
        fn() {
          endpoint_models.list_with_agents(
            home,
            base,
            key,
            wire.user_agent,
            Some(is_agent),
          )
        },
        [],
      )
    }
    _, _ -> extension.Unlisted
  }
}

fn is_agent(id: String) -> Bool {
  case agent(id) {
    Some(Ok(_)) -> True
    _ -> False
  }
}

fn agent(id: String) -> Option(Result(extension.ProxiedAgent, String)) {
  case id {
    "acp:" <> path -> Some(parse_agent(path))
    _ -> None
  }
}

fn parse_agent(path: String) -> Result(extension.ProxiedAgent, String) {
  let invalid = "expected acp:<flavor>/<profile>/<model>"
  use #(kind, rest) <- result.try(
    string.split_once(path, "/") |> result.replace_error(invalid),
  )
  use #(profile, model) <- result.try(
    string.split_once(rest, "/") |> result.replace_error(invalid),
  )
  use <- bool.guard(profile == "" || model == "", Error(invalid))
  use flavor <- result.map(case kind {
    "generic" -> Ok(profiles.GenericAgent)
    "antigravity" -> Ok(profiles.Antigravity)
    "omp" -> Ok(profiles.OhMyPi)
    _ -> Error(invalid)
  })
  extension.ProxiedAgent(profile, model, flavor, fn(home, session, local, keys) {
    use route <- result.try(network.resolve_model(
      local,
      network.Extension(provider),
    ))
    use account <- result.try(select(home, session, local, keys))
    use client <- result.map(client(account))
    extension.AgentProxy(
      "runtime/services/albedo_acp_proxy.py",
      dict.from_list([
        #("baseUrl", json.string(client.base_url)),
        #("route", network.encode(route)),
        #("key", json.string(client.api_key)),
      ]),
      profile,
    )
  })
}

fn select(
  home: String,
  session: String,
  name: String,
  keys: KeyEnvironment,
) -> Result(key_accounts.Account, String) {
  let profile = key_accounts.Profile(home, provider, name, keys)
  use selected <- result.try(key_accounts.select(profile, session))
  option.to_result(selected, missing_key)
}

fn client(
  account: key_accounts.Account,
) -> Result(albedo_openai.Client, String) {
  let client =
    albedo_openai.client(
      types.Responses,
      wire.base_url(key_accounts.endpoint(account)),
      key_accounts.key(account),
    )
  albedo_openai.validate_client(client)
  |> result.replace(client)
  |> result.replace_error("This albedo's address or key is invalid; run /login")
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- bool.guard(context.provider != provider, None)
  case agent(context.model) {
    Some(Error(why)) -> Some(Error(why))
    Some(Ok(agent)) -> Some(configured(context, Some(agent)))
    None -> Some(configured(context, None))
  }
}

fn configured(
  context: extension.ModelContext,
  remote: Option(extension.ProxiedAgent),
) -> Result(extension.Upstream, String) {
  let pool =
    key_accounts.pool(
      fn() {
        select(context.home, context.session, context.profile, context.keys)
      },
      client,
      fn(client, request, on_event) {
        use <- bool.guard(
          option.is_some(remote) || option.is_some(agent(request.model)),
          Error(types.Unsupported(agent_only)),
        )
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
  use connection <- result.map(pool.current())
  let features =
    rotation.Features(
      ..rotation.defaults(),
      images: case remote {
        Some(extension.ProxiedAgent(
          flavor: profiles.Antigravity,
          model: "gemini-" <> _,
          ..,
        )) ->
          types.ImageLimits(
            ..types.any_images,
            vision: types.gemini_vision,
            media: types.gemini_clips,
          )
        Some(_) -> types.any_images
        None ->
          types.ImageLimits(
            types.max_image_edge,
            None,
            types.default_vision,
            // the proxy accepts chat audio on every route
            types.chat_audio,
            False,
            types.request_clip_budget,
            types.max_clip_bytes,
            types.full_fidelity,
          )
      },
      keeps_threads: option.is_none(remote),
    )
  key_accounts.configured(pool, connection, explain, features)
}

const agent_only = "this model requires an ACP session"

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.Refused(types.CredentialRejected, ..) ->
      Some("That albedo rejected this key; update it in /login")
    types.Refused(types.RateLimited(_), _, detail) ->
      Some("Provider limit reached: " <> detail)
    _ -> None
  }
}
