//// GitHub Copilot's catalog: models.dev's `github-copilot` namespace for
//// limits and efforts, and the account's own /models list for what it may pick.
//// It answers only for the Copilot API, or a base url a Copilot profile names,
//// so a shared model id elsewhere stays another catalog's to describe.
////
//// The list's window, output limit and levels overrule models.dev's, and
//// stand alone for a model models.dev lacks. Routing reads it in `wire`.

import albedo_bytes/digest
import albedo_ext_github_copilot/accounts
import albedo_ext_github_copilot/wire
import albedo_file
import albedo_http/buffered
import albedo_model as types
import albedo_models_dev as models
import albedo_openai/catalog as openai_catalog
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/http
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/settings
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string

pub const provider_name = "github-copilot"

/// The shape of what a `/models` fetch derives. It names both the facts file
/// and the cached list, so a home that saved either one under an older shape
/// fetches once more rather than resolving a price tier it cannot see: a
/// facts file without the tier budget is never read as if it had none.
const facts_version = 2

/// What the account's list says about a model's limits, not its endpoints.
type Facts {
  Facts(
    /// The model's whole window.
    context_tokens: Option(Int),
    /// The prompt budget of the default price tier, which is the window
    /// compaction targets. `None` when no long-context tier costs more, so
    /// the whole window applies.
    default_tokens: Option(Int),
    max_output_tokens: Option(Int),
    /// Spelled as the API spells them.
    efforts: List(String),
  )
}

pub fn catalog() -> extension.ModelCatalog {
  extension.ModelCatalog(lookup, list_models, None)
}

fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use url <- option.then(at)
  use <- bool.guard(!accounts.serves(settings.home(), url), None)
  let listed =
    dict.get(saved_facts(settings.home(), url), wire.served_key(id))
    |> option.from_result
  use info <- option.then(
    case models.lookup_provider(provider_name, id), listed {
      Some(found), Some(facts) -> Some(with_listed_facts(found, facts))
      Some(found), None -> Some(found)
      None, Some(facts) -> Some(listed_model(id, facts))
      None, None -> None
    },
  )
  Some(
    extension.served_model(
      info,
      model: info.model,
      provider: provider_name,
      endpoint: url,
      environment: ["GITHUB_TOKEN"],
    ),
  )
}

/// A model models.dev has no row for, from the account's list alone.
fn listed_model(id: String, facts: Facts) -> extension.ModelInfo {
  let #(context_tokens, max_context_tokens) = windows(facts)
  extension.ModelInfo(
    ..extension.blank_model(id, provider_name),
    context_tokens:,
    max_context_tokens:,
    max_output_tokens: facts.max_output_tokens,
    source: "the account's model list",
    efforts: types.parse_efforts(facts.efforts),
  )
}

/// `info` with the list's facts, which overrule the catalog's where stated.
fn with_listed_facts(
  info: extension.ModelInfo,
  facts: Facts,
) -> extension.ModelInfo {
  let #(context_tokens, max_context_tokens) = windows(facts)
  let merged =
    extension.ModelInfo(
      ..info,
      context_tokens: option.or(context_tokens, info.context_tokens),
      max_context_tokens: option.or(max_context_tokens, info.max_context_tokens),
      max_output_tokens: option.or(
        facts.max_output_tokens,
        info.max_output_tokens,
      ),
      efforts: case types.parse_efforts(facts.efforts) {
        [] -> info.efforts
        efforts -> efforts
      },
    )
  case merged == info {
    True -> info
    False ->
      extension.ModelInfo(
        ..merged,
        source: info.source <> "; the account's model list",
      )
  }
}

/// The window a session starts with, and the whole window when long context
/// costs more. `/raise-cap` raises the window to the whole one.
fn windows(facts: Facts) -> #(Option(Int), Option(Int)) {
  let start = option.or(facts.default_tokens, facts.context_tokens)
  let whole = case facts.default_tokens, facts.context_tokens {
    Some(default), Some(context) if context > default -> Some(context)
    _, _ -> None
  }
  #(start, whole)
}

