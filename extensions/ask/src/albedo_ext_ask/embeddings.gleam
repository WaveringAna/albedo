//// The one profile and model that embeds text. There is no fallback: vectors of
//// two models do not compare, so without it text is matched by words.

import albedo_ext_ask/vector
import albedo_ext_ask/vectors.{type Model, Model}
import albedo_sdk/client_api
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/retrieval
import albedo_sdk/settings
import albedo_wire/ask as wire
import albedo_wire/common
import albedo_wire_operations as ops
import albedo_wire_router as router
import gleam/bool
import gleam/dynamic/decode
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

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
  selected: Result(router.Route, router.Failure),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use finders <- result.try(daemon.finders() |> result.map_error(unavailable))
  let embedders = finders.embedders
  case selected {
    Ok(router.ListEmbeddingProviders) -> show(embedders)
    Ok(router.ChooseEmbeddings(profile)) ->
      choose(daemon, changed, embedders, profile, req)
    Error(router.MethodNotAllowed(methods)) ->
      Ok(api.allow(methods, "unsupported embeddings method"))
    _ -> Error(api.Failure(404, "not_found", "embeddings resource not found"))
  }
}

fn unavailable(reason: String) -> api.Failure {
  api.Failure(503, "settings_failed", reason)
}

fn show(
  embedders: List(retrieval.Embedder),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use pick <- result.try(picked() |> result.map_error(unavailable))
  use actions <- result.map(
    actions()
    |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
  )
  let names = list.map(embedders, fn(embedder) { embedder.profile })
  // The chosen profile shows even when it is gone.
  let profiles = case pick {
    Some(Model(profile, _)) -> list.unique([profile, ..names])
    None -> names
  }
  let items = list.map(profiles, resource(_, pick))
  let page =
    client_api.page(
      title: "embeddings",
      summary: "one profile and model embeds text; when it is away, text is matched by words. Asking about a whole transcript sends all of its text there",
      empty_state: "no saved profile can embed text",
      glance: None,
      actions:,
      rows: list.map(items, row),
    )
  api.reply(
    200,
    wire.encode_embedding_provider_page(wire.EmbeddingProviderPage(
      items:,
      page:,
    )),
  )
}

fn choose(
  daemon: extension.Daemon,
  changed: fn() -> Nil,
  embedders: List(retrieval.Embedder),
  profile: String,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use body <- result.try(api.schema_body(
    req,
    wire.embedding_choice_request_decoder(),
  ))
  let model = option.map(body.model, string.trim)
  use change <- result.try(case model {
    None ->
      Ok(fn(prior) {
        case chosen(profile, prior) {
          Some(_) -> None
          None -> prior
        }
      })
    Some(model) ->
      tried(embedders, Model(profile, model))
      |> result.map(fn(pick) { fn(_) { Some(pick) } })
  })
  use pick <- result.map(
    settings.update(section(), encode, fn(prior) { Ok(change(prior)) })
    |> result.map_error(unavailable),
  )
  changed()
  daemon.invalidate([router.path(router.ListEmbeddingProviders)], [], True)
  api.reply(
    200,
    wire.encode_embedding_choice(wire.EmbeddingChoice(resource(profile, pick))),
  )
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

fn chosen(profile: String, pick: Option(Model)) -> Option(String) {
  case pick {
    Some(Model(name, model)) if name == profile -> Some(model)
    _ -> None
  }
}

fn resource(
  profile: String,
  pick: Option(Model),
) -> wire.EmbeddingProviderResource {
  let model = chosen(profile, pick)
  wire.EmbeddingProviderResource(
    url: router.path(router.ChooseEmbeddings(profile)),
    etag: "\"" <> option.unwrap(model, "off") <> "\"",
    value: wire.EmbeddingProvider(profile, model),
  )
}

fn row(item: wire.EmbeddingProviderResource) -> common.PageRow {
  let model = item.value.model
  common.PageRow(
    id: item.value.name,
    text: item.value.name,
    badge: option.map(model, fn(_) { "on" }),
    tone: case model {
      Some(_) -> common.PageRowToneActive
      None -> common.PageRowToneMuted
    },
    detail: model,
    resource: wire.encode_embedding_provider_resource(item),
  )
}

fn actions() -> Result(client_api.Actions, String) {
  let choose = fn(id, label, key, fields, model) {
    client_api.Action(
      id:,
      label:,
      keyboard_hint: key,
      confirmation: None,
      fields:,
      operation: client_api.Operation(
        ..client_api.operation(ops.op_choose_embeddings),
        path: [#("name", common.BindingRow("/resource/value/name"))],
        body: [#("/model", model)],
      ),
    )
  }
  let model =
    common.FormField(
      ..client_api.text_field("model", True),
      description: "The embedding model, as the endpoint names it.",
      default_binding: Some(client_api.row_default("/resource/value/model")),
    )
  client_api.actions([
    choose(
      "choose",
      "embed with this profile",
      "ctrl+t",
      [model],
      common.BindingForm("/model"),
    ),
    choose(
      "clear",
      "match by words instead",
      "ctrl+x",
      [],
      common.BindingLiteral(json.null()),
    ),
  ])
}
