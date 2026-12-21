//// Nexus account selection and catalog discovery. A nexus profile needs an
//// API key: explicit bindings, inline keys, and matching environment
//// variables take precedence.

import albedo_ext_nexus/cli
import albedo_openai/catalog
import albedo_sdk/credentials
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/profiles as configuration
import gleam/dynamic/decode
import gleam/list
import gleam/option
import gleam/result
import gleam/string

const missing_key = "No API key for this profile; add a key in /login"

pub fn select(
  profile: key_accounts.Profile,
  session: String,
) -> Result(key_accounts.Account, String) {
  let endpoint =
    profile_endpoint(profile.home, profile.name)
    |> result.unwrap(cli.endpoint)
  key_accounts.select_with(
    profile,
    session,
    key_accounts.Fallback(fn() { cli_fallback(profile, endpoint) }),
  )
  |> result.try(fn(selected) {
    case selected {
      option.Some(account) -> Ok(follow_cli(profile, endpoint, account))
      option.None -> Error(missing_key)
    }
  })
}

/// The CLI's key only serves the Fireworks endpoint, not another baseUrl.
fn cli_fallback(
  profile: key_accounts.Profile,
  endpoint: String,
) -> option.Option(key_accounts.Account) {
  case endpoint == catalog.root(cli.endpoint) {
    True -> cli.account(profile, endpoint)
    False -> option.None
  }
}

/// A profile bound to a key from the CLI follows the CLI's current key, so a
/// rotated key does not leave it on the revoked copy.
fn follow_cli(
  profile: key_accounts.Profile,
  endpoint: String,
  account: key_accounts.Account,
) -> key_accounts.Account {
  case key_accounts.source(account) {
    "cli" ->
      case cli_fallback(profile, endpoint) {
        option.Some(live) -> live
        option.None -> account
      }
    _ -> account
  }
}

pub fn profile_endpoint(
  home: String,
  profile: String,
) -> Result(String, String) {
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
    url -> Ok(catalog.root(url))
  }
}

pub fn discovery_key(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> String {
  let profiles =
    credentials.profiles(home).entries
    |> list.filter(fn(profile) {
      profile.provider == "nexus"
      && catalog.root(profile.endpoint) == endpoint
      && profile.key != ""
    })
    |> list.map(fn(profile) { profile.key })
  let saved =
    credentials.keys(home, "nexus")
    |> list.filter(fn(key) {
      case key.endpoint {
        option.Some(own) -> catalog.root(own) == endpoint
        _ -> False
      }
    })
    |> list.map(fn(key) { key.value })
  let cli_key = case endpoint == catalog.root(cli.endpoint) {
    True ->
      case cli.export_key() {
        Ok(key) -> [key]
        Error(_) -> []
      }
    False -> []
  }
  list.flatten([
    profiles,
    saved,
    key_accounts.environment_keys(home, "nexus", endpoint, keys),
    cli_key,
  ])
  |> list.first
  |> result.unwrap("")
}
