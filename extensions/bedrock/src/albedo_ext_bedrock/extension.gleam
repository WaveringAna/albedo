//// Amazon Bedrock: Claude models through the bedrock-runtime or
//// bedrock-mantle Messages route. `baseUrl` picks the host explicitly
//// (needed for mantle, or a non-default partition); left unset, it
//// defaults to bedrock-runtime in `AWS_REGION`/`AWS_DEFAULT_REGION`/the
//// active `AWS_PROFILE`'s own region. Auth is a saved profile's `apiKey`,
//// else `AWS_BEARER_TOKEN_BEDROCK`, else
//// `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`/`AWS_SESSION_TOKEN`, else
//// `AWS_PROFILE`'s own `credential_process` or static keys. No sign-in
//// flow: create a profile with `"extension": "bedrock"` directly.

import albedo_clock
import albedo_env
import albedo_ext_bedrock/aws_profile
import albedo_ext_bedrock/converse_wire
import albedo_ext_bedrock/count
import albedo_ext_bedrock/fast
import albedo_ext_bedrock/profiles
import albedo_ext_bedrock/reasoning
import albedo_ext_bedrock/wire
import albedo_model as types
import albedo_models_dev as models
import albedo_sdk/extension
import albedo_sdk/profiles as configuration
import albedo_sdk/settings
import aws_sigv4
import gleam/bool
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

type Config {
  Config(base_url: String, api_key: String, api: String)
}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "bedrock",
    "AWS SigV4 or a Bedrock API key for Claude models on Amazon Bedrock (bedrock-runtime or bedrock-mantle)",
    ["models"],
    [
      extension.ModelsPlugin(extension.ModelCatalog(
        lookup,
        fn(_, _, _) { extension.Unlisted },
        None,
      )),
      extension.ModelProviderPlugin(
        extension.ModelProvider(
          ..extension.chat_provider("amazon-bedrock", resolve),
          fast_mode: Some(fast_mode),
        ),
      ),
      extension.ProfileModelPlugin(profile_model()),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// The efforts and replay rules of saved Bedrock profiles.
pub fn profile_model() -> extension.ProfileModel {
  extension.ProfileModel(efforts: profile_efforts, replay: replay)
}

/// Only a saved Converse profile has these verified wire controls.
/// `Some([])` deliberately suppresses generic guesses for unknown models.
/// Messages profiles keep the catalog's efforts.
fn profile_efforts(
  profile: configuration.Provider,
  model: String,
) -> Option(List(types.Effort)) {
  case profile.api {
    Some("converse") -> Some(reasoning.efforts(model))
    None | Some("messages") -> None
    Some(_) -> Some([])
  }
}

/// A Converse profile refuses a model switch when the projected history holds
/// native blocks that only their origin model can replay. Messages profiles
/// keep the Messages encoder's own policy.
fn replay(
  profile: configuration.Provider,
  model: String,
  inputs: List(types.Input),
) -> Result(Nil, String) {
  case profile.api {
    Some("converse") ->
      converse_wire.validate_replay(model, inputs)
      |> result.replace_error(
        "cannot switch model: history is incompatible with Bedrock Converse replay",
      )
    _ -> Ok(Nil)
  }
}

/// Facts for a model at a Bedrock endpoint, from models.dev's
/// `amazon-bedrock` namespace under the id its ARN names, so an inference
/// profile ARN gets its model's limits.
fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use url <- option.then(at)
  use _ <- option.then(wire.target(url) |> option.from_result)
  use model <- option.then(profiles.catalogued_id(settings.home(), id))
  use found <- option.map(models.lookup_provider("amazon-bedrock", model))
  extension.served_model(
    found,
    model: id,
    provider: "bedrock",
    endpoint: url,
    environment: found.environment,
  )
}

