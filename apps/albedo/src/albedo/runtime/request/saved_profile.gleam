//// What the saved profiles say about a model: the extension that serves it,
//// the endpoint it is served at, and the efforts its own rules allow.

import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/profiles as configuration
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// `snapshot`, or every saved profile's settings read once without it.
pub fn every(
  home: String,
  snapshot: Option(Dict(String, decode.Dynamic)),
) -> Dict(String, decode.Dynamic) {
  case snapshot {
    Some(saved) -> saved
    None ->
      configuration.every_settings(home, decode.dynamic)
      |> result.unwrap(dict.new())
      |> dict.to_list
      |> list.filter_map(fn(pair) {
        pair.1 |> result.map(fn(settings) { #(pair.0, settings) })
      })
      |> dict.from_list
  }
}

/// The extension saved `settings` name, or the default one.
pub fn extension_name(settings: Result(decode.Dynamic, String)) -> String {
  settings
  |> result.map(saved_extension)
  |> result.unwrap(configuration.default_extension())
}

fn saved_extension(settings: decode.Dynamic) -> String {
  decode.run(
    settings,
    decode.optional_field(
      "extension",
      configuration.default_extension(),
      decode.string,
      decode.success,
    ),
  )
  |> result.unwrap(configuration.default_extension())
}

/// The base url saved `settings` name for their provider.
pub fn endpoint(settings: Result(decode.Dynamic, String)) -> Option(String) {
  settings
  |> result.map(saved_endpoint)
  |> result.unwrap("")
  |> extension.clean_endpoint
}

fn saved_endpoint(settings: decode.Dynamic) -> String {
  decode.run(settings, base_url()) |> result.unwrap("")
}

/// The base url the profile saved as `profile` names for its provider.
pub fn endpoint_of(home: String, profile: String) -> Option(String) {
  configuration.settings(home, profile, base_url())
  |> result.unwrap("")
  |> extension.clean_endpoint
}

fn base_url() -> decode.Decoder(String) {
  decode.optional_field("baseUrl", "", decode.string, decode.success)
}

/// The efforts the extension named `provider` allows `profile` for `model`;
/// None when it has no rule of its own.
pub fn efforts(
  installed: List(extension.Extension),
  profile: String,
  provider: String,
  settings: Result(decode.Dynamic, String),
  model: String,
) -> Option(List(types.Effort)) {
  installed
  |> extension.profile_model(provider)
  |> option.then(fn(rules) {
    case
      settings
      |> result.try(fn(settings) {
        configuration.decode_saved(profile, settings)
        |> result.map_error(configuration.explain)
      })
    {
      Ok(saved) -> rules.efforts(saved, model)
      Error(_) -> Some([])
    }
  })
}
