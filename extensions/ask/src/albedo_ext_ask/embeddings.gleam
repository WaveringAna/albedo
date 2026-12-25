//// The one profile and model that embeds text. There is no fallback: vectors of
//// two models do not compare, so without it text is matched by words.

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

pub type Pick {
  Pick(profile: String, model: String)
}

fn section() -> settings.Section(Option(Pick)) {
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
        decode.success(Pick(profile, model))
      }),
      decode.success,
    ),
    Ok,
  )
}

fn save(
  change: fn(Option(Pick)) -> Option(Pick),
) -> Result(Option(Pick), String) {
  settings.update(section(), encode, fn(prior) { Ok(change(prior)) })
}

fn encode(pick: Option(Pick)) -> List(settings.Edit) {
  case pick {
    None -> [settings.Remove("embeddings")]
    Some(Pick(profile, model)) -> [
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
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use embedders <- result.try(
    daemon.embedders() |> result.map_error(unavailable),
  )
  case req.method, path {
    Get, [] -> show(embedders)
    Post, [profile] -> choose(daemon, embedders, profile, req)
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
  use pick <- result.try(
    settings.load_section(section()) |> result.map_error(unavailable),
  )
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
      tried(embedders, Pick(profile, model))
      |> result.map(fn(pick) { fn(_) { Some(pick) } })
  })
  use pick <- result.map(save(change) |> result.map_error(unavailable))
  daemon.invalidate([collection], [], True)
  api.reply(200, json.object([#("resource", resource(profile, pick))]))
}

/// `pick` once it has embedded a word, so a model the profile does not serve
/// is refused when it is chosen.
fn tried(
  embedders: List(retrieval.Embedder),
  pick: Pick,
) -> Result(Pick, api.Failure) {
  use <- bool.guard(
    pick.model == "",
    Error(api.invalid("name the model that embeds")),
  )
  use embedder <- result.try(
    list.find(embedders, fn(embedder) { embedder.profile == pick.profile })
    |> result.replace_error(api.Failure(
      404,
      "not_found",
      "no profile called " <> pick.profile <> " embeds text",
    )),
  )
  embedder.embed(pick.model, retrieval.Texts(retrieval.Query, 256, ["albedo"]))
  |> result.replace(pick)
  |> result.map_error(fn(reason) {
    api.Failure(
      422,
      "embedding_failed",
      pick.model <> " did not embed: " <> reason,
    )
  })
}

/// The profiles that embed, and the chosen one when it is gone.
fn profiles(
  embedders: List(retrieval.Embedder),
  pick: Option(Pick),
) -> List(String) {
  let names = list.map(embedders, fn(embedder) { embedder.profile })
  case pick {
    Some(Pick(profile, _)) -> list.unique([profile, ..names])
    None -> names
  }
}

/// `pick` without `profile`. Another profile's stays chosen.
fn cleared(pick: Option(Pick), profile: String) -> Option(Pick) {
  case chosen(profile, pick) {
    Some(_) -> None
    None -> pick
  }
}

fn chosen(profile: String, pick: Option(Pick)) -> Option(String) {
  case pick {
    Some(Pick(name, model)) if name == profile -> Some(model)
    _ -> None
  }
}

fn resource(profile: String, pick: Option(Pick)) -> json.Json {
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
  pick: Option(Pick),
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
    summary: "one profile and model embeds text; when it is away, text is matched by words",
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
