//// The one profile and model that embeds text. There is no fallback: vectors of
//// two models do not compare, so without it text is matched by words.

import albedo_ext_ask/vector
import albedo_ext_ask/vectors.{type Model, Model}
import albedo_sdk/client_api
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/retrieval
import albedo_sdk/settings
import gleam/bool
import gleam/dynamic/decode
import gleam/http.{Get, Post}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

pub const collection = "/extensions/ask/embeddings"

pub type Embed =
  fn(retrieval.Texts) -> Result(List(retrieval.Vector), String)

/// What was chosen, None to match by words.
pub fn picked() -> Result(Option(Model), String) {
  settings.load_section(section())
}

/// How to embed with `model`, unless its profile is gone.
pub fn embedder(
  embedders: List(retrieval.Embedder),
  model: Model,
) -> Result(Embed, String) {
  list.find(embedders, fn(embedder) { embedder.profile == model.profile })
  |> result.map(fn(embedder) { embedder.embed(model.name, _) })
  |> result.replace_error(
    "no profile called " <> model.profile <> " embeds text",
  )
}

fn section() -> settings.Section(Option(Model)) {
  settings.section(
    "ask",
    "Ask",
    settings.Tools,
    [],
    decode.optional_field(
      "embeddings",
      None,
      decode.optional({
        use profile <- decode.field("profile", decode.string)
        use model <- decode.field("model", decode.string)
        decode.success(Model(profile, model))
      }),
      decode.success,
    ),
    Ok,
  )
}

fn save(
  change: fn(Option(Model)) -> Option(Model),
) -> Result(Option(Model), String) {
  settings.update(section(), encode, fn(prior) { Ok(change(prior)) })
}

fn encode(pick: Option(Model)) -> List(settings.Edit) {
  case pick {
    None -> [settings.Remove("embeddings")]
    Some(Model(profile, model)) -> [
      settings.Set(
        "embeddings",
        json.object([
          #("profile", json.string(profile)),
          #("model", json.string(model)),
        ]),
      ),
    ]
  }
}

pub fn dispatch(
  daemon: extension.Daemon,
  changed: fn() -> Nil,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use finders <- result.try(daemon.finders() |> result.map_error(unavailable))
  let embedders = finders.embedders
  case req.method, path {
    Get, [] -> show(embedders)
    Post, [profile] -> choose(daemon, changed, embedders, profile, req)
    _, [] -> Ok(api.method_not_allowed([Get], "unsupported embeddings method"))
    _, [_] ->
      Ok(api.method_not_allowed([Post], "unsupported embeddings method"))
    _, _ ->
      Error(api.Failure(404, "not_found", "embeddings resource not found"))
  }
}

fn unavailable(reason: String) -> api.Failure {
  api.Failure(503, "settings_failed", reason)
}

fn show(
  embedders: List(retrieval.Embedder),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use pick <- result.try(picked() |> result.map_error(unavailable))
  let profiles = profiles(embedders, pick)
  use page <- result.map(
    page(profiles, pick)
    |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
  )
  api.reply(
    200,
    json.object([
      #("items", json.array(profiles, resource(_, pick))),
      #("next", json.null()),
      #("page", page),
    ]),
  )
}

fn choose(
  daemon: extension.Daemon,
  changed: fn() -> Nil,
  embedders: List(retrieval.Embedder),
  profile: String,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use model <- result.try(
    api.body(req, ["model"], {
      use model <- decode.field("model", decode.optional(decode.string))
      decode.success(option.map(model, string.trim))
    }),
  )
  use change <- result.try(case model {
    None -> Ok(cleared(_, profile))
    Some(model) ->
      tried(embedders, Model(profile, model))
      |> result.map(fn(pick) { fn(_) { Some(pick) } })
  })
  use pick <- result.map(save(change) |> result.map_error(unavailable))
  changed()
  daemon.invalidate([collection], [], True)
  api.reply(200, json.object([#("resource", resource(profile, pick))]))
}

/// `pick` once it has embedded a word, so a model the profile does not serve
/// is refused when it is chosen.
fn tried(
  embedders: List(retrieval.Embedder),
  pick: Model,
) -> Result(Model, api.Failure) {
  use <- bool.guard(
    pick.name == "",
    Error(api.invalid("name the model that embeds")),
  )
  use embed <- result.try(
    embedder(embedders, pick)
    |> result.map_error(api.Failure(404, "not_found", _)),
  )
  embed(retrieval.Texts(retrieval.Query, vector.numbers, ["albedo"]))
  |> result.replace(pick)
  |> result.map_error(fn(reason) {
    api.Failure(
      422,
      "embedding_failed",
      pick.name <> " did not embed: " <> reason,
    )
  })
}

/// The profiles that embed, and the chosen one when it is gone.
fn profiles(
  embedders: List(retrieval.Embedder),
  pick: Option(Model),
) -> List(String) {
  let names = list.map(embedders, fn(embedder) { embedder.profile })
  case pick {
    Some(Model(profile, _)) -> list.unique([profile, ..names])
    None -> names
  }
}

/// `pick` without `profile`. Another profile's stays chosen.
fn cleared(pick: Option(Model), profile: String) -> Option(Model) {
  case chosen(profile, pick) {
    Some(_) -> None
    None -> pick
  }
}

fn chosen(profile: String, pick: Option(Model)) -> Option(String) {
  case pick {
    Some(Model(name, model)) if name == profile -> Some(model)
    _ -> None
  }
}

fn resource(profile: String, pick: Option(Model)) -> json.Json {
  let model = chosen(profile, pick)
  json.object([
    #("url", json.string(collection <> "/" <> profile)),
    #("etag", json.string("\"" <> option.unwrap(model, "off") <> "\"")),
    #(
      "value",
      json.object([
        #("name", json.string(profile)),
        #("model", json.nullable(model, json.string)),
      ]),
    ),
  ])
}

fn page(
  profiles: List(String),
  pick: Option(Model),
) -> Result(json.Json, String) {
  let choose = fn(id, label, key, fields, model) {
    client_api.Action(
      id:,
      label:,
      keyboard_hint: key,
      confirmation: None,
      fields:,
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "chooseEmbeddings",
          Post,
          collection <> "/{name}",
          200,
        ),
        path: [#("name", client_api.Row("/resource/value/name"))],
        body: [#("/model", model)],
      ),
    )
  }
  use actions <- result.map(
    client_api.actions([
      choose(
        "choose",
        "embed with this profile",
        "ctrl+t",
        [
          client_api.Field(
            ..client_api.text_field("model", True),
            description: "The embedding model, as the endpoint names it.",
            default_binding: Some(client_api.Row("/resource/value/model")),
          ),
        ],
        client_api.Form("/model"),
      ),
      choose(
        "clear",
        "match by words instead",
        "ctrl+x",
        [],
        client_api.Literal(json.null()),
      ),
    ]),
  )
  client_api.page(client_api.Page(
    title: "embeddings",
    summary: "one profile and model embeds text; when it is away, text is matched by words. Asking about a whole transcript sends all of its text there",
    empty_state: "no saved profile can embed text",
    glance: None,
    actions:,
    rows: list.map(profiles, fn(profile) {
      let model = chosen(profile, pick)
      client_api.PageRow(
        id: profile,
        text: profile,
        badge: option.map(model, fn(_) { "on" }),
        tone: case model {
          Some(_) -> "active"
          None -> "muted"
        },
        detail: model,
        resource: resource(profile, pick),
      )
    }),
  ))
}
