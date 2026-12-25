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
import gleam/string
import mist

pub type Listing(provider) {
  Listing(
    order: order.Order(provider),
    /// The path of the list. One provider's is below it, by name.
    collection: String,
    label: fn(provider) -> String,
    summary: String,
    empty_state: String,
    /// What the providers do, as the page's title and in refusals.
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
  use providers <- result.try(providers |> result.map_error(unavailable))
  let unsupported = "unsupported " <> listing.kind <> " method"
  case req.method, path {
    Get, [] -> {
      use preference <- result.try(
        order.load(listing.order) |> result.map_error(unavailable),
      )
      use actions <- result.map(
        actions(listing)
        |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
      )
      api.reply(
        200,
        client_api.collection(client_api.Page(
          title: listing.kind,
          summary: listing.summary,
          empty_state: listing.empty_state,
          glance: None,
          actions:,
          rows: rows(
            listing,
            order.ranked(listing.order, providers, preference),
          ),
        )),
      )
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
      rows(listing, changed)
      |> list.find(fn(row) { row.id == name })
      |> result.map(fn(row) {
        api.reply(200, json.object([#("resource", row.resource)]))
      })
      |> result.replace_error(api.Failure(404, "not_found", name))
    }
    _, [] -> Ok(api.method_not_allowed([Get], unsupported))
    _, [_] -> Ok(api.method_not_allowed([Post], unsupported))
    _, _ ->
      Error(api.Failure(404, "not_found", listing.kind <> " resource not found"))
  }
}

fn unavailable(reason: String) -> api.Failure {
  api.Failure(503, "settings_failed", reason)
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
    order.Unsaved(reason) -> unavailable(reason)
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

fn rows(
  listing: Listing(provider),
  ranked: List(order.Ranked(provider)),
) -> List(client_api.PageRow) {
  use entry, index <- list.index_map(ranked)
  let name = listing.order.name(entry.provider)
  let label = listing.label(entry.provider)
  let position = int.to_string(index + 1)
  let #(badge, tone) = case entry.on {
    True -> #(position, "active")
    False -> #("off", "muted")
  }
  let etag =
    [listing.order.section, name, position, bool.to_string(entry.on)]
    |> string.join("-")
  client_api.PageRow(
    id: name,
    text: label,
    badge: Some(badge),
    tone:,
    detail: None,
    resource: json.object([
      #("url", json.string(listing.collection <> "/" <> name)),
      #("etag", json.string("\"" <> etag <> "\"")),
      #(
        "value",
        json.object([
          #("name", json.string(name)),
          #("label", json.string(label)),
          #("position", json.int(index + 1)),
          #("enabled", json.bool(entry.on)),
        ]),
      ),
    ]),
  )
}

fn actions(listing: Listing(provider)) -> Result(client_api.Actions, String) {
  client_api.actions([
    change(listing, "up", "move up", "alt+up"),
    change(listing, "down", "move down", "alt+down"),
    change(listing, "toggle", "turn on or off", "ctrl+t"),
  ])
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
