//// Perplexity model-account selection and endpoint policy.

import albedo_env
import albedo_openai/catalog
import albedo_sdk/credentials
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/profiles as configuration
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

const default_endpoint = "https://api.perplexity.ai/v1"

const missing_key =
  "Perplexity is not authenticated; run /login and add a Perplexity API key"

pub fn select(
  home: String,
  profile: String,
  session: String,
  keys: KeyEnvironment,
) -> Result(key_accounts.Account, String) {
  let source = key_accounts.Profile(home, "perplexity", profile, keys)
  use selected <- result.try(key_accounts.select_with(
    source,
    session,
    key_accounts.Fallback(fn() {
      key_accounts.environment(source, "PERPLEXITY_API_KEY")
    }),
  ))
  case selected {
    Some(account) ->
      case key_accounts.key(account) {
        "" -> Error(missing_key)
        _ -> Ok(account)
      }
    None -> Error(missing_key)
  }
}

pub fn endpoint(
  home: String,
  profile: String,
  account: key_accounts.Account,
) -> Result(String, String) {
  use profile_endpoint <- result.map(configuration.settings(
    home,
    profile,
    profile_endpoint_decoder(),
  ))
  let account_endpoint = key_accounts.endpoint(account)
  let endpoint = case account_endpoint, profile_endpoint {
    "", "" -> environment_endpoint()
    "", endpoint -> endpoint
    endpoint, _ -> endpoint
  }
  case catalog.root(endpoint) {
    "" -> default_endpoint
    endpoint -> endpoint
  }
}

fn profile_endpoint_decoder() -> decode.Decoder(String) {
  use endpoint <- decode.optional_field("baseUrl", "", decode.string)
  decode.success(endpoint)
}

fn environment_endpoint() -> String {
  albedo_env.get("PERPLEXITY_BASE_URL") |> string.trim
}

pub fn base_url(endpoint: String) -> String {
  case catalog.root(endpoint) {
    "" -> default_endpoint
    value -> value
  }
}

pub fn discovery_key(home: String, endpoint: String) -> Result(String, String) {
  let config = credentials.profiles(home)
  let profiles =
    list.filter(config.entries, fn(profile) { profile.provider == "perplexity" })
  let profiles =
    list.append(
      list.filter(profiles, fn(profile) { profile.name == config.active }),
      list.filter(profiles, fn(profile) { profile.name != config.active }),
    )
  let inline =
    profiles
    |> list.filter(fn(profile) {
      let own = case profile.endpoint {
        "" -> environment_endpoint()
        value -> value
      }
      profile.key != "" && { endpoint == "" || base_url(own) == endpoint }
    })
    |> list.map(fn(profile) { profile.key })
  let saved = saved_keys(home, endpoint)
  list.flatten([
    inline,
    saved,
    [albedo_env.get("PERPLEXITY_API_KEY") |> string.trim],
  ])
  |> list.find(fn(key) { key != "" })
  |> result.replace_error(
    "Perplexity needs an API key: add one in /login, or set PERPLEXITY_API_KEY",
  )
}

fn saved_keys(home: String, endpoint: String) -> List(String) {
  credentials.keys(home, "perplexity")
  |> list.filter(fn(key) {
    key.kind == "key"
    && {
      endpoint == ""
      || case key.endpoint {
        None | Some("") -> True
        Some(own) -> catalog.root(own) == catalog.root(endpoint)
      }
    }
  })
  |> list.map(fn(key) { key.value })
}

pub fn serves(home: String, endpoint: String) -> Bool {
  let endpoint = catalog.root(endpoint)
  endpoint != ""
  && {
    endpoint == default_endpoint
    || endpoint == base_url(environment_endpoint())
    || list.any(credentials.profiles(home).entries, fn(profile) {
      profile.provider == "perplexity"
      && catalog.root(profile.endpoint) == endpoint
    })
  }
}
