//// Input modalities a model accepts when its catalog omits or misstates them:
//// the `modalities` section of `model_facts`, which owns the layers, merging,
//// and matching.

import albedo_sdk/model_facts
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option}
import gleam/string

pub type Entry {
  Entry(
    id: String,
    layer: String,
    match: model_facts.Match,
    input: List(String),
    note: String,
  )
}

pub fn table() -> model_facts.Table(Entry) {
  model_facts.section("modalities", entry_decoder())
}

/// Prefer the serving route's entry. A fallback catalog may attribute the
/// same model to another extension, or return a different endpoint or ID.
pub fn lookup(
  entries: List(Entry),
  route: #(String, Option(String), String),
  catalog: #(String, Option(String), String),
) -> Option(Entry) {
  model_facts.first_for_route(
    entries,
    fn(entry) { entry.match },
    route,
    catalog,
  )
}

pub fn entry_decoder() -> decode.Decoder(Entry) {
  use id <- decode.field("id", decode.string)
  use layer <- decode.field("layer", decode.string)
  use match <- decode.optional_field(
    "match",
    model_facts.anything,
    model_facts.match_decoder(),
  )
  use input <- decode.subfield(["modalities", "input"], input_list_decoder())
  use note <- decode.optional_field("note", "", decode.string)
  decode.success(Entry(id, layer, match, input, note))
}

fn input_list_decoder() -> decode.Decoder(List(String)) {
  decode.list(modality_decoder())
  |> decode.then(fn(modalities) {
    case list.unique(modalities) {
      [] -> decode.failure([], "at least one input modality")
      unique -> decode.success(unique)
    }
  })
}

fn modality_decoder() -> decode.Decoder(String) {
  decode.string
  |> decode.then(fn(raw) {
    case string.trim(string.lowercase(raw)) {
      "" -> decode.failure("", "a nonempty input modality")
      name -> decode.success(name)
    }
  })
}
