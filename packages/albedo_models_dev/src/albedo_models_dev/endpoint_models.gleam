//// The models an OpenAI-compatible endpoint lists at its own `/models`, for
//// the providers whose person names the endpoint: the ids it serves, and
//// what it says each one reads, the reasoning efforts it takes, and the
//// window and output limit it states. The facts are saved beside the list,
//// so a lookup needs no network.

import albedo_bytes/digest
import albedo_file
import albedo_model as types
import albedo_models_dev as models
import albedo_openai/catalog
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/model_lists
import albedo_sdk/settings
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The chat models `endpoint` lists for `key`, sorted, with what it says
/// about them saved for `lookup`. `agent` is the user agent that asks.
pub fn list(
  home: String,
  endpoint: String,
  key: String,
  agent: String,
) -> Result(List(String), String) {
  list_with_agents(home, endpoint, key, agent, None)
}

pub fn list_with_agents(
  home: String,
  endpoint: String,
  key: String,
  agent: String,
  accepts: Option(fn(String) -> Bool),
) -> Result(List(String), String) {
  let endpoint = catalog.root(endpoint)
  use <- bool.guard(endpoint == "", Error("no endpoint"))
  use #(status, body) <- result.try(model_lists.fetch(
    endpoint,
    key,
    agent,
    45_000,
  ))
  use <- bool.guard(
    status != 200,
    Error("endpoint returned HTTP " <> int.to_string(status)),
  )
  listed(home, endpoint, body, accepts)
}

