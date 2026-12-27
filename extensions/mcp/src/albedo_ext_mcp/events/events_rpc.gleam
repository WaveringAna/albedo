//// Session-scoped Python routes for Events subscriptions. Discovery and a
//// null-cursor start in the subscription's delivery mode, a poll or a
//// confirmed stream, validate the remote contract before it is saved.

import albedo_ext_mcp/client
import albedo_ext_mcp/events/events_config
import albedo_ext_mcp/events/events_ledger
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/servers/endpoint
import albedo_ext_mcp/servers/identity
import albedo_ext_mcp/servers/origin.{type Source}
import albedo_model as types
import albedo_sdk/host
import albedo_sdk/input
import albedo_sdk/rpc
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// What one source's routes serve: configured servers on `mcp_events`, and
/// an editor's on `editor_mcp_events`, whose subscriptions are rows of the
/// same table. Filter decisions use the extension inbox and the session's
/// deliverable check.
pub type Served {
  Served(
    inbox: input.Inbox,
    deliverable: events_ledger.Deliverable,
    source: Source,
    editor: events_config.Editor,
  )
}

/// A name this source does not know, or a subscription of the other source,
/// answers `not_found`, so the binding asks the other source.
pub fn handler(
  served: Served,
) -> fn(host.Context, String, Dynamic) -> Result(json.Json, #(String, String)) {
  fn(context, method, args) { route(context, served, method, args) }
}

