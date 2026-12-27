//// Native Gemini model discovery with models.dev's Google metadata.

import albedo_ext_google_ai_studio/accounts
import albedo_http/buffered.{Timeouts}
import albedo_models_dev as models
import albedo_sdk/extension
import albedo_sdk/http
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/settings
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

const provider_name = "google-ai-studio"

// Google serves up to 1,000 models per page. Five 10s requests fit within
// the SDK host's 55s whole-fetch deadline, even on a gateway that ignores pageSize.
const max_pages = 5

const page_size = "1000"

const page_timeout_ms = 10_000

pub fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use url <- option.then(at)
  let url = accounts.base_url(url)
  use found <- option.then(models.lookup_provider("google", id))
  use <- bool.guard(!accounts.serves(settings.home(), url), None)
  Some(extension.served_model(
    found,
    model: found.model,
    provider: provider_name,
    endpoint: url,
    environment: accounts.environment_names(url),
  ))
}

pub fn list_models(
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> extension.Listing {
  use <- bool.guard(provider != provider_name, extension.Unlisted)
  let home = settings.home()
  let endpoint = accounts.base_url(option.unwrap(endpoint, ""))
  let fallback =
    models.list("google", None)
    |> list.filter(fn(id) { !string.contains(string.lowercase(id), "embed") })
  case accounts.discovery_key(home, endpoint, keys) {
    Some(key) ->
      extension.Remote(
        endpoint <> "\u{0000}" <> key,
        fn() { fetch(endpoint, key) },
        fallback,
      )
    None -> extension.Local(fallback)
  }
}

type Page {
  Page(ids: List(String), next: Option(String))
}

fn fetch(endpoint: String, key: String) -> Result(List(String), String) {
  list_pages(
    fn(url, headers) {
      http.get_no_redirect(
        url,
        headers,
        Timeouts(page_timeout_ms, page_timeout_ms),
      )
    },
    endpoint,
    key,
  )
}

/// GETs a URL with headers, answering its status and body.
pub type Get =
  fn(String, List(#(String, String))) -> Result(#(Int, BitArray), String)

/// The generateContent model IDs `/models` lists across its pages, sorted
/// and without duplicates, read through `get`. A refused key, an unexpected
/// shape, a repeated page token, more than `max_pages` pages, or an empty
/// listing is an error, so the picker keeps its saved list.
pub fn list_pages(
  get: Get,
  endpoint: String,
  key: String,
) -> Result(List(String), String) {
  pages(get, endpoint, key, [], [])
}

fn pages(
  get: Get,
  endpoint: String,
  key: String,
  tokens: List(String),
  previous: List(List(String)),
) -> Result(List(String), String) {
  let query =
    [
      #("pageSize", page_size),
      ..case tokens {
        [] -> []
        [token, ..] -> [#("pageToken", token)]
      }
    ]
    |> uri.query_to_string
  use #(status, body) <- result.try(
    get(endpoint <> "/models?" <> query, [
      #("x-goog-api-key", key),
      #("accept", "application/json"),
    ]),
  )
  use <- bool.guard(
    status != 200,
    Error(case status {
      401 | 403 -> "Google AI Studio refused the API key"
      _ -> "endpoint returned HTTP " <> int.to_string(status)
    }),
  )
  use page <- result.try(
    json.parse_bits(body, page_decoder())
    |> result.replace_error(
      "unexpected Google AI Studio /models response shape",
    ),
  )
  let ids = [page.ids, ..previous]
  case page.next {
    Some(next) if next != "" ->
      case list.contains(tokens, next), list.length(ids) >= max_pages {
        True, _ -> Error("Google AI Studio /models repeated a page token")
        _, True -> Error("Google AI Studio /models exceeded its page limit")
        False, False -> pages(get, endpoint, key, [next, ..tokens], ids)
      }
    _ -> {
      let ids = ids |> list.flatten |> list.sort(string.compare) |> list.unique
      case ids {
        [] -> Error("endpoint listed no generateContent models")
        _ -> Ok(ids)
      }
    }
  }
}

fn page_decoder() -> decode.Decoder(Page) {
  use rows <- decode.optional_field("models", [], decode.list(decode.dynamic))
  use next <- decode.optional_field(
    "nextPageToken",
    None,
    decode.optional(decode.string),
  )
  decode.success(Page(list.filter_map(rows, model_id), next))
}

fn model_id(row: Dynamic) -> Result(String, Nil) {
  let methods =
    decode.run(
      row,
      decode.at(["supportedGenerationMethods"], decode.list(decode.string)),
    )
    |> result.unwrap([])
  use <- bool.guard(!list.contains(methods, "generateContent"), Error(Nil))
  use name <- result.try(
    decode.run(row, decode.at(["name"], decode.string))
    |> result.replace_error(Nil),
  )
  case name {
    "models/" <> id if id != "" -> Ok(id)
    "" | "models/" -> Error(Nil)
    id -> Ok(id)
  }
}
