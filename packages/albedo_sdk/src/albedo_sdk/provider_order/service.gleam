//// The page over a provider order: its providers in the order they are tried,
//// each one moved up or down, or turned off and on.

import albedo_sdk/client_api
import albedo_sdk/http_api as api
import albedo_sdk/provider_order as order
import albedo_wire/common as wire
import albedo_wire_router as router
import gleam/bool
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
    collection: router.Route,
    label: fn(provider) -> String,
    summary: String,
    empty_state: String,
    /// What the providers do, as the page's title and in refusals.
    kind: String,
    change: fn(String) -> router.Route,
  )
}

/// Both lists use the same provider resources, actions and ordering rules.
pub fn dispatch(
  listing: Listing(provider),
  invalidate: fn(List(String), List(String), Bool) -> Nil,
  providers: Result(List(provider), String),
  selected: Result(router.Route, router.Failure),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use providers <- result.try(providers |> result.map_error(unavailable))
  let unsupported = "unsupported " <> listing.kind <> " method"
  case selected {
    Ok(router.ListAttentionProviders) | Ok(router.ListWebSearchProviders) -> {
      use preference <- result.try(
        order.load(listing.order) |> result.map_error(unavailable),
      )
      use actions <- result.map(
        actions(listing)
        |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
      )
      let items =
        resources(listing, order.ranked(listing.order, providers, preference))
      let page =
        client_api.page(
          title: listing.kind,
          summary: listing.summary,
          empty_state: listing.empty_state,
          glance: None,
          actions:,
          rows: list.map(items, row),
        )
      api.reply(
        200,
        wire.encode_ranked_provider_page(wire.RankedProviderPage(items, page)),
      )
    }
    Ok(router.ChangeAttentionProvider(name))
    | Ok(router.ChangeWebSearchProvider(name)) -> {
      use body <- result.try(api.schema_body(
        req,
        wire.ranked_provider_change_request_decoder(),
      ))
      let change = case body.change {
        wire.RankedProviderChangeRequestChangeUp -> order.Up
        wire.RankedProviderChangeRequestChangeDown -> order.Down
        wire.RankedProviderChangeRequestChangeToggle -> order.Toggle
      }
      use changed <- result.try(
        order.apply(listing.order, providers, name, change)
        |> result.map_error(change_failure(listing, _, name)),
      )
      invalidate([router.path(listing.collection)], [], True)
      resources(listing, changed)
      |> list.find(fn(item) { item.value.name == name })
      |> result.map(fn(item) {
        api.reply(
          200,
          wire.encode_ranked_provider_change(wire.RankedProviderChange(item)),
        )
      })
      |> result.replace_error(api.Failure(404, "not_found", name))
    }
    Error(router.MethodNotAllowed(methods)) ->
      Ok(api.allow(methods, unsupported))
    _ ->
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

fn resources(
  listing: Listing(provider),
  ranked: List(order.Ranked(provider)),
) -> List(wire.RankedProviderResource) {
  use entry, index <- list.index_map(ranked)
  let name = listing.order.name(entry.provider)
  let position = index + 1
  let etag =
    [
      listing.order.section,
      name,
      int.to_string(position),
      bool.to_string(entry.on),
    ]
    |> string.join("-")
  wire.RankedProviderResource(
    url: router.path(listing.change(name)),
    etag: "\"" <> etag <> "\"",
    value: wire.RankedProvider(
      name,
      listing.label(entry.provider),
      position,
      entry.on,
    ),
  )
}

fn row(item: wire.RankedProviderResource) -> wire.PageRow {
  let #(badge, tone) = case item.value.enabled {
    True -> #(int.to_string(item.value.position), wire.PageRowToneActive)
    False -> #("off", wire.PageRowToneMuted)
  }
  wire.PageRow(
    id: item.value.name,
    text: item.value.label,
    badge: Some(badge),
    tone:,
    detail: None,
    resource: wire.encode_ranked_provider_resource(item),
  )
}

fn actions(listing: Listing(provider)) -> Result(client_api.Actions, String) {
  client_api.actions([
    change(
      listing,
      wire.RankedProviderChangeRequestChangeUp,
      "move up",
      "alt+up",
    ),
    change(
      listing,
      wire.RankedProviderChangeRequestChangeDown,
      "move down",
      "alt+down",
    ),
    change(
      listing,
      wire.RankedProviderChangeRequestChangeToggle,
      "turn on or off",
      "ctrl+t",
    ),
  ])
}

fn change(
  listing: Listing(provider),
  change: wire.RankedProviderChangeRequestChange,
  label: String,
  key: String,
) -> client_api.Action {
  let id = wire.ranked_provider_change_request_change_to_string(change)
  client_api.Action(
    id:,
    label: label,
    keyboard_hint: key,
    confirmation: None,
    fields: [],
    operation: client_api.Operation(
      ..client_api.operation(router.operation(listing.change(""))),
      path: [#("name", wire.BindingRow("/resource/value/name"))],
      body: [#("/change", wire.BindingLiteral(json.string(id)))],
    ),
  )
}
