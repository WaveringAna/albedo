//// Google Vertex AI: Gemini models through Application Default Credentials.
//// A profile's `project` and `location` name the Vertex project and region,
//// falling back to `GOOGLE_VERTEX_PROJECT` and `GOOGLE_VERTEX_LOCATION`.
//// Credentials come from `GOOGLE_APPLICATION_CREDENTIALS` (or gcloud's
//// default path).

import albedo_env
import albedo_ext_vertex/auth
import albedo_ext_vertex/fast
import albedo_ext_vertex/wire
import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/profiles as configuration
import albedo_sdk/token_count
import gleam/bool
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

type Config {
  Config(project: Option(String), location: Option(String))
}

/// a request takes 500 MiB with its base64 and an inline part 256 MB, so 400
/// MiB of clips leave text and pictures their room.
/// https://docs.cloud.google.com/vertex-ai/generative-ai/docs/model-reference/inference
const clip_budget = 419_430_400

pub fn extension() -> extension.Extension {
  extension.Extension(
    "vertex",
    "Application Default Credentials for Gemini models on Google Vertex AI",
    ["models"],
    [
      extension.ModelProviderPlugin(
        extension.ModelProvider(
          ..extension.blank_provider("google-vertex"),
          resolve: Some(resolve),
          fast_mode: Some(fast_mode),
        ),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- bool.guard(context.provider != "vertex", None)
  Some({
    use config <- result.try(configuration.settings(
      context.home,
      context.profile,
      config_decoder(),
    ))
    use #(project, location) <- result.try(location_config(config))
    Ok(extension.Upstream(
      wire.endpoint(location),
      types.ChatCompletions,
      fn(request, on_event) {
        use <- bool.guard(
          context.fast && !fast.supports(request.model, location),
          Error(types.InvalidRequest(
            "Google Vertex Priority PayGo is not documented for this model and endpoint",
          )),
        )
        use token <- result.try(access_token())
        wire.stream_for_mode(
          token,
          project,
          location,
          request,
          context.fast,
          on_event,
        )
      },
      explain,
      fn() { None },
      fn(_) { [] },
      types.ImageLimits(
        types.max_image_edge,
        None,
        types.gemini_vision,
        types.gemini_clips,
        True,
        clip_budget,
        types.max_clip_bytes,
        types.full_fidelity,
      ),
      extension.NoCeiling,
      None,
      None,
      Some(fn(request) {
        use token <- result.try(access_token())
        use body <- result.try(wire.count_body(request))
        token_count.ask(
          wire.count_endpoint(token, project, location, request),
          body,
        )
      }),
      files: None,
      keeps_threads: False,
    ))
  })
}

/// An access token from the application default credentials.
fn access_token() -> Result(String, types.Error) {
  use creds <- result.try(
    auth.load(credentials_path())
    |> result.map_error(types.InvalidRequest),
  )
  auth.access_token(creds) |> result.map_error(types.InvalidRequest)
}

fn fast_mode(context: extension.ModelContext) -> extension.FastMode {
  case configuration.settings(context.home, context.profile, config_decoder()) {
    Ok(config) ->
      case location_config(config) {
        Ok(#(_, location)) -> fast.fast_mode(context.model, location)
        Error(reason) -> extension.FastUnknown(reason)
      }
    Error(reason) -> extension.FastUnknown(reason)
  }
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.InvalidRequest(message) -> Some(message)
    _ -> None
  }
}

fn config_decoder() -> decode.Decoder(Config) {
  use project <- decode.optional_field(
    "project",
    None,
    decode.optional(decode.string),
  )
  use location <- decode.optional_field(
    "location",
    None,
    decode.optional(decode.string),
  )
  decode.success(Config(project, location))
}

/// The profile's project and location, else the environment's.
fn location_config(config: Config) -> Result(#(String, String), String) {
  case
    setting(config.project, "GOOGLE_VERTEX_PROJECT"),
    setting(config.location, "GOOGLE_VERTEX_LOCATION")
  {
    "", _ ->
      Error("Vertex needs a project: run /login or set GOOGLE_VERTEX_PROJECT")
    _, "" ->
      Error("Vertex needs a location: run /login or set GOOGLE_VERTEX_LOCATION")
    project, location -> Ok(#(project, location))
  }
}

fn setting(saved: Option(String), variable: String) -> String {
  case option.map(saved, string.trim) {
    Some(value) if value != "" -> value
    _ -> albedo_env.get(variable)
  }
}

fn credentials_path() -> String {
  case albedo_env.get("GOOGLE_APPLICATION_CREDENTIALS") {
    "" ->
      albedo_env.get("HOME")
      <> "/.config/gcloud/application_default_credentials.json"
    path -> path
  }
}
