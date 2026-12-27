//// The MCP subscription routes a kernel calls (resources, channels, and events
//// with their filters), for configured and editor servers.
////
//// Defects: a route that reads or removes another session's subscription; one
//// that stores a subscription to a server the caller's source does not have;
//// and a storage failure answered as though the session held nothing.

import albedo/assembly/composition/mcp/event_subscriptions
import albedo/assembly/composition/mcp/fake_server
import albedo/assembly/composition/mcp/payload
import albedo/assembly/composition/mcp_owner_support
import albedo/records/storage/inbox
import albedo/support/store_fixture
import albedo_ext_mcp/channels/channels_config
import albedo_ext_mcp/channels/channels_ledger
import albedo_ext_mcp/channels/channels_manager
import albedo_ext_mcp/channels/channels_rpc
import albedo_ext_mcp/events/events_config
import albedo_ext_mcp/events/events_ledger
import albedo_ext_mcp/events/events_rpc
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/resources/resources_ledger
import albedo_ext_mcp/resources/resources_manager
import albedo_ext_mcp/resources/resources_rpc
import albedo_ext_mcp/servers/origin
import albedo_protect
import albedo_sdk/editor_mcp
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

const session = "fake-session-1"

/// The resource routes answer and remove only the calling session's own
/// subscriptions, and refuse a server that is not configured before storing
/// anything (the test home configures none).
pub fn the_resource_routes_keep_to_the_calling_session_test() -> Nil {
  let #(db, _) = event_subscriptions.start_store(["route-owner", "route-other"])
  let scope = storage.new(db, "mcp", resources_ledger.tables)
  let assert Ok(_) = resources_ledger.initialise(scope)
  let assert Ok(_) =
    resources_ledger.subscribe(
      scope,
      "route-owner",
      origin.Configured,
      "docs",
      "file:///a",
    )
  let assert Ok(_) =
    resources_ledger.subscribe(
      scope,
      "route-other",
      origin.Configured,
      "docs",
      "file:///b",
    )
  let context = mcp_owner_support.route_context(db, scope, "route-owner")
  let answer = fn(method: String, fields: List(#(String, json.Json))) {
    resources_rpc.handler(origin.Configured, event_subscriptions.no_editor())(
      context,
      method,
      args(json.object(fields)),
    )
    |> result.map(fn(value) { args(value) })
  }
  let resource = fn(uri: String) {
    [#("server", json.string("docs")), #("uri", json.string(uri))]
  }
  let assert Ok(listed) = answer("mcp_resources.subscriptions", [])
  let assert Ok([held]) = decode.run(listed, decode.list(decode.dynamic))
  assert payload.field(held, "uri", decode.string) == "file:///a"
  assert payload.field(held, "status", decode.string) == "connecting"
  assert payload.field(held, "detail", decode.optional(decode.string)) == None
  // A name no configured server has is not_found, so the binding asks the
  // editor's route next.
  let assert Error(#("not_found", _)) =
    answer("mcp_resources.subscribe", [
      #("server", json.string("unconfigured")),
      #("uri", json.string("file:///c")),
    ])
  let assert Error(_) =
    answer("mcp_resources.subscribe", [#("server", json.string("docs"))])
  let assert Ok(mine) =
    resources_ledger.list(scope, "route-owner", origin.Configured)
  assert list.length(mine) == 1
  // Another session's subscription is not this one's to remove.
  let assert Ok(other) =
    answer("mcp_resources.unsubscribe", resource("file:///b"))
  assert decode.run(other, decode.bool) == Ok(False)
  let assert Ok(own) =
    answer("mcp_resources.unsubscribe", resource("file:///a"))
  assert decode.run(own, decode.bool) == Ok(True)
  assert resources_ledger.list(scope, "route-other", origin.Configured)
    |> result.map(list.length)
    == Ok(1)
  assert store.close(db) == Ok(Nil)
}

/// A 2026-07-28 HTTP server streams only the list changes a client
/// subscribes to, so the channel it declares is unusable, whether the server
/// is configured or an editor's.
pub fn a_modern_http_channel_is_unusable_from_either_source_test() -> Nil {
  let fake = fake_server.start(["--modern", "--channel"])
  let #(db, scope) = event_subscriptions.start_store([session])
  use <- albedo_protect.finally(after: fn() {
    let _closed = store.close(db)
    fake_server.stop(fake)
  })
  let seams =
    channels_manager.seams(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      fn(_, _) { channels_manager.Listening },
      event_subscriptions.no_editor(),
    )
  list.each(["http", "editor_http"], fn(kind) {
    let definition =
      payload.parsed(
        "{\"type\":\"" <> kind <> "\",\"url\":\"" <> fake.url <> "\"}",
      )
    let server =
      channels_config.Server("chat", definition, payload.parsed("{}"), "print")
    let assert Error(channels_manager.Unusable(reason)) =
      seams.open(session, server)
    assert string.contains(reason, "no stream for its channel")
  })
}

/// The resource listener names the session to an editor's server, which is
/// that session's alone, as the channel and Events listeners do.
pub fn a_resource_listener_names_the_session_to_an_editors_server_test() -> Nil {
  let fake = fake_server.start_with_resources()
  let #(db, scope) = event_subscriptions.start_store([session])
  use <- albedo_protect.finally(after: fn() {
    let _closed = store.close(db)
    fake_server.stop(fake)
  })
  let seams =
    resources_manager.seams(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      fn(_, _) { channels_manager.Listening },
      event_subscriptions.no_editor(),
    )
  let assert Ok(opened) =
    seams.open(
      origin.EditorServer("docs", session),
      event_subscriptions.config(fake.url),
    )
  opened.close()
  let methods = fake_server.assert_all_posts_name_session(fake, session, "")
  assert list.contains(methods, "server/discover")
}

/// An editor's server whose definition cannot be opened refuses a channel
/// subscription with why, storing nothing, before the settings are asked
/// whether its name may push.
pub fn an_unusable_editor_server_refuses_a_channel_subscription_test() -> Nil {
  let #(db, _) = event_subscriptions.start_store(["route-owner"])
  let scope = storage.new(db, "mcp", channels_ledger.tables)
  let assert Ok(_) = channels_ledger.initialise(scope)
  use <- albedo_protect.finally(after: fn() { store.close(db) })
  let chat = editor_mcp.McpServer("chat", "/bin/cat", [], [])
  let editor =
    events_config.Editor(
      fn(_) { Some([editor_mcp.Supplied(chat, "chat-endpoint")]) },
      fn(_) { Error("the workspace cannot be read") },
    )
  let context = mcp_owner_support.route_context(db, scope, "route-owner")
  let assert Error(#("mcp", reason)) =
    channels_rpc.handler(origin.Editor, editor)(
      context,
      "editor_mcp_channels.subscribe",
      args(json.object([#("server", json.string("chat"))])),
    )
  assert string.contains(reason, "the workspace cannot be read")
  assert channels_ledger.list(scope, "route-owner", origin.Editor) == Ok([])
}

/// A storage failure while an unsubscribe looks for the subscription is the
/// route's error, never an answer that the session held none.
pub fn an_unsubscribe_that_cannot_read_storage_fails_test() -> Nil {
  let #(db, scope) = event_subscriptions.start_store(["route-owner"])
  use <- albedo_protect.finally(after: fn() { store.close(db) })
  let assert Ok(Nil) =
    store_fixture.write(db, "DROP TABLE mcp_event_subscriptions", [])
  let context = mcp_owner_support.route_context(db, scope, "route-owner")
  let handler =
    events_rpc.handler(events_rpc.Served(
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      origin.Configured,
      event_subscriptions.no_editor(),
    ))
  let assert Error(#("mcp", _)) =
    handler(
      context,
      "mcp_events.unsubscribe",
      args(json.object([#("id", json.string("some-id"))])),
    )
  Nil
}

/// The editor's resource route stores a subscription to a server the
/// session's editor supplies while the session takes only `editor-mcp`, and
/// its updates reach the session; each route answers not_found for a name
/// only the other source has, so the binding asks the other.
pub fn the_editor_route_keeps_subscriptions_to_the_editors_servers_test() -> Nil {
  let #(db, _) = event_subscriptions.start_store(["route-owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let scope = storage.new(db, "mcp", resources_ledger.tables)
  let assert Ok(_) = resources_ledger.initialise(scope)
  let context = mcp_owner_support.route_context(db, scope, "route-owner")
  let docs = editor_mcp.McpServer("docs", "/bin/cat", [], [])
  let editor =
    events_config.Editor(
      fn(session) {
        case session {
          "route-owner" -> Some([editor_mcp.Supplied(docs, "docs-endpoint")])
          _ -> None
        }
      },
      fn(_) { Ok("/tmp") },
    )
  let call = fn(source, method, server) {
    let fields = [
      #("server", json.string(server)),
      #("uri", json.string("file:///a")),
    ]
    resources_rpc.handler(source, editor)(
      context,
      method,
      args(json.object(fields)),
    )
  }
  let assert Ok(stored) =
    call(origin.Editor, "editor_mcp_resources.subscribe", "docs")
  assert payload.field(args(stored), "origin", decode.string) == "editor"
  let assert Error(#("not_found", _)) =
    call(origin.Configured, "mcp_resources.subscribe", "docs")
  let assert Error(#("not_found", _)) =
    call(origin.Editor, "editor_mcp_resources.subscribe", "other")
  let assert Ok([held]) =
    resources_ledger.list(scope, "route-owner", origin.Editor)
  assert held.server == "docs"
  assert resources_ledger.post(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      origin.EditorServer("docs", "route-owner"),
      "file:///a",
    )
    == Ok(1)
  assert store.close(db) == Ok(Nil)
}

/// A route's arguments, as the kernel sends them.
fn args(value: json.Json) -> Dynamic {
  payload.parsed(json.to_string(value))
}

/// The filter routes save and clear a source, refuse a decision with nothing
/// held, and report the held batch's state.
pub fn the_filter_routes_carry_a_subscription_through_its_decisions_test() -> Nil {
  let #(db, scope) = event_subscriptions.start_store(["route-owner"])
  let sub = event_subscriptions.subscribe(scope, "route-owner", "route")
  let context = mcp_owner_support.route_context(db, scope, "route-owner")
  let route =
    events_rpc.handler(events_rpc.Served(
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      origin.Configured,
      event_subscriptions.no_editor(),
    ))
  let answer = fn(method: String, fields: List(#(String, json.Json))) {
    let assert Ok(value) = route(context, method, args(json.object(fields)))
    args(value)
  }
  let decide = fn(nonce: String, keep: List(String)) {
    [
      #("id", json.string(sub.id)),
      #("nonce", json.string(nonce)),
      #("keep", json.array(keep, json.string)),
    ]
  }
  // A decision needs a held batch, so it fails before any poll is filtered.
  assert result.is_error(route(
    context,
    "mcp_events.decide",
    args(json.object(decide("none", []))),
  ))
  let filtered =
    answer("mcp_events.set_filter", [
      #("id", json.string(sub.id)),
      #("source", json.string("def keep(event): return True")),
    ])
  assert payload.field(filtered, "filtered", decode.bool)
  assert payload.field(filtered, "filter", decode.optional(decode.string))
    == Some("def keep(event): return True")
  assert payload.field(filtered, "status", decode.string) == "active"
  let assert Ok(Some(subscription)) =
    events_ledger.get(scope, "route-owner", sub.id)
  let assert Ok(events_ledger.Dispatch(payload)) =
    events_ledger.accept(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      subscription,
      events_wire.Batch(
        [
          events_wire.Occurrence(
            "kept",
            "email.received",
            "2026-11-25T12:00:00Z",
            args(json.object([#("subject", json.string("hi"))])),
          ),
          events_wire.Occurrence(
            "dropped",
            "email.received",
            "2026-11-25T12:01:00Z",
            args(json.object([#("subject", json.string("no"))])),
          ),
        ],
        Some("next"),
        False,
        False,
        10_000,
      ),
    )
  assert event_subscriptions.frame_events(payload) == ["kept", "dropped"]
  // The nonce of another batch is refused, the held one is kept.
  assert result.is_error(route(
    context,
    "mcp_events.decide",
    args(json.object(decide("another", []))),
  ))
  let decided =
    answer(
      "mcp_events.decide",
      decide(event_subscriptions.frame_nonce(payload), ["kept"]),
    )
  assert payload.field(decided, "cursor", decode.optional(decode.string))
    == Some("next")
  let cleared =
    answer("mcp_events.clear_filter", [#("id", json.string(sub.id))])
  assert !payload.field(cleared, "filtered", decode.bool)
  assert payload.is_null(payload.field(cleared, "filter", decode.dynamic))
  // A loss reported after the clear is a late answer: nothing pauses.
  let late =
    answer("mcp_events.filter_lost", [
      #("id", json.string(sub.id)),
      #("reason", json.string("no filter installed in this kernel")),
    ])
  assert payload.field(late, "status", decode.string) == "active"
  // Losing an installed filter pauses the subscription and says why.
  let _ =
    answer("mcp_events.set_filter", [
      #("id", json.string(sub.id)),
      #("source", json.string("def keep(event): return True")),
    ])
  let lost =
    answer("mcp_events.filter_lost", [
      #("id", json.string(sub.id)),
      #("reason", json.string("kernel restarted")),
    ])
  assert payload.field(lost, "status", decode.string) == "paused"
  assert payload.field(lost, "detail", decode.optional(decode.string))
    == Some("event filter lost: kernel restarted")
  assert store.close(db) == Ok(Nil)
}
