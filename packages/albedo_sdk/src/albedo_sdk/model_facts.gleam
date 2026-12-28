//// Albedo's own facts about models that the catalogs lack, in one table
//// matched by provider extension, endpoint host, and model. An entry carries
//// one or more sections: `cache` read by `cache_ttl`, `context` by
//// `context_limits`, `media` by `media_facts`, `reasoning` by
//// `reasoning_facts`, and `modalities` by `modality_facts`.
////
//// Layers merge by id, later ones winning: the shipped
//// `priv/model-facts.json`, a remote copy refreshed in the background, the
//// `cache-ttl.json` and `context-limits.json` overrides from before this
//// table, and `$ALBEDO_HOME/model-facts.json`. A later entry replaces a
//// same-id entry whole and keeps its place; new ids go before every earlier
//// entry, so an override can shadow a general default while specific defaults
//// keep their place. A lookup takes the first entry in table order that
//// matches and carries its section, so an entry for one section never
//// shadows another section's entries below it. `layered_table` reads the
//// layer files and caches each revision.

import albedo_sdk/cached_fetch
import albedo_sdk/layered_table
import albedo_sdk/log
import albedo_sdk/network
import albedo_sdk/network_context
import albedo_sdk/priv
import albedo_sdk/settings
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

/// Which requests an entry describes. An absent field matches anything; a
/// pattern matches case-insensitively, with `*` for any run of characters.
pub type Match {
  Match(
    extension: Option(List(String)),
    host: Option(List(String)),
    model: Option(List(String)),
  )
}

pub const anything = Match(None, None, None)

/// One layer of the merged table, as the routes report it.
pub type Layer {
  Layer(name: String, path: String, loaded: Bool, error: Option(String))
}

/// One section's entries in table order, and every layer.
pub type Table(entry) {
  Table(entries: List(entry), layers: List(Layer))
}

const sections = ["cache", "context", "media", "reasoning", "modalities"]

/// The fields an entry in the cache-ttl.json shape keeps in its policy.
const cache_fields = ["policy", "clock", "tiers", "read", "survival"]

const label = "model-facts"

const max_bytes = 1_048_576

/// The entries that carry `section`, decoded by `decoder`, which reads the
/// whole entry. An entry that fails it is reported and left out.
pub fn section(name: String, decoder: decode.Decoder(entry)) -> Table(entry) {
  case layered_table.table(source(name, decoder)) {
    Ok(table) -> table
    Error(reason) -> {
      log.warning(label <> ": " <> reason)
      Table([], [])
    }
  }
}

/// The first of `entries` whose match covers the request. The file lists
/// specific entries before general ones, so order is the precedence.
pub fn first(
  entries: List(entry),
  match: fn(entry) -> Match,
  extension: String,
  host: String,
  model: String,
) -> Option(entry) {
  entries
  |> list.find(fn(entry) { matches(match(entry), extension, host, model) })
  |> option.from_result
}

/// The first of `entries` whose match covers the serving `route`, else the
/// `catalog` identity when it differs. A fallback catalog may attribute the
/// same model to another extension, endpoint, or ID.
pub fn first_for_route(
  entries: List(entry),
  match: fn(entry) -> Match,
  route: #(String, Option(String), String),
  catalog: #(String, Option(String), String),
) -> Option(entry) {
  let find = fn(identity) {
    let #(extension, endpoint, model) = identity
    first(
      entries,
      match,
      extension,
      option.map(endpoint, host) |> option.unwrap(""),
      model,
    )
  }
  case find(route) {
    None if route != catalog -> find(catalog)
    matched -> matched
  }
}

/// Every one of `entries` whose match covers the request, in table order.
pub fn matching(
  entries: List(entry),
  match: fn(entry) -> Match,
  extension: String,
  host: String,
  model: String,
) -> List(entry) {
  list.filter(entries, fn(entry) {
    matches(match(entry), extension, host, model)
  })
}

/// A whole number above 0; `expected` says what it counts.
pub fn positive(expected: String) -> decode.Decoder(Int) {
  decode.int
  |> decode.then(fn(value) {
    case value > 0 {
      True -> decode.success(value)
      False -> decode.failure(0, expected)
    }
  })
}

