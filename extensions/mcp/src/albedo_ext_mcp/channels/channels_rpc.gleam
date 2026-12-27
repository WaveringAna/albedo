//// Session-scoped Python routes for channel subscriptions: a session opts
//// in to a channel server by name, and out again. Configured servers answer
//// on `mcp_channels` and an editor's on `editor_mcp_channels`; a name the
//// route's source does not know answers `not_found`, so the binding asks the
//// other source.

import albedo_ext_mcp/channels/channels_config
import albedo_ext_mcp/channels/channels_ledger.{type Subscription, Subscription}
import albedo_ext_mcp/events/events_config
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
      |> list.try_map(channels_ledger.list(context.storage, context.session, _))
      |> result.map(fn(held) {
        list.flatten(held) |> list.map(shown(_, source)) |> json.array(encode)
      })
      |> failed
    }
    Ok(#(_, "subscribe")) -> {
      use server <- result.try(server(args, "subscribe needs a server"))
      use _ <- result.try(offered(context, source, editor, server))
      channels_ledger.subscribe(
        context.storage,
        context.session,
        source,
        server,
      )
      |> result.map(encode)
      |> failed
    }
    Ok(#(_, "unsubscribe")) -> {
      use server <- result.try(server(args, "unsubscribe needs a server"))
      origin.served(context.storage, context.session, source)
      |> list.try_map(channels_ledger.unsubscribe(
        context.storage,
        context.session,
        _,
        server,
      ))
      |> result.map(fn(removed) { json.bool(list.contains(removed, True)) })
      |> failed
    }
    _ -> Error(#("mcp", "unknown MCP channels operation"))
  }
}

fn failed(answer: Result(a, String)) -> Result(a, #(String, String)) {
  result.map_error(answer, fn(detail) { #("mcp", detail) })
}

fn server(args: Dynamic, missing: String) -> Result(String, #(String, String)) {
  rpc.args(
    args,
    ["server"],
    decode.field("server", decode.string, decode.success),
    missing,
  )
  |> failed
}

/// Whether the session may listen to `server` now, or why not.
fn offered(
  context: host.Context,
  source: Source,
  editor: events_config.Editor,
  server: String,
) -> Result(Nil, #(String, String)) {
  let refused = fn(reason) {
    Error(#(
      "mcp",
      "MCP server " <> server <> " cannot be listened to: " <> reason,
    ))
  }
  // A name this source does not know is not_found before anything else. A
  // configured server's unusable settings are told below, with the others'.
  use _ <- result.try(
    case
      events_config.read(origin.of(source, context.session, server), editor),
      source
    {
      Ok(_), _ | Error(events_config.Unusable(_)), origin.Configured -> Ok(Nil)
      Error(events_config.Unusable(reason)), origin.Editor -> refused(reason)
      Error(missing), _ -> Error(events_config.refused(missing, server))
    },
  )
  use config <- result.try(channels_config.read() |> failed)
  case source {
    origin.Editor -> {
      use <- bool.guard(
        !list.contains(config.editor_channels, server),
        refused(channels_config.unlisted(server)),
      )
      Ok(Nil)
    }
    origin.Configured ->
      case
        list.any(config.servers, fn(entry) { entry.name == server }),
        list.key_find(config.refused, server)
      {
        True, _ -> Ok(Nil)
        False, Ok(reason) -> refused(reason)
        False, Error(Nil) ->
          refused("its saved settings need \"channel\": true")
      }
  }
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
    #("status", json.string(channels_ledger.status_name(subscription.status))),
    #("detail", json.nullable(subscription.detail, json.string)),
    #("created_at", json.int(subscription.created_at)),
  ])
}
