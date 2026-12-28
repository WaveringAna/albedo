//// OpenAI-compatible /models lists. Providers retain their eligibility filters.

import albedo_openai/generated/protocol as api
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None}
import gleam/result
import gleam/string

/// Reads ids, applies provider eligibility and returns a stable unique list.
/// Missing ids are skipped; malformed JSON or a missing data list is refused.
pub fn ids(
  body: BitArray,
  keep: fn(String) -> Bool,
) -> Result(List(String), String) {
  use rows <- result.try(case json.parse_bits(body, api.catalog_decoder()) {
    Ok(catalog) -> Ok(catalog.data)
    Error(json.UnableToDecode(_)) -> Error("unexpected /models response shape")
    Error(_) -> Error("invalid JSON from /models")
  })
  Ok(
    rows
    |> list.filter_map(fn(row) {
      decode.run(row, api.model_id_decoder())
      |> result.map(fn(model) { model.id })
    })
    |> list.filter(keep)
    |> list.sort(string.compare)
    |> list.unique,
  )
}

/// The input modalities each model reports under `architecture`, as
/// OpenRouter, Gufo, and llama.cpp-style servers list them, or
/// `["text", "image"]` when a row without `architecture.input_modalities`
/// lists `"vision"` in `labels` (as Lemonade and Open WebUI do). Models
/// without either are left out, so an absent field never reads as text-only.
pub fn input_modalities(body: BitArray) -> List(#(String, List(String))) {
  rows(body, input_modalities_decoder(), fn(found) { found })
}

fn input_modalities_decoder() -> decode.Decoder(#(String, List(String))) {
  decode.one_of(
    decode.map(api.input_model_decoder(), fn(model) {
      #(model.id, model.architecture.input_modalities)
    }),
    or: [vision_label_decoder()],
  )
}

fn vision_label_decoder() -> decode.Decoder(#(String, List(String))) {
  use id <- decode.field("id", decode.string)
  use labels <- decode.field("labels", decode.list(decode.dynamic))
  let has_vision =
    list.any(labels, fn(item) {
      case decode.run(item, decode.string) {
        Ok(label) -> string.lowercase(label) == "vision"
        Error(_) -> False
      }
    })
  case has_vision {
    True -> decode.success(#(id, ["text", "image"]))
    False -> decode.failure(#(id, []), "vision label")
  }
}

/// What each model reports it produces under `architecture`; a chat model
/// lists `text`. Models without the field are left out.
pub fn output_modalities(body: BitArray) -> List(#(String, List(String))) {
  rows(body, api.output_model_decoder(), fn(model) {
    #(model.id, model.architecture.output_modalities)
  })
}

/// The reasoning effort names each model reports at the row's top level, as
/// proxy gateways list them (`"efforts": ["low", "medium", ...]`). Models
/// without the field are left out, and entries that are not strings are
/// skipped.
pub fn efforts(body: BitArray) -> List(#(String, List(String))) {
  rows(body, api.efforts_decoder(), fn(model) {
    #(model.id, list.filter_map(model.efforts, decode.run(_, decode.string)))
  })
}

/// The context window and largest output a model states, under the field
/// names vLLM, OpenRouter, llama.cpp and similar compatible servers use.
/// Models that state neither are left out.
pub type Limit {
  Limit(context: Option(Int), output: Option(Int))
}

pub fn limits(body: BitArray) -> List(#(String, Limit)) {
  rows(body, limit_row_decoder(), fn(row) {
    let #(id, raw) = row
    #(
      id,
      Limit(
        context: first_positive(raw, [
          ["meta", "n_ctx"],
          ["max_model_len"],
          ["context_length"],
          ["limit", "context"],
        ]),
        output: first_positive(raw, [
          ["limit", "output"],
          ["top_provider", "max_completion_tokens"],
        ]),
      ),
    )
  })
  |> list.filter(fn(entry) {
    case entry.1 {
      Limit(None, None) -> False
      _ -> True
    }
  })
}

fn limit_row_decoder() -> decode.Decoder(#(String, Dynamic)) {
  use id <- decode.field("id", decode.string)
  use raw <- decode.then(decode.dynamic)
  decode.success(#(id, raw))
}

fn first_positive(row: Dynamic, paths: List(List(String))) -> Option(Int) {
  list.find_map(paths, fn(path) {
    case decode.run(row, decode.at(path, decode.int)) {
      Ok(limit) if limit > 0 -> Ok(limit)
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}

fn rows(
  body: BitArray,
  decoder: decode.Decoder(a),
  project: fn(a) -> b,
) -> List(b) {
  case json.parse_bits(body, api.catalog_decoder()) {
    Error(_) -> []
    Ok(catalog) ->
      list.filter_map(catalog.data, fn(row) {
        decode.run(row, decoder) |> result.map(project)
      })
  }
}

pub fn root(endpoint: String) -> String {
  use <- bool.guard(when: !string.ends_with(endpoint, "/"), return: endpoint)
  root(string.remove_suffix(endpoint, "/"))
}
