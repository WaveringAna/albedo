//// Codex model facts as the ChatGPT backend reports them for each signed-in
//// account: which models it offers, their windows, input kinds, and efforts.
//// Nothing here names a model, so a model OpenAI releases to Codex appears as
//// soon as the backend lists it.

import albedo_clock
import albedo_file
import albedo_http/buffered
import albedo_process/once
import gleam/bit_array
import gleam/bool
import gleam/crypto

import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/http
import albedo_sdk/network
import albedo_sdk/network_context
import albedo_sdk/usage_feed/fields as json_fields
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string

/// A refreshed account list is reused this long before the next request.
const max_age_ms = 3_600_000

pub type Model {
  Model(
    slug: String,
    name: String,
    context: Option(Int),
    max_context: Option(Int),
    input: List(String),
    efforts: List(String),
    default_effort: Option(String),
    service_tiers: Option(List(#(String, String))),
    cyber_programs: Option(List(String)),
    visible: Bool,
    priority: Int,
  )
}

type Cache {
  Cache(client_version: String, accounts: dict.Dict(String, List(Model)))
}

pub type Response {
  Response(status: Int, headers: List(#(String, String)), body: BitArray)
}

fn fetch(
  url: String,
  headers: List(#(String, String)),
) -> Result(Response, Nil) {
  case
    http.get_with_headers(
      url,
      [#("user-agent", "albedo"), ..headers],
      buffered.Timeouts(20_000, 10_000),
    )
  {
    Ok(#(status, headers, body)) ->
      case bit_array.byte_size(body) <= 8_388_608 {
        True -> Ok(Response(status, headers, body))
        False -> Error(Nil)
      }
    Error(_) -> Error(Nil)
  }
}

fn write_cache(home: String, encoded: String) -> Result(Nil, String) {
  albedo_file.write_private(albedo_file.join(home, "codex-models.json"), <<
    encoded:utf8,
  >>)
  |> result.replace_error("Codex model cache could not be written")
}

fn read_cache(home: String) -> Result(BitArray, Nil) {
  use content <- result.try(
    albedo_file.read_optional(albedo_file.join(home, "codex-models.json")),
  )
  case content {
    Some(bytes) -> Ok(bytes)
    None -> {
      // Older caches treated UTF-8 filename bytes as Unicode codepoints.
      let legacy_home = legacy_path(<<home:utf8>>)
      use _ <- result.try(case legacy_home == home {
        True -> Error(Nil)
        False -> Ok(Nil)
      })
      use bytes <- result.try(
        albedo_file.read(albedo_file.join(legacy_home, "codex-models.json")),
      )
      use _ <- result.try(
        json.parse_bits(bytes, cache_decoder()) |> result.replace_error(Nil),
      )
      use text <- result.try(bit_array.to_string(bytes))
      let _migrated =
        albedo_file.write_private(albedo_file.join(home, "codex-models.json"), <<
          text:utf8,
        >>)
      Ok(bytes)
    }
  }
}

fn legacy_path(bytes: BitArray) -> String {
  case bytes {
    <<byte, rest:bytes>> ->
      case string.utf_codepoint(byte) {
        Ok(codepoint) ->
          string.from_utf_codepoints([codepoint]) <> legacy_path(rest)
        Error(Nil) -> legacy_path(rest)
      }
    _ -> ""
  }
}

/// Brings one account's list up to date, waiting for the network.
pub fn refresh(
  home: String,
  access: String,
  account: String,
) -> Result(Nil, String) {
  refresh_at(home, access, account, max_age_ms, albedo_clock.system_ms(), fetch)
}

/// Refetches one account's list whatever its age, rechecking the claimed
/// client version too, waiting for the network.
pub fn reload(
  home: String,
  access: String,
  account: String,
) -> Result(Nil, String) {
  refresh_at(home, access, account, 0, albedo_clock.system_ms(), fetch)
}

/// Brings one account's list up to date without waiting.
pub fn refresh_later(home: String, access: String, account: String) -> Nil {
  let now = albedo_clock.system_ms()
  let _started =
    once.new("codex/model_refresh")
    |> once.start(account, fn() {
      let _refreshed =
        network_context.routed(network.Extension("codex"), fn() {
          refresh_at(home, access, account, max_age_ms, now, fetch)
        })
      Nil
    })
  Nil
}

/// Every model the backend lists for any of `accounts`, the signed-in ones
/// by their backend id, by its priority. The cache keeps the list of an
/// account that signed out, which `lookup` still answers from for a session
/// already on one of its models; none of it is offered to pick.
pub fn listed(home: String, accounts: List(String)) -> List(String) {
  models(home, accounts)
  |> list.filter(fn(model) { model.visible })
  |> list.sort(fn(a, b) {
    order.break_tie(
      int.compare(a.priority, b.priority),
      string.compare(a.slug, b.slug),
    )
  })
  |> list.map(fn(model) { model.slug })
}

/// What the backend reports about one model, hidden ones included: a session
/// may already use a model the list no longer shows.
pub fn lookup(
  home: String,
  endpoint: String,
  model: String,
) -> Option(extension.ModelInfo) {
  use cached <- option.then(cache(home) |> option.from_result)
  use found <- option.then(
    cached.accounts
    |> dict.values
    |> list.flatten
    |> list.find(fn(item) { item.slug == model })
    |> option.from_result,
  )
  Some(
    extension.ModelInfo(
      ..extension.blank_model(found.slug, "codex"),
      display_name: Some(found.name),
      context_tokens: found.context,
      max_context_tokens: case found.context, found.max_context {
        Some(context), Some(max) if max > context -> Some(max)
        None, Some(max) -> Some(max)
        _, _ -> None
      },
      input_modalities: found.input,
      endpoint: Some(endpoint),
      source: "Codex models endpoint for the signed-in ChatGPT accounts"
        <> case cached.client_version {
          "" -> ""
          version -> " (client " <> version <> ")"
        },
      efforts: types.parse_efforts(found.efforts),
    )
    |> extension.with_albedo_default,
  )
}

/// Checks only one account's freshly refreshed backend model metadata. This is
/// intentionally independent of the merged picker list, which spans accounts.
pub fn fast_mode(
  home: String,
  access: String,
  account: String,
  model: String,
) -> extension.FastMode {
  case refresh(home, access, account) {
    Error(reason) ->
      extension.FastUnknown(
        "could not verify fast mode for this ChatGPT account: " <> reason,
      )
    Ok(Nil) -> account_fast_mode(home, account, model)
  }
}

fn account_fast_mode(
  home: String,
  account: String,
  model: String,
) -> extension.FastMode {
  case resolve_account_fast_mode(home, account, model) {
    Ok(mode) | Error(mode) -> mode
  }
}

fn resolve_account_fast_mode(
  home: String,
  account: String,
  model: String,
) -> Result(extension.FastMode, extension.FastMode) {
  use Cache(_, accounts) <- result.try(
    cache(home)
    |> result.replace_error(extension.FastUnknown(
      "Codex model metadata is unavailable",
    )),
  )
  use models <- result.try(
    dict.get(accounts, account)
    |> result.replace_error(extension.FastUnknown(
      "this ChatGPT account has no verified model metadata",
    )),
  )
  use found <- result.try(
    list.find(models, fn(candidate) { candidate.slug == model })
    |> result.replace_error(extension.FastUnknown(
      "model is not listed in this ChatGPT account's current catalog",
    )),
  )
  use tiers <- result.try(option.to_result(
    found.service_tiers,
    extension.FastUnknown(
      "this ChatGPT account's model catalog predates service-tier metadata",
    ),
  ))
  use tier <- result.try(
    list.find(tiers, fn(tier) { string.lowercase(tier.1) == "fast" })
    |> result.replace_error(extension.FastUnavailable(
      "this model's current ChatGPT account catalog does not advertise a fast service tier",
    )),
  )
  use <- bool.guard(
    when: !safe_tier_id(tier.0),
    return: Ok(extension.FastUnknown(
      "the ChatGPT catalog returned an unsafe service-tier identifier",
    )),
  )
  Ok(extension.FastAvailable(
    mode: tier.0,
    source: "fresh Codex model catalog for selected ChatGPT account",
  ))
}

/// Scripted transport seam for account/bearer capability regressions.
pub fn blue_models_at(
  home: String,
  access: String,
  account: String,
  now: Int,
  get: fn(String, List(#(String, String))) -> Result(Response, Nil),
) -> Result(List(String), String) {
  use _ <- result.try(refresh_at(home, access, account, max_age_ms, now, get))
  blue_models_from_cache(home, access, account, now, get, None, False)
}

pub fn blue_model(
  home: String,
  access: String,
  account: String,
  model: String,
) -> Result(Bool, String) {
  blue_model_at(home, access, account, model, albedo_clock.system_ms(), fetch)
}

/// The same per-attempt capability path with an injected clock and transport.
pub fn blue_model_at(
  home: String,
  access: String,
  account: String,
  model: String,
  now: Int,
  get: fn(String, List(#(String, String))) -> Result(Response, Nil),
) -> Result(Bool, String) {
  use _ <- result.try(refresh_at(home, access, account, max_age_ms, now, get))
  blue_models_from_cache(home, access, account, now, get, Some(model), False)
  |> result.map(fn(models) { list.contains(models, model) })
}

/// A single account/bearer snapshot for model lists. Missing legacy metadata
/// stays unknown after one forced authenticated refresh, not unsupported.
pub fn blue_statuses_at(
  home: String,
  access: String,
  account: String,
  now: Int,
  get: fn(String, List(#(String, String))) -> Result(Response, Nil),
) -> Result(List(#(String, Option(Bool))), String) {
  use _ <- result.try(refresh_at(home, access, account, max_age_ms, now, get))
  use rows <- result.try(verified_models(home, access, account))
  let checked = rows
  let rows = case
    list.any(checked, fn(model) { model.cyber_programs == None })
  {
    False -> Ok(checked)
    True ->
      case refresh_with(home, access, account, max_age_ms, now, get, True) {
        Ok(_) -> verified_models(home, access, account)
        // A stale/missing legacy row does not invalidate known metadata from
        // this verified bearer. Its own status remains unknown (None).
        Error(_) -> Ok(checked)
      }
  }
  use rows <- result.try(rows)
  Ok(
    list.map(rows, fn(model) {
      #(
        model.slug,
        option.map(model.cyber_programs, fn(programs) {
          list.contains(programs, "daybreak_blue")
        }),
      )
    }),
  )
}

pub fn blue_statuses(
  home: String,
  access: String,
  account: String,
) -> Result(List(#(String, Option(Bool))), String) {
  blue_statuses_at(home, access, account, albedo_clock.system_ms(), fetch)
}

fn verified_models(
  home: String,
  access: String,
  account: String,
) -> Result(List(Model), String) {
  use bytes <- result.try(
    read_cache(home)
    |> result.replace_error("Codex model metadata is unavailable"),
  )
  use fields <- result.try(
    json.parse_bits(bytes, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error("Codex model metadata is invalid"),
  )
  use accounts <- result.try(
    dict.get(fields, "accounts")
    |> result.replace_error("ChatGPT account metadata is unavailable")
    |> result.try(fn(raw) {
      decode.run(raw, decode.dict(decode.string, decode.dynamic))
      |> result.replace_error("ChatGPT account metadata is invalid")
    }),
  )
  use raw <- result.try(
    dict.get(accounts, account)
    |> result.replace_error(
      "this ChatGPT account has no verified model metadata",
    ),
  )
  use entry <- result.try(
    decode.run(raw, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error("ChatGPT account metadata is invalid"),
  )
  use _ <- result.try(
    case json_fields.value(entry, "accessHash") == access_hash(access) {
      True -> Ok(Nil)
      False ->
        Error("ChatGPT account bearer changed during capability verification")
    },
  )
  use rows <- result.try(
    dict.get(entry, "models")
    |> result.replace_error("ChatGPT account model metadata is unavailable")
    |> result.try(fn(raw) {
      decode.run(raw, decode.list(model_decoder()))
      |> result.replace_error("ChatGPT account model metadata is invalid")
    }),
  )
  Ok(rows)
}

fn blue_models_from_cache(
  home: String,
  access: String,
  account: String,
  now: Int,
  get: fn(String, List(#(String, String))) -> Result(Response, Nil),
  selected: Option(String),
  retried: Bool,
) -> Result(List(String), String) {
  use rows <- result.try(verified_models(home, access, account))
  let checked = case selected {
    Some(slug) -> list.filter(rows, fn(model) { model.slug == slug })
    None -> list.filter(rows, fn(model) { model.visible })
  }
  let missing = list.any(checked, fn(model) { model.cyber_programs == None })
  let unverified =
    selected != None
    || list.all(checked, fn(model) { model.cyber_programs == None })
  case missing, retried {
    True, False -> {
      use _ <- result.try(refresh_with(
        home,
        access,
        account,
        max_age_ms,
        now,
        get,
        True,
      ))
      blue_models_from_cache(home, access, account, now, get, selected, True)
    }
    True, True if unverified ->
      Error("ChatGPT account catalog does not advertise cyber-access metadata")
    _, _ ->
      Ok(
        checked
        |> list.filter(fn(model) {
          { selected != None || model.visible }
          && list.contains(
            option.unwrap(model.cyber_programs, []),
            "daybreak_blue",
          )
        })
        |> list.map(fn(model) { model.slug }),
      )
  }
}

/// The hash an entry stores of the token that fetched it: an entry stored
/// under another token is refetched.
pub fn access_hash(access: String) -> String {
  crypto.hash(crypto.Sha256, bit_array.from_string(access))
  |> bit_array.base16_encode
}

/// Every account's models, the first account's first, each slug once.
fn models(home: String, signed_in: List(String)) -> List(Model) {
  case cache(home) {
    Ok(Cache(_, accounts)) ->
      dict.take(accounts, signed_in) |> dict.values |> unique_models
    Error(_) -> []
  }
}

fn safe_tier_id(id: String) -> Bool {
  id != ""
  && string.to_graphemes(id)
  |> list.all(fn(character) {
    string.contains(
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-",
      character,
    )
  })
}

fn unique_models(accounts: List(List(Model))) -> List(Model) {
  list.fold(list.flatten(accounts), #([], []), fn(state, model) {
    case list.contains(state.1, model.slug) {
      True -> state
      False -> #([model, ..state.0], [model.slug, ..state.1])
    }
  }).0
  |> list.reverse
}

fn cache(home: String) -> Result(Cache, Nil) {
  use bytes <- result.try(read_cache(home))
  json.parse_bits(bytes, cache_decoder()) |> result.replace_error(Nil)
}

fn cache_decoder() -> decode.Decoder(Cache) {
  use version <- decode.optional_field("clientVersion", "", decode.string)
  use accounts <- decode.optional_field(
    "accounts",
    dict.new(),
    decode.dict(decode.string, {
      use models <- decode.optional_field(
        "models",
        [],
        decode.list(model_decoder()),
      )
      decode.success(models)
    }),
  )
  decode.success(Cache(version, accounts))
}

fn service_tier_decoder() -> decode.Decoder(#(String, String)) {
  use id <- decode.field("id", decode.string)
  use name <- decode.optional_field("name", id, decode.string)
  decode.success(#(id, name))
}

fn model_decoder() -> decode.Decoder(Model) {
  use slug <- decode.field("slug", decode.string)
  use name <- decode.optional_field("name", slug, decode.string)
  use context <- decode.optional_field(
    "context",
    None,
    decode.optional(decode.int),
  )
  use max_context <- decode.optional_field(
    "maxContext",
    None,
    decode.optional(decode.int),
  )
  use input <- decode.optional_field("input", [], decode.list(decode.string))
  use efforts <- decode.optional_field(
    "efforts",
    [],
    decode.list(decode.string),
  )
  use default_effort <- decode.optional_field(
    "default_effort",
    None,
    decode.optional(decode.string),
  )
  use service_tiers <- decode.optional_field(
    "service_tiers",
    None,
    decode.one_of(decode.optional(decode.list(service_tier_decoder())), or: [
      decode.success(None),
    ]),
  )
  use cyber_programs <- decode.optional_field(
    "cyber_programs",
    None,
    decode.optional(decode.list(decode.string)),
  )
  use visible <- decode.optional_field("visible", True, decode.bool)
  use priority <- decode.optional_field("priority", 1_000_000, decode.int)
  decode.success(Model(
    slug,
    name,
    context,
    max_context,
    input,
    usable_efforts(efforts),
    validated_default(default_effort, usable_efforts(efforts)),
    service_tiers,
    cyber_programs,
    visible,
    priority,
  ))
}

/// The backend advertises "ultra" as a virtual tier, not a requestable effort.
fn usable_efforts(efforts: List(String)) -> List(String) {
  list.filter(efforts, fn(effort) { effort != "ultra" })
}

const models_url = "https://chatgpt.com/backend-api/codex/models"

const version_url = "https://registry.npmjs.org/@openai/codex/latest"

const fallback_version = "0.157.1"

const version_max_age_ms = 86_400_000

/// Refresh with a supplied clock and transport; storage is the real cache file.
/// Untouched account payloads remain opaque, unlike presentation decoding.
pub fn refresh_at(
  home: String,
  access: String,
  account: String,
  max_age_ms: Int,
  now: Int,
  get: fn(String, List(#(String, String))) -> Result(Response, Nil),
) -> Result(Nil, String) {
  refresh_with(home, access, account, max_age_ms, now, get, False)
}

fn refresh_with(
  home: String,
  access: String,
  account: String,
  max_age_ms: Int,
  now: Int,
  get: fn(String, List(#(String, String))) -> Result(Response, Nil),
  force: Bool,
) -> Result(Nil, String) {
  let cached = read_cached_dict(home)
  use accounts <- result.try(cached_object(cached, "accounts"))
  use entry <- result.try(cached_object(accounts, account))
  use _ <- result.try(validate_metadata(cached, entry))
  let #(version, updated) = check_version(cached, max_age_ms, now, get)
  let matches_identity = entry_matches_identity(entry, version, access)
  use <- bool.guard(
    when: !force
      && matches_identity
      && now
      - option.unwrap(json_fields.read(entry, "fetchedAt", decode.int), 0)
      < max_age_ms,
    return: Ok(Nil),
  )
  use etag <- result.try(cached_etag(entry, matches_identity, force))
  let headers = refresh_headers(access, account, version, etag)
  case
    fetch_models(
      get(models_url <> "?client_version=" <> version, headers),
      entry,
    )
  {
    Ok(selected) -> {
      let selected =
        selected
        |> dict.insert("fetchedAt", json.int(now))
        |> dict.insert("clientVersion", json.string(version))
        |> dict.insert("accessHash", json.string(access_hash(access)))
      let accounts =
        encode_fields(accounts)
        |> dict.insert(account, encode_object(selected))
      updated
      |> dict.insert("accounts", encode_object(accounts))
      |> save(home, _)
    }
    Error(reason) -> {
      let _saved = save(home, updated)
      Error(reason)
    }
  }
}

fn read_cached_dict(home: String) -> dict.Dict(String, Dynamic) {
  case read_cache(home) {
    Ok(bytes) ->
      json.parse_bits(bytes, decode.dict(decode.string, decode.dynamic))
      |> result.unwrap(dict.new())
    Error(_) -> dict.new()
  }
}

fn entry_matches_identity(
  entry: dict.Dict(String, Dynamic),
  version: String,
  access: String,
) -> Bool {
  json_fields.value(entry, "clientVersion") == version
  && json_fields.value(entry, "accessHash") == access_hash(access)
}

fn cached_etag(
  entry: dict.Dict(String, Dynamic),
  matches_identity: Bool,
  force: Bool,
) -> Result(String, String) {
  use <- bool.guard(when: force || !matches_identity, return: Ok(""))
  case dict.get(entry, "etag") {
    Error(_) -> Ok("")
    Ok(raw) ->
      decode.run(raw, decode.string)
      |> result.replace_error("Codex model list could not be refreshed")
  }
}

fn refresh_headers(
  access: String,
  account: String,
  version: String,
  etag: String,
) -> List(#(String, String)) {
  let headers = [
    #("authorization", "Bearer " <> access),
    #("chatgpt-account-id", account),
    #("originator", "albedo"),
    #("version", version),
    #("accept", "application/json"),
  ]
  case etag {
    "" -> headers
    _ -> list.append(headers, [#("if-none-match", etag)])
  }
}

fn cached_object(
  fields: dict.Dict(String, dynamic.Dynamic),
  key: String,
) -> Result(dict.Dict(String, dynamic.Dynamic), String) {
  case dict.get(fields, key) {
    Ok(raw) ->
      decode.run(raw, decode.dict(decode.string, decode.dynamic))
      |> result.replace_error("Codex model list could not be refreshed")
    Error(_) -> Ok(dict.new())
  }
}

fn encode_fields(
  fields: dict.Dict(String, Dynamic),
) -> dict.Dict(String, json.Json) {
  dict.map_values(fields, fn(_, raw) { types.encode_value(raw) })
}

fn encode_object(fields: dict.Dict(String, json.Json)) -> json.Json {
  json.object(dict.to_list(fields))
}

fn save(
  home: String,
  fields: dict.Dict(String, json.Json),
) -> Result(Nil, String) {
  write_cache(home, json.to_string(encode_object(fields)))
}

fn check_version(
  cached: dict.Dict(String, Dynamic),
  max_age_ms: Int,
  now: Int,
  get: fn(String, List(#(String, String))) -> Result(Response, Nil),
) -> #(String, dict.Dict(String, json.Json)) {
  let version = json_fields.value(cached, "clientVersion")
  let checked =
    option.unwrap(json_fields.read(cached, "versionCheckedAt", decode.int), 0)
  let encoded = encode_fields(cached)
  use <- bool.guard(
    when: version != ""
      && now - checked < int.min(max_age_ms, version_max_age_ms),
    return: #(version, encoded),
  )
  case fetch_client_version(get) {
    Ok(new_version) -> #(
      new_version,
      encoded
        |> dict.insert("clientVersion", json.string(new_version))
        |> dict.insert("versionCheckedAt", json.int(now)),
    )
    Error(Nil) -> #(
      case version {
        "" -> fallback_version
        _ -> version
      },
      encoded,
    )
  }
}

fn fetch_client_version(
  get: fn(String, List(#(String, String))) -> Result(Response, Nil),
) -> Result(String, Nil) {
  case get(version_url, [#("accept", "application/json")]) {
    Ok(Response(200, _, body)) -> {
      use version <- result.try(
        json.parse_bits(body, {
          use version <- decode.field("version", decode.string)
          decode.success(version)
        })
        |> result.replace_error(Nil),
      )
      use <- bool.guard(when: !valid_version(version), return: Error(Nil))
      Ok(version)
    }
    _ -> Error(Nil)
  }
}

fn valid_version(version: String) -> Bool {
  let parts = string.split(version, ".")
  list.length(parts) == 3
  && list.all(parts, fn(part) {
    part != ""
    && list.all(string.to_graphemes(part), fn(char) {
      list.contains(["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"], char)
    })
  })
}

fn fetch_models(
  response: Result(Response, Nil),
  entry: dict.Dict(String, Dynamic),
) -> Result(dict.Dict(String, json.Json), String) {
  case response {
    Ok(Response(304, _, _)) -> Ok(encode_fields(entry))
    Ok(Response(200, headers, body)) -> {
      use rows <- result.try(
        json.parse_bits(body, {
          use rows <- decode.field("models", decode.list(decode.dynamic))
          decode.success(rows)
        })
        |> result.replace_error("Codex model list is not valid"),
      )
      let etag =
        headers
        |> list.find(fn(header) { header.0 == "etag" })
        |> result.map(fn(header) { header.1 })
        |> result.unwrap("")
      Ok(
        dict.from_list([
          #("etag", json.string(etag)),
          #("models", json.array(normalize(rows), encode_model)),
        ]),
      )
    }
    Ok(Response(status, _, _)) ->
      Error("Codex model list returned HTTP " <> int.to_string(status))
    Error(_) -> Error("Codex model list request failed")
  }
}

/// Accept valid identities while treating optional upstream facts independently.
pub fn normalize(rows: List(Dynamic)) -> List(Model) {
  list.filter_map(rows, normalize_row)
}

fn normalize_row(raw: Dynamic) -> Result(Model, Nil) {
  use fields <- result.try(
    decode.run(raw, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error(Nil),
  )
  let slug = json_fields.value(fields, "slug")
  use <- bool.guard(when: slug == "", return: Error(Nil))
  let name = option.unwrap(json_fields.text(fields, "display_name"), slug)
  let input =
    json_fields.items(fields, "input_modalities")
    |> list.filter_map(fn(item) { decode.run(item, decode.string) })
  let efforts =
    json_fields.items(fields, "supported_reasoning_levels")
    |> list.filter_map(fn(item) {
      decode.run(item, {
        use effort <- decode.field("effort", decode.string)
        decode.success(effort)
      })
    })
  let service_tiers =
    dict.get(fields, "service_tiers")
    |> result.try(fn(raw_tiers) {
      decode.run(raw_tiers, decode.list(service_tier_decoder()))
      |> result.replace_error(Nil)
    })
    |> option.from_result
  let cyber_programs =
    dict.get(fields, "available_access_programs")
    |> result.try(fn(raw_programs) {
      decode.run(raw_programs, {
        use cyber <- decode.field("cyber", decode.list(decode.string))
        decode.success(cyber)
      })
      |> result.replace_error(Nil)
    })
    |> option.from_result
  Ok(Model(
    slug,
    case name {
      "" -> slug
      _ -> name
    },
    option.then(
      json_fields.read(fields, "context_window", decode.int),
      positive,
    ),
    option.then(
      json_fields.read(fields, "max_context_window", decode.int),
      positive,
    ),
    input,
    usable_efforts(efforts),
    validated_default(
      json_fields.text(fields, "default_reasoning_level"),
      usable_efforts(efforts),
    ),
    service_tiers,
    cyber_programs,
    case dict.get(fields, "visibility") {
      Error(_) -> True
      Ok(raw_visibility) ->
        decode.run(raw_visibility, decode.string) == Ok("list")
    },
    option.unwrap(json_fields.read(fields, "priority", decode.int), 1_000_000),
  ))
}

fn positive(value: Int) -> Option(Int) {
  use <- bool.guard(when: value <= 0, return: None)
  Some(value)
}

fn encode_model(model: Model) -> json.Json {
  let fields = [
    #("slug", json.string(model.slug)),
    #("name", json.string(model.name)),
    #("context", json.nullable(model.context, json.int)),
    #("maxContext", json.nullable(model.max_context, json.int)),
    #("input", json.array(model.input, json.string)),
    #("efforts", json.array(model.efforts, json.string)),
    #("default_effort", json.nullable(model.default_effort, json.string)),
    #("visible", json.bool(model.visible)),
    #("priority", json.int(model.priority)),
  ]
  let fields = case model.cyber_programs {
    None -> fields
    Some(programs) -> [
      #("cyber_programs", json.array(programs, json.string)),
      ..fields
    ]
  }
  let fields = case model.service_tiers {
    None -> fields
    Some(tiers) -> [
      #(
        "service_tiers",
        json.array(tiers, fn(tier) {
          json.object([
            #("id", json.string(tier.0)),
            #("name", json.string(tier.1)),
          ])
        }),
      ),
      ..fields
    ]
  }
  json.object(fields)
}

fn validate_metadata(
  cached: dict.Dict(String, Dynamic),
  entry: dict.Dict(String, Dynamic),
) -> Result(Nil, String) {
  let checks = [
    #(cached, "clientVersion", decode.string |> decode.map(fn(_) { Nil })),
    #(cached, "versionCheckedAt", decode.int |> decode.map(fn(_) { Nil })),
    #(entry, "clientVersion", decode.string |> decode.map(fn(_) { Nil })),
    #(entry, "accessHash", decode.string |> decode.map(fn(_) { Nil })),
    #(entry, "fetchedAt", decode.int |> decode.map(fn(_) { Nil })),
  ]
  list.try_each(checks, fn(check) {
    case dict.get(check.0, check.1) {
      Error(_) -> Ok(Nil)
      Ok(raw) ->
        decode.run(raw, check.2)
        |> result.replace_error("Codex model list could not be refreshed")
    }
  })
}

fn validated_default(
  default: Option(String),
  efforts: List(String),
) -> Option(String) {
  option.then(default, fn(level) {
    case list.contains(efforts, level) {
      True -> Some(level)
      False -> None
    }
  })
}
