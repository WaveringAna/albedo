//// API-key accounts for custom Anthropic Messages gateways.

import albedo_anthropic/request as messages
import albedo_ext_anthropic_api/accounts
import albedo_ext_anthropic_api/thinking
import albedo_ext_anthropic_api/wire
import albedo_model as types
import albedo_models_dev as models
import albedo_models_dev/endpoint_models
import albedo_openai
import albedo_openai/headers
import albedo_openai/request_coding
import albedo_sdk/anthropic_files as files
import albedo_sdk/extension
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/profiles as configuration
import albedo_sdk/rotation
import albedo_sdk/sessions
import albedo_sdk/settings
import albedo_sdk/storage
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn extension() -> extension.Extension {
  extension.Extension(
    "anthropic-api",
    "API-key authentication for custom Anthropic Messages gateways",
    ["models"],
    [
      extension.ModelsPlugin(extension.ModelCatalog(lookup, list_models, None)),
      extension.ModelProviderPlugin(
        extension.ModelProvider(
          ..extension.chat_provider("anthropic-api", resolve),
          fast_mode: Some(fn(_) { extension.FastUnavailable(fast_error) }),
        ),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn lookup(
  model: String,
  endpoint: Option(String),
) -> Option(extension.ModelInfo) {
  use url <- option.then(endpoint)
  let id = thinking.claude_id(model)
  use <- bool.guard(!wire.valid_endpoint(url), None)
  use <- bool.guard(!accounts.owns_endpoint(settings.home(), url), None)
  case string.starts_with(id, "claude-") {
    False -> endpoint_models.lookup("anthropic-api", model, Some(url))
    True -> claude(model, id, url)
  }
}

fn claude(
  model: String,
  id: String,
  url: String,
) -> Option(extension.ModelInfo) {
  let raw = models.lookup_provider("anthropic", id)
  case raw {
    Some(info) -> {
      let efforts = thinking.supported_efforts(model, info.efforts)
      Some(extension.ModelInfo(..info, model: model, efforts: efforts))
    }
    None -> {
      let efforts = thinking.supported_efforts(model, [])
      case efforts {
        [] -> None
        _ ->
          Some(
            extension.ModelInfo(
              ..extension.blank_model(model, "anthropic"),
              endpoint: Some(url),
              source: "Anthropic API thinking policy",
              efforts: efforts,
            ),
          )
      }
    }
  }
}

const fast_error = "Fast mode is not configured for the Anthropic API provider"

fn list_models(
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> extension.Listing {
  case provider {
    "anthropic-api" -> {
      let fallback = models.list("anthropic", endpoint)
      case endpoint {
        Some(url) ->
          case accounts.listing(settings.home(), url, keys) {
            extension.Remote(key, fetch, _) ->
              extension.Remote(key, fetch, fallback)
            _ -> extension.Local(fallback)
          }
        None -> extension.Local(fallback)
      }
    }
    _ -> extension.Unlisted
  }
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- rotation.require_provider(
    context,
    "anthropic-api",
    "Anthropic API",
    types.ChatCompletions,
  )
  use <- bool.guard(context.fast, Error(fast_error))
  use config <- result.try(configuration.settings(
    context.home,
    context.profile,
    config_decoder(),
  ))
  use <- bool.guard(
    config.images.edge < 1,
    Error("imageEdge in config.json must be a positive number of pixels"),
  )
  use header_templates <- result.try(
    headers.validate(config.headers, ["anthropic-version", "anthropic-beta"]),
  )
  use codings <- result.try(request_coding.parse(config.request_encodings))
  let store = case config.images.upload {
    True -> Some(files.Store(context.home, "anthropic-api"))
    False -> None
  }
  // Substituted per request so `{session_name}` follows a rename, as the
  // OpenAI-compatible extension's headers do.
  let session = context.session
  let profile_headers = fn() {
    expanded_headers(header_templates, context.storage, session)
  }
  let pool =
    pool(
      context.home,
      context.profile,
      session,
      context.keys,
      store,
      profile_headers,
      codings,
    )
  use connection <- result.map(pool.current())
  let features =
    rotation.Features(
      ..rotation.defaults(),
      images: types.ImageLimits(
        int.min(config.images.edge, types.anthropic_images.max_edge),
        types.anthropic_images.max_images,
        types.VisionProfile(
          ..types.anthropic_vision,
          uploaded: config.images.upload,
        ),
        [],
        False,
        types.request_clip_budget,
        types.max_clip_bytes,
        types.full_fidelity,
      ),
      cache_marks: messages.cache_marks(_, wire.cache_ttl_seconds),
      count: Some(key_accounts.count(
        pool,
        fn(client) { wire.count_endpoint(client, profile_headers()) },
        wire.count_body,
      )),
    )
  key_accounts.configured(pool, connection, explain, features)
}

fn pool(
  home: String,
  profile: String,
  session: String,
  keys: KeyEnvironment,
  store: Option(files.Store),
  profile_headers: fn() -> List(#(String, String)),
  codings: request_coding.Codings,
) -> rotation.Pool(key_accounts.Connection) {
  let account_profile =
    key_accounts.Profile(home, "anthropic-api", profile, keys)
  key_accounts.pool(
    fn() {
      use selected <- result.try(key_accounts.select_with(
        account_profile,
        session,
        key_accounts.ProfileOnly,
      ))
      case selected {
        Some(account) -> Ok(account)
        None -> Error("No API key for this profile. Add a key in /login")
      }
    },
    fn(account) {
      let endpoint = key_accounts.endpoint(account)
      let key = key_accounts.key(account)
      use <- bool.guard(
        !wire.valid_endpoint(endpoint) || !configuration.valid_api_key(key),
        Error("Anthropic API provider configuration is invalid. Run /login"),
      )
      Ok(albedo_openai.client(types.ChatCompletions, endpoint, key))
    },
    fn(client, request, on_event) {
      let coding = request_coding.lookup(codings, client.base_url)
      wire.stream(store, client, request, profile_headers(), coding, on_event)
    },
  )
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.Refused(types.CredentialRejected, ..) ->
      Some("The provider rejected this API key. Update it in /login")
    types.Refused(types.RateLimited(_), _, detail) ->
      Some("Provider limit reached: " <> detail)
    _ -> None
  }
}

/// A profile's settings: pictures, extra HTTP headers, and the body coding for
/// each base URL (`requestEncodings`).
pub type Config {
  Config(
    images: Images,
    headers: dict.Dict(String, String),
    request_encodings: dict.Dict(String, String),
  )
}

/// How a profile sends pictures: the longest edge it sends, and whether it
/// uploads each one once through the gateway's Files API (`uploadImages`)
/// and names it by file id after, as albedo's proxy and Anthropic's own API
/// accept.
pub type Images {
  Images(edge: Int, upload: Bool)
}

pub fn config_decoder() -> decode.Decoder(Config) {
  use edge <- decode.optional_field(
    "imageEdge",
    None,
    decode.optional(decode.int),
  )
  use upload <- decode.optional_field("uploadImages", False, decode.bool)
  use extra_headers <- decode.optional_field(
    "headers",
    None,
    decode.optional(decode.dict(decode.string, decode.string)),
  )
  use request_encodings <- decode.optional_field(
    "requestEncodings",
    None,
    decode.optional(decode.dict(decode.string, decode.string)),
  )
  decode.success(Config(
    images: Images(option.unwrap(edge, types.anthropic_images.max_edge), upload),
    headers: option.unwrap(extra_headers, dict.new()),
    request_encodings: option.unwrap(request_encodings, dict.new()),
  ))
}

fn expanded_headers(
  templates: List(headers.Header),
  db: storage.Storage,
  session: String,
) -> List(#(String, String)) {
  case templates {
    [] -> []
    _ -> headers.expand(templates, session, lookup_session_name(db, session))
  }
}

fn lookup_session_name(db: storage.Storage, session: String) -> String {
  case sessions.names(db, [session]) {
    Ok([names, ..]) ->
      headers.session_name(names.given, names.family, names.title)
    _ -> ""
  }
}
