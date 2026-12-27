//// OpenCode Zen catalog: live `/models` discovery, so the free tier's
//// `-free` ids the gateway adds and retires appear without an albedo
//// release, with models.dev's `opencode` namespace filling in the context
//// limits, modalities, and reasoning tiers a bare id cannot carry.

import albedo_ext_opencode_zen/client
import albedo_models_dev as models
import albedo_openai/catalog as model_catalog
import albedo_sdk/extension
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/model_lists
import albedo_sdk/settings
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The gateway root. It serves both the catalog and inference, and is the
/// endpoint OpenCode's own free-tier requests go to.
const default_base_url = "https://opencode.ai/zen/v1"

pub fn catalog() -> extension.ModelCatalog {
  extension.ModelCatalog(lookup, list_models, None)
}

fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use <- bool.guard(!is_endpoint(at), None)

  let target_endpoint = option.unwrap(at, default_base_url)
  let serve = fn(info: extension.ModelInfo) {
    extension.served_model(
      info,
      model: id,
      provider: "opencode-zen",
      endpoint: target_endpoint,
      environment: ["OPENCODE_ZEN_API_KEY", "OPENCODE_API_KEY"],
    )
  }
  case models.lookup_provider("opencode", id) {
    Some(found) ->
      Some(
        extension.ModelInfo(
          ..serve(found),
          source: "OpenCode Zen catalog, limits from " <> found.source,
        ),
      )
    None -> {
      // Not a model models.dev knows: answer only for one the gateway
      // actually lists, rather than inventing an entry for any id.
      let listed =
        model_lists.saved("opencode-zen", list_key(at)) |> result.unwrap([])
      use <- bool.guard(!list.contains(listed, id), None)
      let base =
        extension.ModelInfo(
          ..extension.blank_model(id, "opencode-zen"),
          source: "OpenCode Zen catalog",
        )
      Some(models.complete_model(serve(base), Some(target_endpoint)))
    }
  }
}

/// Whether `at` names the OpenCode gateway, so this catalog answers only for
/// an OpenCode endpoint and not for the same model id elsewhere.
fn is_endpoint(at: Option(String)) -> Bool {
  case at {
    None -> True
    Some(url) -> {
      let trimmed = model_catalog.root(string.lowercase(url))
      string.contains(trimmed, "opencode.ai/zen")
      || string.contains(trimmed, "opencode.ai/inference/openai")
      || string.contains(trimmed, "opencode-zen")
    }
  }
}

fn list_models(
  provider: String,
  endpoint: Option(String),
  _keys: KeyEnvironment,
) -> extension.Listing {
  case provider {
    "opencode-zen" -> {
      let home = settings.home()
      let url = option.unwrap(endpoint, default_base_url)
      extension.Remote(list_key(endpoint), fn() { models(home, url) }, [])
    }
    _ -> extension.Unlisted
  }
}

/// Lists are kept per endpoint; no endpoint means the default one.
fn list_key(endpoint: Option(String)) -> String {
  model_catalog.root(option.unwrap(endpoint, default_base_url))
}

fn models(_home: String, endpoint: String) -> Result(List(String), String) {
  use #(status, body) <- result.try(model_lists.fetch(
    endpoint,
    "",
    client.user_agent(),
    10_000,
  ))
  case status {
    200 -> model_catalog.ids(body, is_chat_model)
    _ -> Error("endpoint returned HTTP " <> int.to_string(status))
  }
}

// Exclude non-chat routes and the gateway's placeholder entries.
fn is_chat_model(id: String) -> Bool {
  id != "auto"
  && id != "test"
  && !list.any(["audio", "tts", "realtime", "image", "asr"], fn(marker) {
    string.contains(id, marker)
  })
}