/// The models the signed-in account may pick that can call tools, or
/// models.dev's list until the API answers.
fn list_models(
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> extension.Listing {
  use <- bool.guard(provider != provider_name, extension.Unlisted)
  let home = settings.home()
  let url = option.unwrap(endpoint, "")
  let fallback = models.list(provider_name, None)
  case accounts.discovery_account(home, keys) {
    Ok(account) ->
      extension.Remote(
        "v2:"
          <> url
          <> "\u{0000}"
          <> accounts.identity(credentials.value(account)),
        fn() { models(home, account, url) },
        fallback,
      )
    Error(_) -> extension.Local(fallback)
  }
}

fn models(
  home: String,
  account: credentials.Stored(accounts.Credential),
  endpoint: String,
) -> Result(List(String), String) {
  use access <- result.try(accounts.discovery(account, endpoint))
  use #(status, body) <- result.try(http.get(
    openai_catalog.root(access.session.endpoint) <> "/models",
    accounts.headers(access.session.token, False),
    buffered.Timeouts(10_000, 5000),
  ))
  case status {
    200 -> {
      use rows <- result.try(
        json.parse_bits(body, decode.at(["data"], decode.list(decode.dynamic)))
        |> result.replace_error("unexpected /models response shape"),
      )
      let #(selectable, hidden) =
        list.filter_map(rows, model_row)
        |> list.partition(fn(row) { usable_model(row.data) })
      use <- bool.guard(
        selectable == [],
        Error("endpoint listed no chat models"),
      )
      let keys = list.map(selectable, fn(row) { row.key }) |> set.from_list
      let described =
        list.filter(hidden, fn(row) { !set.contains(keys, row.key) })
        |> list.append(selectable)
      save_endpoints(home, access.session.endpoint, listed_endpoints(described))
      save_facts(home, access.session.endpoint, listed_facts(described))
      Ok(
        list.map(selectable, fn(row) { row.id })
        |> list.sort(string.compare)
        |> list.unique,
      )
    }
    401 -> Error("GitHub Copilot refused the credential")
    _ -> Error("endpoint returned HTTP " <> int.to_string(status))
  }
}

/// The endpoints each model is served on, by `wire.served_key`, as the list's
/// `supported_endpoints` give them. A model whose row names none is left out.
fn listed_endpoints(rows: List(ModelRow)) -> Dict(String, List(String)) {
  list.filter_map(rows, fn(row) {
    use endpoints <- result.map(decode.run(
      row.data,
      decode.at(["supported_endpoints"], decode.list(decode.string)),
    ))
    #(row.key, endpoints)
  })
  |> dict.from_list
}

fn save_endpoints(
  home: String,
  api: String,
  endpoints: Dict(String, List(String)),
) -> Nil {
  let text =
    json.dict(endpoints, fn(id) { id }, json.array(_, json.string))
    |> json.to_string
  let _saved =
    albedo_file.write_private(albedo_file.join(home, endpoints_file(api)), <<
      text:utf8,
    >>)
  Nil
}

/// What the last /models fetch from the Copilot API at `api` said each model
/// is served on; empty until one was fetched.
pub fn served_endpoints(
  home: String,
  api: String,
) -> Dict(String, List(String)) {
  albedo_file.read(albedo_file.join(home, endpoints_file(api)))
  |> result.try(fn(bytes) {
    json.parse_bits(
      bytes,
      decode.dict(decode.string, decode.list(decode.string)),
    )
    |> result.replace_error(Nil)
  })
  |> result.unwrap(dict.new())
}

/// One file per Copilot API endpoint, named by a hash of its url.
fn endpoints_file(api: String) -> String {
  "github-copilot-endpoints-"
  <> digest.hex(digest.sha256(<<string.trim(api):utf8>>))
  <> ".json"
}

/// The facts file for `api`, hashed like `endpoints_file`.
fn facts_file(api: String) -> String {
  "github-copilot-facts-v"
  <> int.to_string(facts_version)
  <> "-"
  <> digest.hex(digest.sha256(<<string.trim(api):utf8>>))
  <> ".json"
}

/// What each row states about its model, by `wire.served_key`. Rows that state
/// nothing, or cannot be read, are left out.
fn listed_facts(rows: List(ModelRow)) -> Dict(String, Facts) {
  list.filter_map(rows, listed_facts_row) |> dict.from_list
}