fn route(
  context: host.Context,
  served: Served,
  method: String,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  case string.split_once(method, ".") {
    Ok(#(_, "subscriptions")) -> subscriptions(context, served, args)
    Ok(#(_, "unsubscribe")) -> unsubscribe(context, served, args)
    Ok(#(_, "resume")) -> resume(context, served, args)
    Ok(#(_, "list")) -> list_events(context, served, args)
    Ok(#(_, "set_filter")) -> set_filter(context, served, args)
    Ok(#(_, "clear_filter")) -> {
      use id <- result.try(id(args, "clear_filter needs a subscription id"))
      use _ <- result.try(owned(context, served, id))
      events_ledger.clear_filter(context.storage, context.session, id)
      |> result.map(encode_subscription)
      |> failed
    }
    Ok(#(_, "decide")) -> decide(context, served, args)
    Ok(#(_, "filter_lost")) -> filter_lost(context, served, args)
    Ok(#(_, "subscribe")) -> subscribe(context, served, args)
    _ -> Error(#("mcp", "unknown MCP Events operation"))
  }
}

/// The subscriptions this route lists: its own source's, and the other
/// source's while that source's extension is off, which say so.
fn subscriptions(
  context: host.Context,
  served: Served,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  use _ <- result.try(
    rpc.fields(args, [], "subscriptions takes no arguments") |> failed,
  )
  origin.served(context.storage, context.session, served.source)
  |> list.try_map(events_ledger.list(context.storage, context.session, _))
  |> result.map(fn(held) {
    list.flatten(held)
    |> json.array(fn(sub) {
      use <- bool.guard(
        when: sub.source != served.source,
        return: json.object(turned_off(sub)),
      )
      encode_subscription(sub)
    })
  })
  |> failed
}

/// Removes one of the subscriptions this route lists; False for an id it
/// does not, so the binding asks each route.
fn unsubscribe(
  context: host.Context,
  served: Served,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  use id <- result.try(id(args, "unsubscribe needs a subscription id"))
  let listed = origin.served(context.storage, context.session, served.source)
  case events_ledger.get(context.storage, context.session, id) {
    Ok(Some(sub)) ->
      case list.contains(listed, sub.source) {
        True ->
          events_ledger.remove(context.storage, context.session, id)
          |> result.map(json.bool)
          |> failed
        False -> Ok(json.bool(False))
      }
    Ok(None) -> Ok(json.bool(False))
    Error(reason) -> Error(#("mcp", reason))
  }
}

/// Delivers a paused subscription again, when its server is still the one
/// it was saved against.
fn resume(
  context: host.Context,
  served: Served,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  use id <- result.try(id(args, "resume needs a subscription id"))
  use saved <- result.try(owned(context, served, id))
  use config <- result.try(read(context, served, saved.server))
  events_ledger.resume(context.storage, context.session, id, config.fingerprint)
  |> result.map(encode_subscription)
  |> failed
}

/// The event types a server lists now.
fn list_events(
  context: host.Context,
  served: Served,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  use server <- result.try(
    rpc.args(
      args,
      ["server"],
      decode.field("server", decode.string, decode.success),
      "events.list needs a server",
    )
    |> failed,
  )
  use config <- result.try(read(context, served, server))
  events_config.with_endpoint(
    server,
    config,
    identity.of(context.storage, context.session),
    fn(connection) {
      events_wire.list(connection.client, connection.call_timeout)
      |> result.map(fn(events) { json.array(events, encode_descriptor) })
      |> result.map_error(events_wire.failure_text)
    },
  )
  |> failed
}

fn failed(answer: Result(a, String)) -> Result(a, #(String, String)) {
  result.map_error(answer, fn(detail) { #("mcp", detail) })
}

fn id(args: Dynamic, missing: String) -> Result(String, #(String, String)) {
  rpc.args(
    args,
    ["id"],
    decode.field("id", decode.string, decode.success),
    missing,
  )
  |> failed
}

/// The session's subscription `id` to one of this source's servers.
fn owned(
  context: host.Context,
  served: Served,
  id: String,
) -> Result(events_ledger.Subscription, #(String, String)) {
  case events_ledger.get(context.storage, context.session, id) {
    Ok(Some(sub)) if sub.source == served.source -> Ok(sub)
    Ok(_) -> Error(#("not_found", "unknown MCP subscription"))
    Error(reason) -> Error(#("mcp", reason))
  }
}

/// `server` of this source as the session can open it now.
fn read(
  context: host.Context,
  served: Served,
  server: String,
) -> Result(events_config.Config, #(String, String)) {
  origin.of(served.source, context.session, server)
  |> events_config.read(served.editor)
  |> result.map_error(events_config.refused(_, server))
}

/// The kernel installed a filter, or reports that it kept none: `source` is
/// what the subscription saves for display and reinstall.
fn set_filter(
  context: host.Context,
  served: Served,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use source <- decode.optional_field(
      "source",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(id, source))
  }
  use #(id, source) <- result.try(
    decode.run(args, decoder)
    |> result.replace_error("set_filter needs a subscription id")
    |> failed,
  )
  use _ <- result.try(owned(context, served, id))
  events_ledger.set_filter(context.storage, context.session, id, source)
  |> result.map(encode_subscription)
  |> failed
}

/// The kernel's filter kept some of the held events, and the call commits
/// that decision.
fn decide(
  context: host.Context,
  served: Served,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use nonce <- decode.field("nonce", decode.string)
    use keep <- decode.field("keep", decode.list(decode.string))
    decode.success(#(id, nonce, keep))
  }
  use #(id, nonce, keep) <- result.try(
    decode.run(args, decoder)
    |> result.replace_error(
      "decide needs an id, a nonce, and the kept event ids",
    )
    |> failed,
  )
  use _ <- result.try(owned(context, served, id))
  events_ledger.decide(
    context.storage,
    served.inbox,
    served.deliverable,
    context.session,
    id,
    nonce,
    keep,
  )
  |> result.map(encode_subscription)
  |> failed
}

/// The kernel no longer holds a subscription's filter, so it is paused and
/// the session is told how to install it again.
fn filter_lost(
  context: host.Context,
  served: Served,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use reason <- decode.field("reason", decode.string)
    decode.success(#(id, reason))
  }
  use #(id, reason) <- result.try(
    decode.run(args, decoder)
    |> result.replace_error("filter_lost needs an id and a reason")
    |> failed,
  )
  use _ <- result.try(owned(context, served, id))
  events_ledger.filter_lost(
    context.storage,
    served.inbox,
    context.session,
    id,
    reason,
  )
  |> result.map(encode_subscription)
  |> failed
}

fn subscribe(
  context: host.Context,
  served: Served,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  let decoder = {
    use server <- decode.field("server", decode.string)
    use name <- decode.field("name", decode.string)
    use arguments <- decode.field("arguments", decode.dynamic)
    use max_age_ms <- decode.optional_field(
      "max_age_ms",
      None,
      decode.optional(decode.int),
    )
    decode.success(#(server, name, arguments, max_age_ms))
  }
  use #(server, name, arguments, max_age_ms) <- result.try(
    rpc.args(
      args,
      ["server", "name", "arguments", "max_age_ms"],
      decoder,
      "subscribe needs server, name, and object arguments",
    )
    |> failed,
  )
  use _ <- result.try(
    decode.run(arguments, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error("subscription arguments must be an object")
    |> failed,
  )
  use limits <- result.try(events_config.limits() |> failed)
  let argument_text = types.encode_value(arguments) |> json.to_string
  case string.code_unit_size(argument_text) <= 16_384 && valid_age(max_age_ms) {
    False ->
      Error(#(
        "mcp",
        "arguments exceed 16 KiB or max_age_ms is outside 0..2678400000",
      ))
    True -> {
      use config <- result.try(read(context, served, server))
      events_config.with_endpoint(
        server,
        config,
        identity.of(context.storage, context.session),
        fn(connection) {
          use descriptors <- result.try(
            events_wire.list(connection.client, connection.call_timeout)
            |> result.map_error(events_wire.failure_text),
          )
          use descriptor <- result.try(
            list.find(descriptors, fn(event) { event.name == name })
            |> result.replace_error("unknown MCP event type"),
          )
          use delivery <- result.try(
            events_wire.delivery(descriptor)
            |> result.replace_error(
              "this event type offers neither push nor poll delivery",
            ),
          )
          use bootstrap <- result.try(
            bootstrap(connection, descriptor, delivery, arguments, max_age_ms)
            |> result.map_error(events_wire.failure_text),
          )
          use subscription <- result.map(events_ledger.create(
            context.storage,
            context.session,
            served.source,
            server,
            config.fingerprint,
            name,
            argument_text,
            max_age_ms,
            bootstrap,
            limits,
          ))
          json.object([
            #("delivery", json.string(events_wire.delivery_name(delivery))),
            ..subscription_fields(subscription)
          ])
        },
      )
      |> failed
    }
  }
}

/// The position a new subscription starts from, read the way it is
/// delivered: a null-cursor poll, or a stream opened from null and cancelled
/// once confirmed. The stream's batch is due at once, so the daemon's own
/// stream opens from that position without waiting.
fn bootstrap(
  connection: endpoint.Endpoint,
  descriptor: events_wire.Descriptor,
  delivery: events_wire.Delivery,
  arguments: Dynamic,
  max_age_ms: Option(Int),
) -> Result(events_wire.Batch, client.Failure) {
  case delivery {
    events_wire.Poll ->
      events_wire.poll(
        connection.client,
        descriptor,
        arguments,
        None,
        max_age_ms,
        connection.call_timeout,
      )
    events_wire.Push -> {
      use #(stream, batch) <- result.map(events_wire.stream(
        connection.client,
        descriptor,
        arguments,
        None,
        max_age_ms,
        connection.call_timeout,
      ))
      events_wire.close(stream, "the subscription is saved")
      events_wire.Batch(..batch, next_poll_ms: 0)
    }
  }
}

fn valid_age(age: Option(Int)) -> Bool {
  case age {
    None -> True
    Some(ms) -> ms >= 0 && ms <= 2_678_400_000
  }
}

fn encode_descriptor(event: events_wire.Descriptor) -> json.Json {
  json.object([
    #("name", json.string(event.name)),
    #("description", json.string(event.description)),
    #("delivery", json.array(event.delivery, json.string)),
    #("inputSchema", types.encode_value(event.input_schema)),
    #("payloadSchema", types.encode_value(event.payload_schema)),
  ])
}

fn encode_subscription(sub: events_ledger.Subscription) -> json.Json {
  json.object(subscription_fields(sub))
}

/// A subscription of the other source, listed because the session has its
/// extension off: nothing delivers it, which its status and detail say.
fn turned_off(sub: events_ledger.Subscription) -> List(#(String, json.Json)) {
  subscription_fields(
    events_ledger.Subscription(
      ..sub,
      detail: Some(origin.turned_off(sub.source)),
    ),
  )
  |> list.key_set("status", json.string("unavailable"))
}

/// A subscription as the routes report it. Which mode delivers it is chosen
/// each time the daemon opens it, so only `subscribe` reports one.
fn subscription_fields(
  sub: events_ledger.Subscription,
) -> List(#(String, json.Json)) {
  [
    #("id", json.string(sub.id)),
    #("origin", json.string(origin.name(sub.source))),
    #("server", json.string(sub.server)),
    #("name", json.string(sub.name)),
    #(
      "arguments",
      json.parse(sub.arguments, decode.dynamic)
        |> result.map(types.encode_value)
        |> result.unwrap(json.null()),
    ),
    #("cursor", json.nullable(sub.cursor, json.string)),
    #("max_age_ms", json.nullable(sub.max_age_ms, json.int)),
    #("next_at", json.int(sub.next_at)),
    #("status", json.string(events_ledger.status_name(sub.status))),
    #("detail", json.nullable(sub.detail, json.string)),
    #("truncated", json.bool(sub.truncated)),
    #("filtered", json.bool(sub.filtered)),
    #("filter", json.nullable(sub.filter, json.string)),
  ]
}
