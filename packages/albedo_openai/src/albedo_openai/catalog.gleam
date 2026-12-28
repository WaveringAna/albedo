//// OpenAI-compatible /models lists. Providers retain their eligibility filters.

import albedo_openai/generated/protocol as api
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/list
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
/// OpenRouter and llama.cpp-style servers list them. Models without the field
/// are left out, so an absent list never reads as text-only.
pub fn input_modalities(body: BitArray) -> List(#(String, List(String))) {
  rows(body, api.input_model_decoder(), fn(model) {
    #(model.id, model.architecture.input_modalities)
  })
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
