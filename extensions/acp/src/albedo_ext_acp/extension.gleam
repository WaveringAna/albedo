//// External agents over the Agent Client Protocol, as a provider.
////
//// A saved profile that names this extension carries an `agent` object
//// (`profiles.Agent`): the command of a program that speaks ACP over its
//// stdio. The agent runs a whole turn, its model requests and tools
//// included, and signs in by itself, so this extension holds no credential
//// and sends no request. It tells core how to start a profile's agent
//// (`AgentPlugin`), lists the models the saved profiles name, and resolves
//// an upstream that refuses to stream, for callers that reach a session's
//// provider outside a turn.

import albedo_ext_acp/launch
import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/profiles
import albedo_sdk/settings
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const provider_name = "acp"

/// Why the upstream of an agent profile streams nothing.
const external_agent =
  "this profile runs turns through an external agent, which takes no model request from albedo"

/// The efforts a session on an agent profile may ask for. An agent takes one
/// as the value of its thought level option, by `types.effort_name`, and
/// `none` as that option's `off`. Each agent offers some of them: `agy` low
/// to xhigh, `omp` none, low, high and max, by model.
const thought_levels = [
  types.NoReasoning,
  types.Minimal,
  types.Low,
  types.Medium,
  types.High,
  types.XHigh,
  types.Max,
]

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider_name,
    "External coding agents over the Agent Client Protocol, started from the `agent` command of a saved profile",
    [],
    [
      extension.ModelsPlugin(extension.ModelCatalog(lookup, list_models, None)),
      extension.ModelProviderPlugin(extension.chat_provider(
        provider_name,
        resolve,
      )),
      extension.ProfileModelPlugin(
        extension.ProfileModel(
          efforts: fn(_, _) { Some(thought_levels) },
          replay: fn(_, _, _) { Ok(Nil) },
        ),
      ),
      extension.AgentPlugin(launch.from_profile),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// Answers for a model an agent profile names, at no endpoint: its efforts
/// are the thought levels, and its default effort and limits are unknown,
/// because they are the agent's.
fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use <- bool.guard(option.is_some(at), None)
  use saved <- option.then(option.from_result(saved_profiles(settings.home())))
  use <- bool.guard(!named(saved, id), None)
  Some(
    extension.ModelInfo(
      ..extension.blank_model(id, provider_name),
      source: "acp profile",
      efforts: thought_levels,
      input_modalities: case hears(id) {
        True -> ["text", "image", "audio", "video"]
        False -> []
      },
    ),
  )
}

/// Whether `model` is one of Gemini's, which read audio and video. An agent
/// says nothing about what its models read, so the id has to.
fn hears(model: String) -> Bool {
  string.starts_with(model, "gemini-")
}

/// What a session on `profile` with `model` may hold beside text. A Gemini
/// model that Antigravity runs sees pictures the way Gemini does and takes
/// Gemini's clip types. Any other agent takes pictures at albedo's own
/// bounds and no clip, since nobody has seen how it handles one.
pub fn limits(
  profile: Option(profiles.Provider),
  model: String,
) -> types.ImageLimits {
  let antigravity =
    option.then(profile, fn(profile) { profile.agent })
    |> option.map(fn(agent) { agent.flavor == profiles.Antigravity })
    |> option.unwrap(False)
  case antigravity && hears(model) {
    True ->
      types.ImageLimits(
        ..types.any_images,
        vision: types.gemini_vision,
        media: types.gemini_clips,
      )
    False -> types.any_images
  }
}

fn list_models(
  provider: String,
  _endpoint: Option(String),
  _keys: KeyEnvironment,
) -> extension.Listing {
  use <- bool.guard(provider != provider_name, extension.Unlisted)
  case saved_profiles(settings.home()) {
    Ok(saved) -> extension.Local(offered(saved))
    Error(_) -> extension.Unlisted
  }
}

/// Every usable saved profile that names this extension.
fn saved_profiles(home: String) -> Result(List(profiles.Provider), String) {
  use saved <- result.map(
    profiles.providers(home) |> result.map_error(profiles.explain),
  )
  list.filter(saved, fn(profile) { profile.extension == provider_name })
}

/// The model ids `saved` agent profiles list, in profile order with each id
/// once. The catalog lists by extension, not by profile, so every agent
/// profile shows the ids of all of them.
pub fn offered(saved: List(profiles.Provider)) -> List(String) {
  list.flat_map(saved, listed) |> list.unique
}

/// Whether one of `saved` agent profiles lists `id` or has it as its model.
pub fn named(saved: List(profiles.Provider), id: String) -> Bool {
  list.any(saved, fn(profile) {
    profile.model == id || list.contains(listed(profile), id)
  })
}

fn listed(profile: profiles.Provider) -> List(String) {
  option.map(profile.agent, fn(agent) { agent.models }) |> option.unwrap([])
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- bool.guard(context.provider != provider_name, None)
  Some({
    use saved <- result.map(saved_profiles(context.home))
    extension.Upstream(
      endpoint: "",
      protocol: context.protocol,
      stream: fn(_, _) { Error(types.Unsupported(external_agent)) },
      explain: fn(error) {
        case error {
          types.Unsupported(_) -> Some(external_agent)
          _ -> None
        }
      },
      account: fn() { None },
      cache_marks: fn(_) { [] },
      images: limits(
        list.find(saved, fn(profile) { profile.name == context.profile })
          |> option.from_result,
        context.model,
      ),
      // The agent applies its own output limit.
      output: extension.ProviderCeiling,
      resolved_effort: None,
      model_info: None,
      count: None,
      files: None,
      keeps_threads: False,
    )
  })
}
