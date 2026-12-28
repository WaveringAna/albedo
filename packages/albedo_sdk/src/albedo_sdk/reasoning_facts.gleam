//// Reasoning effort levels and optional provider defaults for models whose
//// catalogs omit or misstate them: the `reasoning` section of `model_facts`,
//// which owns the layers, merging, and matching.

import albedo_model as types
import albedo_sdk/model_facts
import gleam/bool
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}

pub type Entry {
  Entry(
    id: String,
    layer: String,
    match: model_facts.Match,
    efforts: List(types.Effort),
    default_effort: Option(types.Effort),
    note: String,
  )
}

pub fn table() -> model_facts.Table(Entry) {
  model_facts.section("reasoning", entry_decoder())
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

/// The effective `(default_effort, default_effort_source)` after applying a
/// `reasoning` fact's `efforts` and optional `default_effort`.
pub fn resolve_default(
  efforts: List(types.Effort),
  fact_default: Option(types.Effort),
  current_default: Option(types.Effort),
  current_source: String,
  albedo_default: fn(List(types.Effort)) -> Option(types.Effort),
) -> #(Option(types.Effort), String) {
  case fact_default, current_source, current_default {
    Some(level), _, _ -> #(Some(level), "provider")
    None, "albedo", _ -> #(albedo_default(efforts), "albedo")
    None, source, Some(level) ->
      case list.contains(efforts, level) {
        True -> #(Some(level), source)
        False -> #(None, source)
      }
    None, source, None -> #(None, source)
  }
}

pub fn entry_decoder() -> decode.Decoder(Entry) {
  use id <- decode.field("id", decode.string)
  use layer <- decode.field("layer", decode.string)
  use match <- decode.optional_field(
    "match",
    model_facts.anything,
    model_facts.match_decoder(),
  )
  use #(efforts, default_effort) <- decode.field(
    "reasoning",
    reasoning_decoder(),
  )
  use note <- decode.optional_field("note", "", decode.string)
  decode.success(Entry(id, layer, match, efforts, default_effort, note))
}

fn reasoning_decoder() -> decode.Decoder(
  #(List(types.Effort), Option(types.Effort)),
) {
  use names <- decode.field("efforts", decode.list(decode.string))
  let unique = list.unique(names)
  let efforts = types.parse_efforts(unique)
  use <- bool.guard(
    list.length(efforts) != list.length(unique),
    decode.failure(#([], None), "valid reasoning efforts"),
  )
  use default_effort <- decode.optional_field(
    "default",
    None,
    decode.optional(effort_decoder()),
  )
  case default_effort {
    Some(level) ->
      case list.contains(efforts, level) {
        True -> decode.success(#(efforts, Some(level)))
        False ->
          decode.failure(
            #(efforts, None),
            "a default effort listed in reasoning.efforts",
          )
      }
    None -> decode.success(#(efforts, None))
  }
}

fn effort_decoder() -> decode.Decoder(types.Effort) {
  decode.string
  |> decode.then(fn(name) {
    case types.parse_effort(name) {
      Ok(level) -> decode.success(level)
      Error(Nil) ->
        decode.failure(
          types.Low,
          "a reasoning effort (none, minimal, low, medium, high, xhigh, or max)",
        )
    }
  })
}