/// The host an entry's `host` patterns are matched against.
pub fn host(endpoint: String) -> String {
  case uri.parse(endpoint) {
    Ok(uri.Uri(host: Some(host), ..)) -> host
    _ -> ""
  }
}

pub fn match_decoder() -> decode.Decoder(Match) {
  use extension <- decode.optional_field("extension", None, globs_decoder())
  use host <- decode.optional_field("host", None, globs_decoder())
  use model <- decode.optional_field("model", None, globs_decoder())
  decode.success(Match(extension, host, model))
}

/// One pattern or a list of them, where a list matches if any element does.
fn globs_decoder() -> decode.Decoder(Option(List(String))) {
  decode.one_of(decode.optional(decode.list(decode.string)), or: [
    decode.map(decode.optional(decode.string), fn(one) {
      option.map(one, fn(pattern) { [pattern] })
    }),
  ])
}

/// Every named field of the match must cover the request.
fn matches(
  match: Match,
  extension: String,
  host: String,
  model: String,
) -> Bool {
  let Match(extensions, hosts, models) = match
  covers(extensions, extension) && covers(hosts, host) && covers(models, model)
}

fn covers(patterns: Option(List(String)), value: String) -> Bool {
  case patterns {
    None -> True
    Some(patterns) ->
      list.any(patterns, fn(pattern) { matches_glob(pattern, value) })
  }
}

/// Case-insensitive Unicode grapheme matching; only `*` is special.
/// Remember the most recent wildcard and retry from its next value position.
/// Each retry scans at most the pattern, giving O(pattern × value) work.
pub fn matches_glob(pattern: String, value: String) -> Bool {
  glob(
    string.to_graphemes(string.lowercase(pattern)),
    string.to_graphemes(string.lowercase(value)),
    None,
  )
}

