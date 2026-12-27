//// Session-scoped Python routes for resource subscriptions: a session
//// watches a resource of a server by URI, and stops. Configured servers
//// answer on `mcp_resources` and an editor's on `editor_mcp_resources`; a
//// name the route's source does not know answers `not_found`, so the binding
//// asks the other source.

import albedo_ext_mcp/channels/channels_ledger
import albedo_ext_mcp/events/events_config
import albedo_ext_mcp/resources/resources_ledger.{
  type Subscription, Subscription,
}
import albedo_ext_mcp/servers/origin.{type Source}
import albedo_sdk/host
import albedo_sdk/rpc
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string

pub fn handler(
  source: Source,
  editor: events_config.Editor,
) -> fn(host.Context, String, Dynamic) -> Result(json.Json, #(String, String)) {
  fn(context, method, args) { route(context, source, editor, method, args) }
}

fn route(
  context: host.Context,
  source: Source,
  editor: events_config.Editor,
  method: String,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  case string.split_once(method, ".") {
    Ok(#(_, "subscriptions")) -> {
      use _ <- result.try(
        rpc.fields(args, [], "subscriptions takes no arguments") |> failed,
      )
      origin.served(context.storage, context.session, source)
      |> list.try_map(resources_ledger.list(context.storage, context.session, _))
      |> result.map(fn(held) {
        list.flatten(held) |> list.map(shown(_, source)) |> json.array(encode)
      })
      |> failed
    }
    Ok(#(_, "subscribe")) -> {
      use #(server, uri) <- result.try(resource(
        args,
        "subscribe needs a server and a uri",
      ))
      use _ <- result.try(
        events_config.read(origin.of(source, context.session, server), editor)
        |> result.map_error(fn(missing) {
          let #(code, reason) = events_config.refused(missing, server)
          #(code, "MCP server " <> server <> " cannot be watched: " <> reason)
        }),
      )
      resources_ledger.subscribe(
        context.storage,
        context.session,
        source,
        server,
        uri,
      )
      |> result.map(encode)
      |> failed
    }
    Ok(#(_, "unsubscribe")) -> {
      use #(server, uri) <- result.try(resource(
        args,
        "unsubscribe needs a server and a uri",
      ))
      origin.served(context.storage, context.session, source)
      |> list.try_map(resources_ledger.unsubscribe(
        context.storage,
        context.session,
        _,
        server,
        uri,
      ))
      |> result.map(fn(removed) { json.bool(list.contains(removed, True)) })
      |> failed
    }
    _ -> Error(#("mcp", "unknown MCP resources operation"))
  }
}

fn failed(answer: Result(a, String)) -> Result(a, #(String, String)) {
  result.map_error(answer, fn(detail) { #("mcp", detail) })
}

fn resource(
  args: Dynamic,
  missing: String,
) -> Result(#(String, String), #(String, String)) {
  rpc.args(
    args,
    ["server", "uri"],
    {
      use server <- decode.field("server", decode.string)
      use uri <- decode.field("uri", decode.string)
      decode.success(#(server, uri))
    },
    missing,
  )
  |> failed
}

/// A subscription as `source`'s route shows it: one of the other source,
/// listed because its extension is off, says so.
fn shown(subscription: Subscription, source: Source) -> Subscription {
  use <- bool.guard(when: subscription.source == source, return: subscription)
  Subscription(
    ..subscription,
    status: channels_ledger.Unavailable,
    detail: Some(origin.turned_off(subscription.source)),
  )
}

fn encode(subscription: Subscription) -> json.Json {
  json.object([
    #("origin", json.string(origin.name(subscription.source))),
    #("server", json.string(subscription.server)),
    #("uri", json.string(subscription.uri)),
    #("status", json.string(channels_ledger.status_name(subscription.status))),
    #("detail", json.nullable(subscription.detail, json.string)),
    #("created_at", json.int(subscription.created_at)),
  ])
}
