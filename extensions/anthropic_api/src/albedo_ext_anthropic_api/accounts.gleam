//// Read-only catalog discovery for custom Anthropic inference endpoints.

import albedo_ext_anthropic_api/wire
import albedo_http/buffered
import albedo_models_dev/endpoint_models
import albedo_openai/catalog
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/http
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/profiles as configuration
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri

pub fn listing(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> extension.Listing {
  let endpoint = catalog.root(endpoint)
  case official_endpoint(endpoint) {
    True -> extension.Unlisted
    False -> {
      let key = discovery_key(home, endpoint, keys)
      extension.Remote(
        endpoint <> "\u{0000}" <> credentials.fingerprint(key),
        fn() {
          use <- bool.guard(
            !wire.valid_endpoint(endpoint) || !configuration.valid_api_key(key),
            Error("Anthropic API endpoint or discovery key is invalid"),
          )
          models(home, endpoint, key)
        },
        [],
      )
    }
  }
}

fn official_endpoint(endpoint: String) -> Bool {
  uri.parse(endpoint)
  |> result.map(fn(parsed) {
    option.map(parsed.host, string.lowercase) == Some("api.anthropic.com")
  })
  |> result.unwrap(False)
}

/// Model metadata applies only to this provider's configured or saved endpoints.
pub fn owns_endpoint(home: String, endpoint: String) -> Bool {
  let endpoint = catalog.root(endpoint)
  use <- bool.guard(official_endpoint(endpoint), False)
  let configured = case configuration.every_settings(home, decode.dynamic) {
    Ok(profiles) ->
      profiles
      |> dict.values
      |> list.filter_map(fn(profile) { profile })
      |> list.any(matches(_, endpoint))
    Error(_) -> False
  }
  configured
  || list.any(credentials.keys(home, "anthropic-api"), fn(key) {
    case key.endpoint {
      Some(own) -> catalog.root(own) == endpoint
      None -> False
    }
  })
}

fn discovery_key(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> String {
  let profiles =
    credentials.profiles(home).entries
    |> list.filter(fn(profile) {
      profile.provider == "anthropic-api"
      && catalog.root(profile.endpoint) == endpoint
      && profile.key != ""
    })
    |> list.map(fn(profile) { profile.key })
  let saved =
    credentials.keys(home, "anthropic-api")
    |> list.filter(fn(key) {
      case key.endpoint {
        Some(own) -> catalog.root(own) == endpoint
        None -> False
      }
    })
    |> list.map(fn(key) { key.value })
  list.flatten([
    profiles,
    saved,
    key_accounts.environment_keys(home, "anthropic-api", endpoint, keys),
  ])
  |> list.first
  |> result.unwrap("")
}

fn matches(profile: Dynamic, endpoint: String) -> Bool {
  let decoder = {
    use provider <- decode.optional_field("extension", "openai", decode.string)
    use base_url <- decode.optional_field("baseUrl", "", decode.string)
    decode.success(
      provider == "anthropic-api" && catalog.root(base_url) == endpoint,
    )
  }
  decode.run(profile, decoder) |> result.unwrap(False)
}

fn models(
  home: String,
  endpoint: String,
  key: String,
) -> Result(List(String), String) {
  let headers = case key {
    "" -> []
    _ -> [#("authorization", "Bearer " <> key)]
  }
  use #(status, body) <- result.try(http.get_no_redirect(
    endpoint <> "/models",
    list.append(headers, [
      #("anthropic-version", "2023-06-01"),
      #("accept", "application/json"),
      #("user-agent", "albedo"),
    ]),
    buffered.Timeouts(45_000, 5000),
  ))
  case status {
    200 -> listed(home, endpoint, body)
    _ -> Error("endpoint returned HTTP " <> int.to_string(status))
  }
}

pub fn listed(
  home: String,
  endpoint: String,
  body: BitArray,
) -> Result(List(String), String) {
  // Gateways can list chat models under any name, even without modalities.
  let produces = dict.from_list(catalog.output_modalities(body))
  use ids <- result.map(
    catalog.ids(body, fn(id) {
      case dict.get(produces, id) {
        Ok(outputs) -> list.contains(outputs, "text")
        Error(_) -> True
      }
    }),
  )
  endpoint_models.save_facts(
    home,
    endpoint,
    catalog.input_modalities(body),
    catalog.efforts(body),
    catalog.limits(body),
  )
  ids
}