fn glob(
  pattern: List(String),
  value: List(String),
  wildcard: Option(#(List(String), List(String))),
) -> Bool {
  case pattern, value {
    [], [] -> True
    ["*", ..rest], _ -> glob(rest, value, Some(#(rest, value)))
    [head, ..rest], [letter, ..tail] if head == letter ->
      glob(rest, tail, wildcard)
    _, _ ->
      case wildcard {
        Some(#(rest, [_, ..tail])) -> glob(rest, tail, Some(#(rest, tail)))
        _ -> False
      }
  }
}

/// Merge layer entries in precedence order. The file reader has checked
/// their ids; other fields stay raw until a section is decoded, so an invalid
/// override still shadows the entry it replaces.
pub fn merge_layers(
  layers: List(#(String, List(Dict(String, Dynamic)))),
) -> List(Dict(String, Dynamic)) {
  list.fold(layers, [], merge_layer)
  |> list.map(fn(entry) { entry.1 })
}

fn merge_layer(
  entries: List(#(String, Dict(String, Dynamic))),
  layer: #(String, List(Dict(String, Dynamic))),
) -> List(#(String, Dict(String, Dynamic))) {
  let tagged =
    list.filter_map(layer.1, fn(fields) {
      use id <- result.map(entry_id(fields))
      #(id, dict.insert(fields, "layer", dynamic.string(layer.0)))
    })
  case entries, tagged {
    [], _ -> tagged
    _, [] -> entries
    _, _ -> replace_entries(entries, tagged)
  }
}

fn entry_id(fields: Dict(String, Dynamic)) -> Result(String, Nil) {
  use value <- result.try(dict.get(fields, "id"))
  decode.run(value, decode.string) |> result.replace_error(Nil)
}

fn replace_entries(
  entries: List(#(String, Dict(String, Dynamic))),
  tagged: List(#(String, Dict(String, Dynamic))),
) -> List(#(String, Dict(String, Dynamic))) {
  // Unmatched ids stay indexed so every new entry keeps its original order.
  let #(unmatched, replaced) =
    list.map_fold(entries, dict.from_list(tagged), fn(replacements, entry) {
      let #(id, _) = entry
      case dict.get(replacements, id) {
        Ok(fields) -> #(dict.delete(replacements, id), #(id, fields))
        Error(_) -> #(replacements, entry)
      }
    })
  let fresh =
    list.filter(tagged, fn(entry) { dict.has_key(unmatched, entry.0) })
  list.append(fresh, replaced)
}

/// The merged entries that carry `name`, decoded once per table revision.
pub fn decode_section(
  entries: List(Dict(String, Dynamic)),
  name: String,
  decoder: decode.Decoder(entry),
  layers: List(Layer),
) -> Table(entry) {
  entries
  |> list.index_map(fn(fields, position) {
    case dict.has_key(fields, name) {
      False -> Error(Nil)
      True ->
        case decode.run(layered_table.entry_value(fields), decoder) {
          Ok(entry) -> Ok(entry)
          Error(errors) -> {
            report(name, position, errors)
            Error(Nil)
          }
        }
    }
  })
  |> list.filter_map(fn(entry) { entry })
  |> Table(layers)
}

/// Check mergeable identities before decoding sections, preserving
/// shadowing. Duplicate ids make a layer ambiguous, so the previous revision
/// stays active. An entry in the shape cache-ttl.json or context-limits.json
/// used is read as the section it described.
pub fn validate_layer(
  raw: Dynamic,
) -> Result(List(Dict(String, Dynamic)), String) {
  let decoder =
    decode.field("entries", decode.list(decode.dynamic), decode.success)
  use entries <- result.try(
    decode.run(raw, decoder)
    |> result.replace_error(
      label <> " table is not an object with an entries list",
    ),
  )
  use checked <- result.try(
    list.try_fold(entries, #([], dict.new(), 0), fn(state, raw) {
      let fields_decoder = decode.dict(decode.string, decode.dynamic)
      case decode.run(raw, fields_decoder) {
        Error(_) -> Ok(#(state.0, state.1, state.2 + 1))
        Ok(fields) ->
          case
            dict.get(fields, "id")
            |> result.try(fn(value) {
              decode.run(value, decode.string) |> result.replace_error(Nil)
            })
          {
            Error(_) -> Ok(#(state.0, state.1, state.2 + 1))
            Ok(id) ->
              case dict.has_key(state.1, id) {
                True -> Error(label <> " table has duplicate id: " <> id)
                False ->
                  Ok(#(
                    [lift(fields), ..state.0],
                    dict.insert(state.1, id, Nil),
                    state.2,
                  ))
              }
          }
      }
    }),
  )
  case checked.2 > 0 {
    True ->
      log.warning(
        label
        <> ": skipping "
        <> int.to_string(checked.2)
        <> " entries without a string id",
      )
    False -> Nil
  }
  Ok(list.reverse(checked.0))
}

fn lift(fields: Dict(String, Dynamic)) -> Dict(String, Dynamic) {
  case
    list.any(sections, dict.has_key(fields, _)),
    dict.has_key(fields, "policy"),
    dict.get(fields, "contextTokens")
  {
    True, _, _ -> fields
    False, True, _ ->
      dict.drop(fields, cache_fields)
      |> dict.insert("cache", object(dict.take(fields, cache_fields)))
    False, False, Ok(tokens) ->
      dict.delete(fields, "contextTokens")
      |> dict.insert("context", object(dict.from_list([#("tokens", tokens)])))
    False, False, Error(_) -> fields
  }
}

fn object(fields: Dict(String, Dynamic)) -> Dynamic {
  fields
  |> dict.to_list
  |> list.map(fn(pair) { #(dynamic.string(pair.0), pair.1) })
  |> dynamic.properties
}

fn report(
  name: String,
  position: Int,
  errors: List(decode.DecodeError),
) -> Nil {
  let reasons =
    list.map(errors, fn(error) {
      let where = case error.path {
        [] -> "the entry"
        path -> "the entry at " <> string.join(path, ".")
      }
      error.expected <> " (found " <> error.found <> ") at " <> where
    })
    |> string.join("; ")
  log.warning(
    label
    <> ": skipping the "
    <> name
    <> " facts of entry "
    <> int.to_string(position)
    <> ": "
    <> reasons,
  )
}

/// The remote layer's configuration in extensions.json: `url: null` disables
/// fetching; `refreshHours: 0` disables the background refresh.
type Config {
  Config(url: Option(String), refresh_hours: Int)
}

const remote_file = "model-facts-remote.json"

const default_url =
  "https://api.tangled.org/xrpc/org.tangled.temp.git.getBlob?repo=did%3Aplc%3Al7hhzcbqqvpcquau5waryzdu&ref=main&path=apps%2Falbedo%2Fpriv%2Fmodel-facts.json"

const defaults = Config(Some(default_url), 24)

/// Starts a background refresh of a stale remote copy, like the models
/// catalog's lookups do.
pub fn refresh() -> Nil {
  let _started = {
    use sections <- result.try(settings.sections(settings.home()))
    use config <- result.try(config(sections))
    case config {
      Config(url: Some(url), refresh_hours: hours) if hours > 0 -> {
        use routes <- result.try(settings.parse_section(
          sections,
          network.section(),
        ))
        use route <- result.map(network.route(routes, None, network.Models))
        network_context.with_route(route, fn() {
          cached_fetch.refresh(
            remote_path(),
            url,
            hours * 3_600_000,
            label,
            accept,
            after_write,
          )
        })
      }
      _ -> Ok(Nil)
    }
  }
  Nil
}

/// Fetch and replace the remote copy now, regardless of its age, so an
/// explicit `/reload` never claims stale data was refreshed. A failed fetch
/// keeps the previous copy; no configured url is nothing to do.
pub fn reload() -> Result(Nil, String) {
  use sections <- result.try(settings.sections(settings.home()))
  case config(sections) {
    Ok(Config(url: None, ..)) -> Ok(Nil)
    Ok(Config(url: Some(url), ..)) -> {
      use routes <- result.try(settings.parse_section(
        sections,
        network.section(),
      ))
      use route <- result.try(network.route(routes, None, network.Models))
      use <- network_context.with_route(route)
      cached_fetch.reload(remote_path(), url, label, accept, after_write)
    }
    Error(reason) -> Error(reason)
  }
}

/// `modelFacts`, else the `cacheTtl` section it replaced, whose url served
/// entries in the old shape that `lift` still reads.
fn config(sections: Dict(String, Dynamic)) -> Result(Config, String) {
  settings.first_section(
    sections,
    ["modelFacts", "cacheTtl"],
    config_decoder(),
    defaults,
  )
}

fn config_decoder() -> decode.Decoder(Config) {
  use url <- decode.optional_field(
    "url",
    Some(default_url),
    decode.optional(decode.string),
  )
  use hours <- decode.optional_field("refreshHours", 24, decode.int)
  decode.success(Config(url, hours))
}

fn remote_path() -> String {
  settings.home() <> "/" <> remote_file
}

/// A fetched table is committed as it came: no fields are trimmed, it is only
/// checked to be a table, at this table's own size cap.
fn accept(body: BitArray) -> Result(BitArray, String) {
  use <- bool.guard(
    when: bit_array.byte_size(body) > max_bytes,
    return: Error(label <> " response is too large"),
  )
  case json.parse_bits(body, decode.dynamic) {
    Error(_) -> Error(label <> " table is not valid JSON")
    Ok(raw) -> validate_layer(raw) |> result.replace(body)
  }
}

/// A replacement may have the same size and timestamp as the file before it.
fn after_write(cache: String) -> Nil {
  list.each(sections, fn(name) { layered_table.forget(owner(name), cache) })
}

fn owner(section: String) -> String {
  "model_facts/" <> section
}

/// Default, then remote, then the old overrides, then local.
fn source(
  name: String,
  decoder: decode.Decoder(entry),
) -> layered_table.Source(Table(entry)) {
  let home = settings.home()
  layered_table.Source(
    owner: owner(name),
    label:,
    layers: [
      layered_table.Layer("default", priv.shipped("model-facts.json")),
      layered_table.Layer("remote", Some(home <> "/" <> remote_file)),
      layered_table.Layer("cache-ttl", Some(home <> "/cache-ttl.json")),
      layered_table.Layer(
        "context-limits",
        Some(home <> "/context-limits.json"),
      ),
      layered_table.Layer("local", Some(home <> "/model-facts.json")),
    ],
    validate: validate_layer,
    build: fn(layers, reports) {
      merge_layers(layers)
      |> decode_section(
        name,
        decoder,
        list.map(reports, fn(report) {
          Layer(report.name, report.path, report.loaded, report.error)
        }),
      )
    },
  )
}
