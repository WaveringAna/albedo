//// What an agent told a profile it offers: its models and, for each model
//// a conversation was set to, its thought levels. An agent reports both in
//// the `configOptions` of a conversation, so nothing is known of a profile
//// until one has opened. What was learned is kept by profile in
//// `<home>/acp/models/<profile>.json`, a file of its own so two sessions
//// that learn about different profiles never overwrite each other, and so
//// the model picker has the list after a restart.

import albedo/agent/acp_client/options
import albedo/agent/acp_client/wire.{type Choice, type ConfigOption, Choice}
import albedo_file
import albedo_model as types
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// What one profile's agent offers.
pub type Offers {
  Offers(
    /// The profile's command when this was learned. Another command is
    /// another agent, whose offers these are not.
    command: List(String),
    /// The agent's models, in its order: `value` is the id and `name` what
    /// the agent calls it.
    models: List(Choice),
    /// The thought levels the agent listed while a conversation was on a
    /// model, by model id. A model no conversation was set to has none.
    levels: Dict(String, List(String)),
  )
}

/// `known` with what `reported` says. The `model` option's choices replace
/// the models, and the thought level option's choices
/// (`options.thought_level`) are the levels of the model the conversation
/// is on, as efforts spell them. Options that name no models change nothing.
pub fn learned(known: Offers, reported: List(ConfigOption)) -> Offers {
  let named = options.named(reported, _)
  case named("model") {
    Error(Nil) | Ok(wire.ConfigOption(choices: [], ..)) -> known
    Ok(model) -> {
      let levels = case named(options.thought_level), model.current {
        Ok(level), on if on != "" ->
          dict.insert(known.levels, on, options.levels(level))
        _, _ -> known.levels
      }
      let offered = fn(id) {
        list.any(model.choices, fn(choice) { choice.value == id })
      }
      Offers(
        ..known,
        models: model.choices,
        levels: dict.filter(levels, fn(id, _) { offered(id) }),
      )
    }
  }
}

/// Of the efforts a profile `accepted`, the ones the agent listed as thought
/// levels while a conversation was on `model`. For a model no conversation
/// was on, the ones it listed for any model, and all of them when it listed
/// none at all. A level the agent names that is no effort of albedo's cannot
/// be chosen.
pub fn efforts(
  offers: Offers,
  model: String,
  accepted: List(types.Effort),
) -> List(types.Effort) {
  let among = fn(levels) {
    list.filter(accepted, fn(effort) {
      list.contains(levels, types.effort_name(effort))
    })
  }
  case dict.get(offers.levels, model), dict.values(offers.levels) {
    Ok(levels), _ -> among(levels)
    Error(Nil), [] -> accepted
    Error(Nil), seen -> among(list.flatten(seen))
  }
}

/// What the agent started by `command` told `profile` it offers. None before
/// a conversation has opened on the profile, and when what is kept was
/// learned from another command or cannot be read.
pub fn read(
  home: String,
  profile: String,
  command: List(String),
) -> Option(Offers) {
  let kept = {
    use bytes <- result.try(
      albedo_file.read_optional(path(home, profile))
      |> result.replace_error(Nil),
    )
    use bytes <- result.try(option.to_result(bytes, Nil))
    json.parse_bits(bytes, decoder(profile)) |> result.replace_error(Nil)
  }
  case kept {
    Ok(offers) if offers.command == command && offers.models != [] ->
      Some(offers)
    _ -> None
  }
}

/// Keeps what `options` add to what is known of `profile`, writing only
/// when that changed. A failed write is answered, and loses nothing a later
/// conversation does not report again.
pub fn record(
  home: String,
  profile: String,
  command: List(String),
  options: List(ConfigOption),
) -> Result(Nil, String) {
  let known =
    read(home, profile, command)
    |> option.unwrap(Offers(command, [], dict.new()))
  let next = learned(known, options)
  case next == known {
    True -> Ok(Nil)
    False ->
      albedo_file.replace(
        path(home, profile),
        bit_array.from_string(json.to_string(encode(profile, next))),
        sync: False,
        mode: None,
      )
      |> result.map_error(fn(failed) {
        "could not write "
        <> path(home, profile)
        <> ": "
        <> albedo_file.describe(failed.reason)
      })
  }
}

/// A profile name is letters, digits, dots, underscores and hyphens after a
/// letter or digit (`profiles`), so it is a file name as it stands.
fn path(home: String, profile: String) -> String {
  albedo_file.join(home, "acp/models/" <> profile <> ".json")
}

fn encode(profile: String, offers: Offers) -> json.Json {
  json.object([
    #("profile", json.string(profile)),
    #("command", json.array(offers.command, json.string)),
    #(
      "models",
      json.array(offers.models, fn(model) {
        json.object([
          #("id", json.string(model.value)),
          #("name", json.string(model.name)),
        ])
      }),
    ),
    #(
      "levels",
      json.dict(offers.levels, fn(id) { id }, json.array(_, json.string)),
    ),
  ])
}

/// Reads a file written for `profile`. A file system that folds case can
/// hand one profile the file of another, which is refused.
fn decoder(profile: String) -> decode.Decoder(Offers) {
  let model = {
    use id <- decode.field("id", decode.string)
    use name <- decode.optional_field("name", id, decode.string)
    decode.success(Choice(id, name))
  }
  use owner <- decode.field("profile", decode.string)
  use command <- decode.field("command", decode.list(decode.string))
  use models <- decode.field("models", decode.list(model))
  use levels <- decode.optional_field(
    "levels",
    dict.new(),
    decode.dict(decode.string, decode.list(decode.string)),
  )
  case owner == profile {
    True -> decode.success(Offers(command, models, levels))
    False -> decode.failure(Offers([], [], dict.new()), "offers of " <> profile)
  }
}
