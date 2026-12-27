//// Default context-window caps: the `context` section of `model_facts`,
//// which owns the layers, merging, and matching. When a matched entry
//// specifies a smaller window than the catalog's, the catalog's window
//// becomes `max_context_tokens` so `/raise-cap` and the model picker can
//// still raise the cap to the provider's ceiling.

import albedo_bytes/scalars
import albedo_sdk/model_facts
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/option.{type Option}
import gleam/result
import gleam/string

pub type Entry {
  Entry(
    id: String,
    layer: String,
    match: model_facts.Match,
    context_tokens: Int,
    note: String,
  )
}

pub fn table() -> model_facts.Table(Entry) {
  model_facts.section("context", entry_decoder())
}

/// Prefer the serving route's window. A fallback catalog may attribute the
/// same model to another extension, or return a different endpoint or ID.
pub fn lookup(
  entries: List(Entry),
  route: #(String, Option(String), String),
  catalog: #(String, Option(String), String),
) -> Option(Entry) {
  let find = fn(identity) {
    let #(extension, endpoint, model) = identity
    model_facts.first(
      entries,
      fn(entry) { entry.match },
      extension,
      option.map(endpoint, model_facts.host) |> option.unwrap(""),
      model,
    )
  }
  case find(route) {
    option.None if route != catalog -> find(catalog)
    matched -> matched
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
  use context_tokens <- decode.subfield(
    ["context", "tokens"],
    positive_tokens(),
  )
  use note <- decode.optional_field("note", "", decode.string)
  decode.success(Entry(id, layer, match, context_tokens, note))
}

fn positive_tokens() -> decode.Decoder(Int) {
  decode.int
  |> decode.then(fn(value) {
    case is_window(value) {
      True -> decode.success(value)
      False -> decode.failure(0, "a positive token count")
    }
  })
}

/// The largest context window, in tokens, that a session or an entry may name.
const max_window = 100_000_000

/// Whether `tokens` is a window the daemon accepts.
pub fn is_window(tokens: Int) -> Bool {
  tokens > 0 && tokens <= max_window
}

/// Parses a human token count such as `100k`, `1.5m`, or `150000` (with
/// optional underscores or commas).
pub fn parse_tokens(raw: String) -> Result(Int, String) {
  let cleaned =
    raw
    |> string.trim
    |> string.lowercase
    |> string.replace("_", "")
    |> string.replace(",", "")
  let #(number, multiplier) = case
    string.ends_with(cleaned, "k"),
    string.ends_with(cleaned, "m")
  {
    True, _ -> #(scalars.take(cleaned, scalars.length(cleaned) - 1), 1000)
    _, True -> #(scalars.take(cleaned, scalars.length(cleaned) - 1), 1_000_000)
    _, _ -> #(cleaned, 1)
  }
  use tokens <- result.try(parse_scaled_tokens(number, multiplier, raw))
  case is_window(tokens) {
    True -> Ok(tokens)
    False -> Error(invalid_tokens(raw))
  }
}

fn parse_scaled_tokens(
  number: String,
  multiplier: Int,
  raw: String,
) -> Result(Int, String) {
  case string.split_once(number, ".") {
    Error(_) ->
      int.parse(number)
      |> result.map(fn(whole) { whole * multiplier })
      |> result.replace_error(invalid_tokens(raw))
    Ok(#(whole_part, frac_part)) ->
      parse_fractional_tokens(whole_part, frac_part, multiplier, raw)
  }
}

fn parse_fractional_tokens(
  whole_part: String,
  frac_part: String,
  multiplier: Int,
  raw: String,
) -> Result(Int, String) {
  use <- bool.guard(
    when: multiplier <= 1 || whole_part == "" || frac_part == "",
    return: Error(invalid_tokens(raw)),
  )
  use whole <- result.try(
    int.parse(whole_part) |> result.replace_error(invalid_tokens(raw)),
  )
  use frac <- result.try(
    int.parse(frac_part) |> result.replace_error(invalid_tokens(raw)),
  )
  let scale = ten_pow(scalars.length(frac_part))
  use <- bool.guard(
    when: whole < 0 || frac < 0 || scale > multiplier,
    return: Error(invalid_tokens(raw)),
  )
  Ok(whole * multiplier + frac * { multiplier / scale })
}

fn ten_pow(exp: Int) -> Int {
  use <- bool.guard(when: exp <= 0, return: 1)
  10 * ten_pow(exp - 1)
}

fn invalid_tokens(raw: String) -> String {
  "expected a positive token count (such as 100k, 250000, or 1m) or default, not "
  <> raw
}
