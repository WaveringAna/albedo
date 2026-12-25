//// The `/web-search` page: the providers in the order a search tries them,
//// each one moved up or down, or turned off and on.

import albedo_sdk/client_api
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/provider_order as order
import albedo_sdk/settings
import albedo_sdk/web_search
import gleam/bool
import gleam/dynamic/decode
import gleam/http.{Get, Post}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import mist

pub const collection = "/extensions/web-search/providers"

/// The user's order, in the `web-search` section of extensions.json.
pub fn preferred() -> order.Order(web_search.Provider) {
  order.Order(
    "web-search",
    "web search",
    settings.WebSearch,
    fn(provider: web_search.Provider) { provider.name },
  )
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use providers <- result.try(
    daemon.searches()
    |> result.map_error(api.Failure(503, "settings_failed", _)),
  )
  case req.method, path {
    Get, ["providers"] -> {
      use ranked <- result.try(
        order.load(preferred())
        |> result.map(order.ranked(preferred(), providers, _))
        |> result.map_error(api.Failure(503, "settings_failed", _)),
      )
      let entries = list.index_map(ranked, fn(entry, index) { #(entry, index) })
      use client_page <- result.try(
        page(entries)
        |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
      )
      Ok(api.reply(
        200,
        json.object([
          #(
            "items",
            json.array(entries, fn(entry) { resource(entry.0, entry.1) }),
          ),
          #("next", json.null()),
          #("page", client_page),
        ]),
      ))
    }
    Post, ["providers", name] -> {
      use change <- result.try(
        api.body(req, ["change"], {
          use change <- decode.field("change", decode.string)
          change_decoder(change)
        }),
      )
      use changed <- result.try(
        order.apply(preferred(), providers, name, change)
        |> result.map_error(change_failure(_, name)),
      )
      daemon.invalidate([collection], [], True)
      let changed =
        list.index_map(changed, fn(entry, index) { #(entry, index) })
      use #(entry, index) <- result.try(
        list.find(changed, fn(item) { { item.0 }.provider.name == name })
        |> result.replace_error(api.Failure(404, "not_found", name)),
      )
      Ok(api.reply(200, json.object([#("resource", resource(entry, index))])))
    }
    _, ["providers"] ->
      Ok(api.method_not_allowed([Get], "unsupported web search method"))
    _, ["providers", _] ->
      Ok(api.method_not_allowed([Post], "unsupported web search method"))
    _, _ ->
      Error(api.Failure(404, "not_found", "web search resource not found"))
  }
}

fn change_failure(refusal: order.Refusal, name: String) -> api.Failure {
  case refusal {
    order.Unknown ->
      api.Failure(404, "not_found", "no web search provider is called " <> name)
    order.Unsaved(reason) -> api.Failure(503, "settings_failed", reason)
  }
}

fn change_decoder(change: String) -> decode.Decoder(order.Change) {
  case change {
    "up" -> decode.success(order.Up)
    "down" -> decode.success(order.Down)
    "toggle" -> decode.success(order.Toggle)
    _ -> decode.failure(order.Toggle, "change")
  }
}

fn resource(entry: order.Ranked(web_search.Provider), index: Int) -> json.Json {
  json.object([
    #("url", json.string(collection <> "/" <> entry.provider.name)),
    #(
      "etag",
      json.string(
        "\"web-search-"
        <> entry.provider.name
        <> "-"
        <> int.to_string(index + 1)
        <> "-"
        <> bool.to_string(entry.on)
        <> "\"",
      ),
    ),
    #(
      "value",
      json.object([
        #("name", json.string(entry.provider.name)),
        #("label", json.string(entry.provider.label)),
        #("position", json.int(index + 1)),
        #("enabled", json.bool(entry.on)),
      ]),
    ),
  ])
}

fn page(
  entries: List(#(order.Ranked(web_search.Provider), Int)),
) -> Result(json.Json, String) {
  use declared_actions <- result.try(
    client_api.actions([
      change("up", "move up", "alt+up"),
      change("down", "move down", "alt+down"),
      change("toggle", "turn on or off", "ctrl+t"),
    ]),
  )
  Ok(
    client_api.page(client_api.Page(
      title: "web search",
      summary: "the top provider searches; each one below is a fallback for when those above fail",
      empty_state: "no extension offers web search",
      glance: None,
      actions: declared_actions,
      rows: list.map(entries, fn(entry) {
        let #(ranked, index) = entry
        client_api.PageRow(
          id: ranked.provider.name,
          text: ranked.provider.label,
          badge: Some(case ranked.on {
            True -> int.to_string(index + 1)
            False -> "off"
          }),
          tone: case ranked.on {
            True -> "active"
            False -> "muted"
          },
          detail: None,
          resource: resource(ranked, index),
        )
      }),
    )),
  )
}

fn change(id: String, label: String, key: String) -> client_api.Action {
  client_api.Action(
    id: id,
    label: label,
    keyboard_hint: key,
    confirmation: None,
    fields: [],
    operation: client_api.Operation(
      ..client_api.operation_defaults(
        "changeWebSearchProvider",
        Post,
        collection <> "/{name}",
        200,
      ),
      path: [#("name", client_api.Row("/resource/value/name"))],
      body: [#("/change", client_api.Literal(json.string(id)))],
    ),
  )
}
