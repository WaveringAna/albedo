//// The page over a provider order: its providers in the order they are tried,
//// each one moved up or down, or turned off and on.

import albedo_sdk/client_api
import albedo_sdk/http_api as api
import albedo_sdk/provider_order as order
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

pub type Listing(provider) {
  Listing(
    order: order.Order(provider),
    /// The path of the list. One provider's is below it, by name.
    collection: String,
    label: fn(provider) -> String,
    title: String,
    summary: String,
    empty_state: String,
    /// What the providers do, for refusals: "web search".
    kind: String,
    /// The `operationId` of a change.
    change_operation: String,
  )
}

/// Answer a request whose path below the collection is `path`, telling the
/// clients of a change through `invalidate`.
pub fn dispatch(
  listing: Listing(provider),
  invalidate: fn(List(String), List(String), Bool) -> Nil,
  providers: Result(List(provider), String),
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use providers <- result.try(
    providers |> result.map_error(api.Failure(503, "settings_failed", _)),
  )
  let unsupported = "unsupported " <> listing.kind <> " method"
  case req.method, path {
    Get, [] -> {
      use ranked <- result.try(
        order.load(listing.order)
        |> result.map(order.ranked(listing.order, providers, _))
        |> result.map_error(api.Failure(503, "settings_failed", _)),
      )
      let entries = list.index_map(ranked, fn(entry, index) { #(entry, index) })
      use client_page <- result.try(
        page(listing, entries)
        |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
      )
      Ok(api.reply(
        200,
        json.object([
          #(
            "items",
            json.array(entries, fn(entry) {
              resource(listing, entry.0, entry.1)
            }),
          ),
          #("next", json.null()),
          #("page", client_page),
        ]),
      ))
    }
    Post, [name] -> {
      use change <- result.try(
        api.body(req, ["change"], {
          use change <- decode.field("change", decode.string)
          change_decoder(change)
        }),
      )
      use changed <- result.try(
        order.apply(listing.order, providers, name, change)
        |> result.map_error(change_failure(listing, _, name)),
      )
      invalidate([listing.collection], [], True)
      let changed =
        list.index_map(changed, fn(entry, index) { #(entry, index) })
      use #(entry, index) <- result.try(
        list.find(changed, fn(item) {
          listing.order.name({ item.0 }.provider) == name
        })
        |> result.replace_error(api.Failure(404, "not_found", name)),
      )
      Ok(api.reply(
        200,
        json.object([#("resource", resource(listing, entry, index))]),
      ))
    }
    _, [] -> Ok(api.method_not_allowed([Get], unsupported))
    _, [_] -> Ok(api.method_not_allowed([Post], unsupported))
    _, _ ->
      Error(api.Failure(404, "not_found", listing.kind <> " resource not found"))
  }
}

fn change_failure(
  listing: Listing(provider),
  refusal: order.Refusal,
  name: String,
) -> api.Failure {
  case refusal {
    order.Unknown ->
      api.Failure(
        404,
        "not_found",
        "no " <> listing.kind <> " provider is called " <> name,
      )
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

fn resource(
  listing: Listing(provider),
  entry: order.Ranked(provider),
  index: Int,
) -> json.Json {
  let name = listing.order.name(entry.provider)
  json.object([
    #("url", json.string(listing.collection <> "/" <> name)),
    #(
      "etag",
      json.string(
        "\""
        <> listing.order.section
        <> "-"
        <> name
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
        #("name", json.string(name)),
        #("label", json.string(listing.label(entry.provider))),
        #("position", json.int(index + 1)),
        #("enabled", json.bool(entry.on)),
      ]),
    ),
  ])
}

fn page(
  listing: Listing(provider),
  entries: List(#(order.Ranked(provider), Int)),
) -> Result(json.Json, String) {
  use declared_actions <- result.try(
    client_api.actions([
      change(listing, "up", "move up", "alt+up"),
      change(listing, "down", "move down", "alt+down"),
      change(listing, "toggle", "turn on or off", "ctrl+t"),
    ]),
  )
  Ok(
    client_api.page(client_api.Page(
      title: listing.title,
      summary: listing.summary,
      empty_state: listing.empty_state,
      glance: None,
      actions: declared_actions,
      rows: list.map(entries, fn(entry) {
        let #(ranked, index) = entry
        client_api.PageRow(
          id: listing.order.name(ranked.provider),
          text: listing.label(ranked.provider),
          badge: Some(case ranked.on {
            True -> int.to_string(index + 1)
            False -> "off"
          }),
          tone: case ranked.on {
            True -> "active"
            False -> "muted"
          },
          detail: None,
          resource: resource(listing, ranked, index),
        )
      }),
    )),
  )
}

fn change(
  listing: Listing(provider),
  id: String,
  label: String,
  key: String,
) -> client_api.Action {
  client_api.Action(
    id: id,
    label: label,
    keyboard_hint: key,
    confirmation: None,
    fields: [],
    operation: client_api.Operation(
      ..client_api.operation_defaults(
        listing.change_operation,
        Post,
        listing.collection <> "/{name}",
        200,
      ),
      path: [#("name", client_api.Row("/resource/value/name"))],
      body: [#("/change", client_api.Literal(json.string(id)))],
    ),
  )
}
