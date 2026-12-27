//// models.dev catalog: model limits, modalities, and provider endpoints.
//// The catalog is cached on disk and read locally; it is never invented.

import albedo_model as types
import albedo_models_dev/catalog.{type LookupError, MissingModel, Unavailable}
import albedo_models_dev/catalog_cache
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/network
import albedo_sdk/network_context
import albedo_sdk/settings
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const catalog_file = "models.json"

pub opaque type Config {
  Config(url: String, refresh_hours: Int)
}

fn url() -> settings.Setting(String) {
  settings.text(
    "url",
    "catalog URL",
    "Where the models.dev catalog is fetched from.",
    "https://models.dev/api.json",
  )
}

fn refresh_hours() -> settings.Setting(Int) {
  settings.whole(
    "refreshHours",
    "refresh",
    "Hours a cached catalog is used before it is fetched again in the background. 0 fetches only on /reload.",
    24,
    0,
    8760,
  )
}

pub fn config_section() -> settings.Section(Config) {
  settings.section(
    "models",
    "model catalog (models.dev)",
    settings.ModelsAndCaching,
    [settings.field(url()), settings.field(refresh_hours())],
    {
      use url <- settings.value(url())
      use hours <- settings.value(refresh_hours())
      decode.success(Config(url, hours))
    },
    Ok,
  )
}

fn infer_reasoning_efforts(model: String) -> List(types.Effort) {
  let id = string.lowercase(model)
  let reasoning =
    string.starts_with(id, "o1")
    || string.starts_with(id, "o3")
    || string.starts_with(id, "o4")
    || string.starts_with(id, "gpt-5")
    || string.contains(id, "reasoner")
    || string.contains(id, "reasoning")
    || string.contains(id, "thinking")
  case reasoning {
    True -> [types.Low, types.Medium, types.High]
    False -> []
  }
}

fn load_config() -> Result(#(Config, network.Network), String) {
  use sections <- result.try(settings.sections(settings.home()))
  use config <- result.try(settings.parse_section(sections, config_section()))
  use routes <- result.map(settings.parse_section(sections, network.section()))
  #(config, routes)
}