fn listed_facts_row(row: ModelRow) -> Result(#(String, Facts), Nil) {
  let item = row.data
  let context_tokens =
    positive(item, ["capabilities", "limits", "max_context_window_tokens"])
  let prompt_tokens =
    positive(item, ["capabilities", "limits", "max_prompt_tokens"])
  let max_output_tokens =
    positive(item, ["capabilities", "limits", "max_output_tokens"])
  let whole = option.or(context_tokens, prompt_tokens)
  let facts =
    Facts(
      context_tokens: whole,
      default_tokens: default_tokens(item, whole, prompt_tokens),
      max_output_tokens:,
      efforts: texts(item, ["capabilities", "supports", "reasoning_effort"]),
    )
  case facts == Facts(None, None, None, []) {
    True -> Error(Nil)
    False -> Ok(#(row.key, facts))
  }
}

/// The prompt budget of the default price tier, capped at the model's whole
/// window. A session compacts at 80% of that budget, which keeps an ordinary
/// prompt under the tier's limit. Compaction is a target, not a hard limit:
/// Copilot publishes no token count, and a prompt already past the budget is
/// sent as it is. A long-context tier with the same prices returns `None`, and
/// the whole window applies.
fn default_tokens(
  item: Dynamic,
  whole: Option(Int),
  prompt_tokens: Option(Int),
) -> Option(Int) {
  use <- bool.guard(when: !long_context_costs_more(item), return: None)
  let prompt =
    positive(item, ["billing", "token_prices", "default", "max_prompt_tokens"])
    |> option.or(prompt_tokens)
  use prompt <- option.then(prompt)
  Some(case whole {
    Some(whole) -> int.min(prompt, whole)
    None -> prompt
  })
}

/// Whether the card's long-context tier costs more than its default tier,
/// for input or output. A missing tier, or one with the same prices, returns
/// `False`.
fn long_context_costs_more(item: Dynamic) -> Bool {
  let base = ["billing", "token_prices", "default"]
  let long = ["billing", "token_prices", "long_context"]
  more_than(
    price(item, list.append(long, ["input_price"])),
    price(item, list.append(base, ["input_price"])),
  )
  || more_than(
    price(item, list.append(long, ["output_price"])),
    price(item, list.append(base, ["output_price"])),
  )
}

fn more_than(long: Option(Float), base: Option(Float)) -> Bool {
  case long, base {
    Some(long), Some(base) -> long >. base
    _, _ -> False
  }
}

/// A price at `path`, whether the card writes it as an integer or a float.
fn price(item: Dynamic, path: List(String)) -> Option(Float) {
  decode.run(
    item,
    decode.at(
      path,
      decode.one_of(decode.float, [decode.map(decode.int, int.to_float)]),
    ),
  )
  |> option.from_result
}

fn positive(row: Dynamic, path: List(String)) -> Option(Int) {
  case decode.run(row, decode.at(path, decode.int)) {
    Ok(limit) if limit > 0 -> Some(limit)
    _ -> None
  }
}

fn texts(row: Dynamic, path: List(String)) -> List(String) {
  decode.run(row, decode.at(path, decode.list(decode.string)))
  |> result.unwrap([])
}

type ModelRow {
  ModelRow(id: String, key: String, data: Dynamic)
}

fn model_row(data: Dynamic) -> Result(ModelRow, Nil) {
  use id <- result.try(
    decode.run(data, decode.at(["id"], decode.string))
    |> result.replace_error(Nil),
  )
  let key = wire.served_key(id)
  case key {
    "" -> Error(Nil)
    _ -> Ok(ModelRow(id, key, data))
  }
}

fn usable_model(row: Dynamic) -> Bool {
  case decode.run(row, decode.at(["policy", "state"], decode.string)) {
    Ok("disabled") -> False
    _ ->
      case
        decode.run(
          row,
          decode.at(["capabilities", "supports", "tool_calls"], decode.bool),
        )
      {
        Ok(False) -> False
        _ ->
          decode.run(row, decode.at(["model_picker_enabled"], decode.bool))
          != Ok(False)
      }
  }
}

/// What the last /models fetch from `api` said; empty until one ran.
fn saved_facts(home: String, api: String) -> Dict(String, Facts) {
  albedo_file.read(albedo_file.join(home, facts_file(api)))
  |> result.try(fn(bytes) {
    json.parse_bits(bytes, decode.dict(decode.string, facts_decoder()))
    |> result.replace_error(Nil)
  })
  |> result.unwrap(dict.new())
}

fn save_facts(home: String, api: String, facts: Dict(String, Facts)) -> Nil {
  let text =
    json.dict(facts, fn(id) { id }, fn(facts) {
      json.object([
        #("context", json.nullable(facts.context_tokens, json.int)),
        #("default", json.nullable(facts.default_tokens, json.int)),
        #("output", json.nullable(facts.max_output_tokens, json.int)),
        #("efforts", json.array(facts.efforts, json.string)),
      ])
    })
    |> json.to_string
  let _saved =
    albedo_file.write_private(albedo_file.join(home, facts_file(api)), <<
      text:utf8,
    >>)
  Nil
}

fn facts_decoder() -> decode.Decoder(Facts) {
  use context_tokens <- decode.optional_field(
    "context",
    None,
    decode.optional(decode.int),
  )
  use default_tokens <- decode.optional_field(
    "default",
    None,
    decode.optional(decode.int),
  )
  use max_output_tokens <- decode.optional_field(
    "output",
    None,
    decode.optional(decode.int),
  )
  use efforts <- decode.optional_field(
    "efforts",
    [],
    decode.list(decode.string),
  )
  decode.success(Facts(
    context_tokens,
    default_tokens,
    max_output_tokens,
    efforts,
  ))
}
