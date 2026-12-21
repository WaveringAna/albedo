//// Nexus account selection and catalog discovery. A nexus profile needs an
//// API key: explicit bindings, inline keys, and matching environment
//// variables take precedence.

import albedo_openai/catalog
import albedo_sdk/credentials
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import gleam/list
import gleam/option
import gleam/result

const missing_key = "No API key for this profile; add a key in /login"

/// Select the session's account for a nexus profile.
pub fn select(
  profile: key_accounts.Profile,
  session: String,
) -> Result(key_accounts.Account, String) {
  key_accounts.select_with(profile, session, key_accounts.ProfileOnly)
  |> result.try(fn(selected) {
    case selected {
      option.Some(account) -> Ok(account)
      option.None -> Error(missing_key)
    }
  })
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
  list.flatten([
    profiles,
    saved,
    key_accounts.environment_keys(home, "nexus", endpoint, keys),
  ])
  |> list.first
  |> result.unwrap("")
}