pub fn listed(
  home: String,
  endpoint: String,
  body: BitArray,
  accepts: Option(fn(String) -> Bool),
) -> Result(List(String), String) {
  let produces = catalog.output_modalities(body)
  use ids <- result.map(catalog.ids(body, is_chat_model(_, produces)))
  let agents = case accepts {
    None -> []
    Some(accepts) -> {
      json.parse_bits(body, decode.at(["acp"], decode.list(decode.dynamic)))
      |> result.unwrap([])
      |> list.filter_map(decode.run(_, agent_decoder()))
      |> list.filter(fn(agent) { accepts(agent.id) })
    }
  }
  save_facts(
    home,
    endpoint,
    list.append(
      catalog.input_modalities(body),
      list.map(agents, fn(agent) { #(agent.id, agent.inputs) }),
    ),
    list.append(
      catalog.efforts(body),
      list.map(agents, fn(agent) { #(agent.id, agent.efforts) }),
    ),
    catalog.limits(body),
  )
  case accepts {
    None -> ids
    Some(_) ->
      list.filter(ids, fn(id) { !string.starts_with(id, "acp:") })
      |> list.append(list.map(agents, fn(agent) { agent.id }))
      |> list.sort(string.compare)
      |> list.unique
  }
}

type Agent {
  Agent(id: String, inputs: List(String), efforts: List(String))
}

fn agent_decoder() -> decode.Decoder(Agent) {
  use id <- decode.field("id", decode.string)
  use inputs <- decode.optional_field(
    "architecture",
    [],
    decode.at(["input_modalities"], decode.list(decode.string)),
  )
  use efforts <- decode.optional_field(
    "efforts",
    [],
    decode.list(decode.string),
  )
  decode.success(Agent(id, inputs, efforts))
}

/// The key to ask `endpoint` for its models with, among those kept for the
/// provider extension `store`: a profile's own, a saved account's, or one
/// from the environment. Empty when none is for this endpoint. Discovery
/// never selects a session's account.
pub fn discovery_key(
  home: String,
  store: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> String {
  let profiles =
    credentials.profiles(home).entries
    |> list.filter(fn(profile) {
      profile.provider == store
      && catalog.root(profile.endpoint) == endpoint
      && profile.key != ""
    })
    |> list.map(fn(profile) { profile.key })
  let saved =
    credentials.keys(home, store)
    |> list.filter(fn(key) {
      case key.endpoint {
        Some(own) -> catalog.root(own) == endpoint
        _ -> False
      }
    })
    |> list.map(fn(key) { key.value })
  list.flatten([
    profiles,
    saved,
    key_accounts.environment_keys(home, store, endpoint, keys),
  ])
  |> list.first
  |> result.unwrap("")
}

/// What the endpoint's own /models list says about one model: the input
/// modalities it reads, the reasoning effort names it takes, and the context
/// window and output limit it states.
pub type ModelFact {
  ModelFact(
    modalities: List(String),
    efforts: List(String),
    context_tokens: Option(Int),
    max_output_tokens: Option(Int),
  )
}

/// What the endpoint's own /models list says about a model, saved when the
/// list is fetched; a text-only model then gets no images, and a stated
/// window or output limit overrides models.dev's. Other facts come from
/// models.dev as before.
pub fn lookup(
  provider: String,
  model: String,
  endpoint: Option(String),
) -> Option(extension.ModelInfo) {
  use url <- option.then(endpoint)
  use saved <- option.then(read_facts(settings.home(), url))
  use facts <- option.then(dict.get(saved, model) |> option.from_result)
  Some(models.complete_model(
    extension.ModelInfo(
      ..extension.blank_model(model, provider),
      context_tokens: facts.context_tokens,
      max_context_tokens: facts.context_tokens,
      max_output_tokens: facts.max_output_tokens,
      input_modalities: facts.modalities,
      efforts: types.parse_efforts(facts.efforts),
      endpoint: Some(url),
      source: "the endpoint's /models list",
    ),
    Some(url),
  ))
}

/// The saved facts for `endpoint`, keyed by model id. Older files hold a
/// bare modality list per model, which still loads with no efforts.
pub fn read_facts(
  home: String,
  endpoint: String,
) -> Option(dict.Dict(String, ModelFact)) {
  albedo_file.read(albedo_file.join(home, facts_file(endpoint)))
  |> result.try(fn(bytes) {
    json.parse_bits(bytes, facts_decoder()) |> result.replace_error(Nil)
  })
  |> option.from_result
}

pub fn save_facts(
  home: String,
  endpoint: String,
  modalities: List(#(String, List(String))),
  efforts: List(#(String, List(String))),
  limits: List(#(String, catalog.Limit)),
) -> Nil {
  let path = albedo_file.join(home, facts_file(endpoint))
  let text = facts_json(modalities, efforts, limits) |> json.to_string
  let _saved = albedo_file.write_private(path, <<text:utf8>>)
  Nil
}

fn facts_decoder() -> decode.Decoder(dict.Dict(String, ModelFact)) {
  decode.dict(
    decode.string,
    decode.one_of(model_fact_decoder(), [
      decode.map(decode.list(decode.string), fn(modalities) {
        ModelFact(
          modalities: modalities,
          efforts: [],
          context_tokens: None,
          max_output_tokens: None,
        )
      }),
    ]),
  )
}

fn model_fact_decoder() -> decode.Decoder(ModelFact) {
  use modalities <- decode.field("modalities", decode.list(decode.string))
  use efforts <- decode.field("efforts", decode.list(decode.string))
  use context_tokens <- decode.optional_field(
    "context_tokens",
    None,
    decode.optional(decode.int),
  )
  use max_output_tokens <- decode.optional_field(
    "max_output_tokens",
    None,
    decode.optional(decode.int),
  )
  decode.success(ModelFact(
    modalities: modalities,
    efforts: efforts,
    context_tokens: context_tokens,
    max_output_tokens: max_output_tokens,
  ))
}

fn facts_json(
  modalities: List(#(String, List(String))),
  efforts: List(#(String, List(String))),
  limits: List(#(String, catalog.Limit)),
) -> json.Json {
  let modalities = dict.from_list(modalities)
  let efforts = dict.from_list(efforts)
  let limits = dict.from_list(limits)
  let ids =
    list.flatten([
      dict.keys(modalities),
      dict.keys(efforts),
      dict.keys(limits),
    ])
    |> list.unique
    |> list.sort(string.compare)
  json.object(
    list.map(ids, fn(id) {
      let #(context_tokens, max_output_tokens) = case dict.get(limits, id) {
        Ok(limit) -> #(limit.context, limit.output)
        Error(Nil) -> #(None, None)
      }
      #(
        id,
        json.object([
          #(
            "modalities",
            json.array(
              dict.get(modalities, id) |> result.unwrap([]),
              json.string,
            ),
          ),
          #(
            "efforts",
            json.array(dict.get(efforts, id) |> result.unwrap([]), json.string),
          ),
          #("context_tokens", json.nullable(context_tokens, json.int)),
          #("max_output_tokens", json.nullable(max_output_tokens, json.int)),
        ]),
      )
    }),
  )
}

/// One file per endpoint, named by a hash of its root url. The prefix stays
/// `openai-modalities-` so endpoints fetched before efforts existed keep
/// their saved modalities.
pub fn facts_file(endpoint: String) -> String {
  let id = digest.hex(digest.sha256(<<catalog.root(endpoint):utf8>>))
  "openai-modalities-" <> id <> ".json"
}

// Keep non-chat entitlements out of every compatible endpoint's picker: a
// model that lists its outputs is a chat model when it produces text, and the
// id name filter judges only the models whose row lists none.
pub fn is_chat_model(
  id: String,
  produces: List(#(String, List(String))),
) -> Bool {
  id != "auto"
  && case list.key_find(produces, id) {
    Ok(outputs) -> list.contains(outputs, "text")
    Error(Nil) ->
      !list.any(
        ["audio", "tts", "realtime", "image", "wan", "asr", "livetranslate"],
        fn(marker) { string.contains(string.lowercase(id), marker) },
      )
  }
}