/// Refresh the cache in the background when it is missing or older than the
/// configured window. A failed fetch keeps the previous cache.
pub fn refresh() -> Nil {
  case load_config() {
    Ok(#(Config(url, hours), routes)) if hours > 0 ->
      case network.route(routes, None, network.Models) {
        Error(_) -> Nil
        Ok(route) ->
          network_context.with_route(route, fn() {
            native_refresh(path(), url, hours * 3_600_000)
          })
      }
    _ -> Nil
  }
}

/// Fetch and atomically replace the cached catalog now, regardless of its age.
/// Unlike the opportunistic background refresh, this reports fetch failures so
/// an explicit `/reload models` never claims stale data was refreshed.
pub fn reload() -> Result(Nil, String) {
  use #(Config(url, _), routes) <- result.try(load_config())
  use route <- result.try(network.route(routes, None, network.Models))
  use <- network_context.with_route(route)
  native_reload(path(), url)
}

fn path() -> String {
  settings.home() <> "/" <> catalog_file
}

/// `endpoint` is the configured provider base url. It disambiguates a model id
/// that several catalog providers publish.
pub fn lookup(
  model: String,
  endpoint: Option(String),
) -> Option(extension.ModelInfo) {
  refresh()
  let catalog = path()
  case native_lookup(catalog, model, option.unwrap(endpoint, "")) {
    Error(MissingModel) -> {
      let efforts = infer_reasoning_efforts(model)
      case efforts {
        [] -> None
        _ ->
          Some(
            extension.ModelInfo(
              ..extension.blank_model(model, "models"),
              source: "inferred reasoning model",
              efforts: efforts,
            ),
          )
      }
    }
    Error(_) -> None
    Ok(info) -> Some(with_source(info, catalog))
  }
}

/// Exact models.dev provider namespace; avoids selecting another provider's
/// conflicting limits when the provider omits an API endpoint.
pub fn lookup_provider(
  provider: String,
  model: String,
) -> Option(extension.ModelInfo) {
  refresh()
  let catalog = path()
  case native_lookup_provider(catalog, provider, model) {
    Ok(info) -> Some(with_source(info, catalog))
    Error(_) -> None
  }
}

pub fn list(provider: String, endpoint: Option(String)) -> List(String) {
  refresh()
  native_list(path(), provider, option.unwrap(endpoint, ""))
  |> result.unwrap([])
}

/// The environment variables the cached catalog under `home` names for the
/// API keys of providers whose endpoint host matches `endpoint`. It reads the
/// cache only and never starts a refresh.
pub fn env_names(home: String, endpoint: String) -> List(String) {
  native_env_names(home <> "/" <> catalog_file, endpoint)
}

fn with_source(
  info: extension.ModelInfo,
  catalog: String,
) -> extension.ModelInfo {
  extension.ModelInfo(
    ..info,
    source: "models.dev catalog cached at "
      <> catalog
      <> "; matched by "
      <> info.source,
  )
}

const max_bytes = 33_554_432

/// Accepts a fetched catalog within the size bound, trimmed to the fields
/// lookups read.
fn accept(body: BitArray) -> Result(String, String) {
  use <- bool.guard(
    when: bit_array.byte_size(body) > max_bytes,
    return: Error("models catalog response is too large"),
  )
  case albedo_protect.attempt(fn() { catalog.compact(body) }) {
    Ok(Ok(trimmed)) -> Ok(trimmed)
    _ -> Error("models catalog response is not valid")
  }
}

fn native_refresh(path: String, url: String, max_age_ms: Int) -> Nil {
  catalog_cache.refresh(path, url, max_age_ms, accept)
}

fn native_reload(path: String, url: String) -> Result(Nil, String) {
  catalog_cache.reload(path, url, accept)
}

fn native_lookup(
  path: String,
  model: String,
  endpoint: String,
) -> Result(extension.ModelInfo, LookupError) {
  albedo_protect.attempt(fn() {
    case catalog_cache.catalog(path) {
      Ok(#(index, providers)) ->
        catalog.select(
          catalog.candidates_for(index, model),
          providers,
          catalog.host_of(endpoint),
        )
      Error(reason) -> Error(Unavailable(reason))
    }
  })
  |> result.replace_error(Unavailable("models catalog lookup failed"))
  |> result.flatten
}

/// A provider-owned transport must not borrow another provider's metadata
/// when a shared model id has a different context or output limit.
fn native_lookup_provider(
  path: String,
  provider: String,
  model: String,
) -> Result(extension.ModelInfo, LookupError) {
  albedo_protect.attempt(fn() {
    case catalog_cache.catalog(path) {
      Ok(#(index, providers)) ->
        catalog.select_provider(
          catalog.candidates_for(index, model),
          providers,
          provider,
        )
      Error(reason) -> Error(Unavailable(reason))
    }
  })
  |> result.replace_error(Unavailable("models catalog lookup failed"))
  |> result.flatten
}

fn native_env_names(path: String, endpoint: String) -> List(String) {
  case catalog_cache.catalog(path) {
    Ok(#(_, providers)) ->
      catalog.env_for_host(providers, catalog.host_of(endpoint))
    Error(_) -> []
  }
}

fn native_list(
  path: String,
  provider: String,
  endpoint: String,
) -> Result(List(String), String) {
  albedo_protect.attempt(fn() {
    use #(_, providers) <- result.try(catalog_cache.catalog(path))
    catalog.list_provider(providers, provider, catalog.host_of(endpoint))
  })
  |> result.replace_error("models catalog listing failed")
  |> result.flatten
}

/// Fills in missing fields of a ModelInfo (context tokens, max output tokens,
/// input modalities, efforts, endpoint, environment) by looking up the model
/// in the models.dev catalog. If the model is not found, the base ModelInfo
/// is returned unchanged.
pub fn complete_model(
  info: extension.ModelInfo,
  endpoint: Option(String),
) -> extension.ModelInfo {
  case lookup(info.model, endpoint) {
    Some(found) ->
      with_fallback(
        info,
        found,
        source: info.source <> "; enriched from " <> found.source,
      )
    None -> info
  }
}

/// `info` with every fact it leaves unstated taken from `fallback`. An empty
/// list, a `None` and a blank provider state nothing. The model id stays
/// `info`'s, and `source` names where the combined facts came from.
pub fn with_fallback(
  info: extension.ModelInfo,
  fallback: extension.ModelInfo,
  source source: String,
) -> extension.ModelInfo {
  let effort_facts = case info.default_effort, fallback.default_effort {
    None, Some(_) -> fallback
    _, _ -> info
  }
  extension.ModelInfo(
    model: info.model,
    provider: case info.provider {
      "" -> fallback.provider
      provider -> provider
    },
    context_tokens: option.or(info.context_tokens, fallback.context_tokens),
    max_context_tokens: option.or(
      info.max_context_tokens,
      fallback.max_context_tokens,
    ),
    max_output_tokens: option.or(
      info.max_output_tokens,
      fallback.max_output_tokens,
    ),
    input_modalities: stated_or(
      info.input_modalities,
      fallback.input_modalities,
    ),
    endpoint: option.or(info.endpoint, fallback.endpoint),
    environment: stated_or(info.environment, fallback.environment),
    source:,
    efforts: stated_or(info.efforts, fallback.efforts),
    default_effort: effort_facts.default_effort,
    default_effort_source: effort_facts.default_effort_source,
    display_name: option.or(info.display_name, fallback.display_name),
  )
}

fn stated_or(stated: List(a), fallback: List(a)) -> List(a) {
  case stated {
    [] -> fallback
    _ -> stated
  }
}
