import albedo_ext_nexus/cli
import albedo_openai/catalog
import albedo_sdk/credentials
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/model_lists
import albedo_sdk/profiles as configuration
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/string

const missing_key = "No API key for this profile; add a key in /login"

const user_agent = "albedo"

pub type Fetch =
  fn(String, String) -> Result(#(Int, BitArray), String)

pub fn select(
  profile: key_accounts.Profile,
  session: String,
) -> Result(key_accounts.Account, String) {
  use endpoint <- result.try(profile_endpoint(profile.home, profile.name))
  select_at(profile, session, endpoint)
}

pub fn select_at(
  profile: key_accounts.Profile,
  session: String,
  endpoint: String,
) -> Result(key_accounts.Account, String) {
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

fn cli_fallback(
  profile: key_accounts.Profile,
  endpoint: String,
) -> option.Option(key_accounts.Account) {
  case endpoint == catalog.root(cli.endpoint) {
    True -> cli.account(profile, endpoint)
    False -> option.None
  }
}

/// never replace a saved key with a different CLI user's key
fn follow_cli(
  profile: key_accounts.Profile,
  endpoint: String,
  account: key_accounts.Account,
) -> key_accounts.Account {
  let user = string.trim(key_accounts.text(account, "userName"))
  case key_accounts.source(account) == "cli" && user != "" {
    True ->
      case cli_fallback(profile, endpoint) {
        option.Some(live) ->
          case key_accounts.identity(live) == "cli:" <> user {
            True -> live
            False -> account
          }
        option.None -> account
      }
    False -> account
  }
}

pub fn profile_endpoint(
  home: String,
  profile: String,
) -> Result(String, String) {
  configuration.settings(
    home,
    profile,
    decode.optional_field("baseUrl", "", decode.string, decode.success),
  )
  |> result.map(endpoint)
}

pub fn endpoint(url: String) -> String {
  case string.trim(url) {
    "" -> catalog.root(cli.endpoint)
    url -> catalog.root(url)
  }
}

pub fn fetch(
  endpoint: String,
  key: String,
) -> Result(#(Int, BitArray), String) {
  model_lists.fetch(endpoint, key, user_agent, 45_000)
}

pub fn listed(
  fetch: Fetch,
  endpoint: String,
  key: String,
) -> Result(List(String), String) {
  use #(status, body) <- result.try(fetch(endpoint, key))
  case status {
    200 -> catalog.ids(body, fn(id) { id != "auto" })
    _ -> Error("endpoint returned HTTP " <> int.to_string(status))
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
  let official = endpoint == catalog.root(cli.endpoint)
  let held = case official {
    True -> option.from_result(cli.held())
    False -> option.None
  }
  let cli_key = case held {
    option.Some(held) -> [held.key]
    option.None -> []
  }
  let saved =
    credentials.keys(home, "nexus")
    |> list.filter(fn(key) {
      case key.endpoint {
        option.Some(own) -> catalog.root(own) == endpoint
        _ -> False
      }
    })
    |> list.map(fn(key) {
      case held {
        option.Some(held)
          if key.source == "cli"
          && key.user != ""
          && held.account.user == key.user
        -> held.key
        _ -> key.value
      }
    })
  list.flatten([
    profiles,
    saved,
    key_accounts.environment_keys(home, "nexus", endpoint, keys),
    cli_key,
  ])
  |> list.first
  |> result.unwrap("")
}