fn fast_mode(context: extension.ModelContext) -> extension.FastMode {
  case configuration.settings(context.home, context.profile, config_decoder()) {
    Error(reason) -> extension.FastUnknown(reason)
    Ok(config) if config.api != "converse" ->
      extension.FastUnavailable(
        "Bedrock fast mode is implemented only for Converse latency-optimized inference",
      )
    Ok(config) -> {
      case effective_base_url(config.base_url, aws_profile.region()) {
        Ok(base_url) -> fast.capability(base_url, context.model)
        Error(reason) -> extension.FastUnknown(reason)
      }
    }
  }
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- bool.guard(context.provider != "bedrock", None)
  Some({
    use config <- result.try(configuration.settings(
      context.home,
      context.profile,
      config_decoder(),
    ))
    use base_url <- result.try(effective_base_url(
      config.base_url,
      aws_profile.region(),
    ))
    use _ <- result.try(validate_api(config.api))
    // Resolved before the session's catalogue lookup, which needs its model.
    profiles.resolve(
      context.home,
      context.model,
      fn() { authenticate(config) },
      albedo_clock.system_seconds(),
    )
    use _ <- result.try(
      case config.api {
        "converse" -> converse_wire.target(base_url)
        _ -> wire.target(base_url)
      }
      |> result.map_error(fn(error) {
        case error {
          types.InvalidRequest(message) -> message
          _ -> "invalid Bedrock endpoint"
        }
      }),
    )
    Ok(extension.Upstream(
      base_url,
      types.ChatCompletions,
      fn(request, on_event) {
        stream_request(config, base_url, context.fast, request, on_event)
      },
      explain,
      fn() { None },
      fn(_) { [] },
      case config.api {
        "converse" ->
          types.ImageLimits(
            8000,
            Some(20),
            types.anthropic_vision,
            [],
            False,
            types.request_clip_budget,
            types.max_clip_bytes,
            types.full_fidelity,
          )
        _ -> types.ImageLimits(..types.anthropic_images, max_images: Some(100))
      },
      extension.NoCeiling,
      None,
      None,
      Some(fn(request) {
        use auth <- result.try(
          authenticate(config) |> result.map_error(types.InvalidRequest),
        )
        count.ask(
          auth,
          base_url,
          albedo_clock.system_seconds(),
          config.api,
          request,
        )
      }),
      files: None,
      keeps_threads: False,
    ))
  })
}

/// Saved profiles opt in explicitly; legacy profiles keep Messages.
pub fn validate_api(api: String) -> Result(Nil, String) {
  case api {
    "messages" | "converse" -> Ok(Nil)
    _ -> Error("Bedrock api must be messages or converse")
  }
}

fn stream_request(
  config: Config,
  base_url: String,
  fast: Bool,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  case config.api {
    "converse" ->
      converse_wire.stream_for_mode(
        fn() { authenticate(config) |> result.map_error(types.InvalidRequest) },
        base_url,
        albedo_clock.system_seconds(),
        request,
        fast,
        on_event,
      )
    _ -> {
      use <- bool.guard(
        fast,
        Error(types.InvalidRequest(
          "fast mode is not implemented for Bedrock Messages",
        )),
      )
      use auth <- result.try(
        authenticate(config) |> result.map_error(types.InvalidRequest),
      )
      wire.stream(
        auth,
        base_url,
        albedo_clock.system_seconds(),
        // Converse requests take `reasoning`'s verified levels instead.
        lookup(request.model, Some(base_url))
          |> extension.with_model_facts(
            "bedrock",
            request.model,
            Some(base_url),
          )
          |> extension.within_listed_efforts(request, _),
        on_event,
      )
    }
  }
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.InvalidRequest(message) -> Some(message)
    _ -> None
  }
}

/// `configured` as given, or — when blank — bedrock-runtime in `region`.
fn effective_base_url(
  configured: String,
  region: String,
) -> Result(String, String) {
  case string.trim(configured) {
    "" ->
      case region {
        "" ->
          Error(
            "Bedrock provider needs baseUrl or an AWS region (AWS_REGION, AWS_DEFAULT_REGION, or AWS_PROFILE's own region), e.g. https://bedrock-runtime.us-east-1.amazonaws.com",
          )
        region -> Ok("https://bedrock-runtime." <> region <> ".amazonaws.com")
      }
    base_url -> Ok(base_url)
  }
}

fn authenticate(config: Config) -> Result(wire.Auth, String) {
  case string.trim(config.api_key) {
    "" -> authenticate_from_env()
    key -> Ok(wire.Bearer(key))
  }
}

fn authenticate_from_env() -> Result(wire.Auth, String) {
  case albedo_env.get("AWS_BEARER_TOKEN_BEDROCK") {
    "" -> authenticate_sigv4()
    bearer -> Ok(wire.Bearer(bearer))
  }
}

fn authenticate_sigv4() -> Result(wire.Auth, String) {
  let access = albedo_env.get("AWS_ACCESS_KEY_ID")
  let secret = albedo_env.get("AWS_SECRET_ACCESS_KEY")
  use <- bool.lazy_guard(when: access != "" && secret != "", return: fn() {
    Ok(wire.SigV4(aws_sigv4.Credentials(access, secret, session_token())))
  })
  aws_profile.resolve()
  |> result.map(wire.SigV4)
  |> result.map_error(fn(reason) {
    "Bedrock credentials missing; set apiKey, AWS_BEARER_TOKEN_BEDROCK, AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY, or an AWS_PROFILE the daemon can resolve ("
    <> reason
    <> ")"
  })
}

fn session_token() -> Option(String) {
  case albedo_env.get("AWS_SESSION_TOKEN") {
    "" -> None
    value -> Some(value)
  }
}

fn config_decoder() -> decode.Decoder(Config) {
  use base_url <- decode.optional_field("baseUrl", "", decode.string)
  use api_key <- decode.optional_field("apiKey", "", decode.string)
  use api <- decode.optional_field("api", "messages", decode.string)
  decode.success(Config(base_url, api_key, api))
}
