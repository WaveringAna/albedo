//// A subscription is its session's, its source's and its server name's:
//// rows an older build saved, a configured server and an editor's of the
//// same name, and rows whose source's extension the session turned off,
//// through the real store, inbox and routes.
////
//// Defects: an older build's rows read as an editor's; a subscribe answered
//// with the other source's row; two sources' events sharing an inbox key,
//// so one replaces or holds the other; a row the session can neither list
//// nor remove once its source's extension is off.

import albedo/assembly/composition/mcp_owner_support
import albedo/assembly/composition/selection as composition_selection
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/transfer/moves
import albedo/records/transfer/transfers
import albedo/runtime/services/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_ext_mcp
import albedo_ext_mcp/channels/channels_ledger
import albedo_ext_mcp/channels/channels_rpc
import albedo_ext_mcp/events/events_config
import albedo_ext_mcp/events/events_ledger
import albedo_ext_mcp/events/events_rpc
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/extension as mcp
import albedo_ext_mcp/resources/resources_ledger
import albedo_ext_mcp/resources/resources_rpc
import albedo_ext_mcp/servers/origin
import albedo_model
import albedo_protect
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/kernel
import albedo_sdk/peers
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import sqlight

const session = "sources-session"

/// A store with one idle session that takes `defaults`, and the
/// extension's tables as `initialise` leaves them.
fn open(
  defaults: List(String),
  initialise: fn(store.Store) -> Nil,
) -> #(store.Store, storage.Storage) {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  let assert Ok(_) = store_fixture.publish_defaults(db, defaults)
  let assert Ok(_) =
    conversation.create(
      db,
      session_info.Info(
        session,
        "sources",
        "/tmp",
        "scripted",
        "m",
        albedo_model.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  initialise(db)
  let scope = storage.new(db, "mcp", ledger_tables())
  let assert Ok(_) = inbox.extension_inbox().initialise(scope)
  let assert Ok(_) = events_ledger.initialise(scope)
  let assert Ok(_) = channels_ledger.initialise(scope)
  let assert Ok(_) = resources_ledger.initialise(scope)
  #(db, scope)
}

fn ledger_tables() -> List(String) {
  list.flatten([
    events_ledger.tables,
    channels_ledger.tables,
    resources_ledger.tables,
  ])
}

fn fresh(_: store.Store) -> Nil {
  Nil
}

/// The tables as a build without editor subscriptions created them, each
/// with a row.
fn older(db: store.Store) -> Nil {
  list.each(
    [
      "CREATE TABLE mcp_channel_subscriptions (session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE, server TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'connecting' CHECK(status IN ('connecting','listening','unavailable')), detail TEXT, created_at INTEGER NOT NULL, PRIMARY KEY(session, server)) WITHOUT ROWID",
      "CREATE TABLE mcp_resource_subscriptions (session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE, server TEXT NOT NULL, uri TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'connecting' CHECK(status IN ('connecting','listening','unavailable')), detail TEXT, created_at INTEGER NOT NULL, PRIMARY KEY(session, server, uri)) WITHOUT ROWID",
      "CREATE INDEX mcp_resource_subscriptions_server ON mcp_resource_subscriptions(server, uri)",
      "CREATE TRIGGER mcp_resource_subscriptions_capacity BEFORE INSERT ON mcp_resource_subscriptions WHEN (SELECT count(*) FROM mcp_resource_subscriptions) >= 4096 OR (SELECT count(*) FROM mcp_resource_subscriptions WHERE session=NEW.session) >= 64 BEGIN SELECT RAISE(ABORT, 'MCP resource subscription capacity exceeded'); END",
      "CREATE TABLE mcp_event_subscriptions (id TEXT PRIMARY KEY, session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE, server TEXT NOT NULL, fingerprint TEXT NOT NULL, name TEXT NOT NULL, arguments TEXT NOT NULL, cursor TEXT, max_age_ms INTEGER, next_at INTEGER NOT NULL, failures INTEGER NOT NULL DEFAULT 0 CHECK(failures >= 0), status TEXT NOT NULL DEFAULT 'active' CHECK(status IN ('active','paused')), detail TEXT, truncated INTEGER NOT NULL DEFAULT 0 CHECK(truncated IN (0,1)), seen TEXT NOT NULL DEFAULT '[]', seen_bytes INTEGER NOT NULL DEFAULT 2 CHECK(seen_bytes >= 0), created_at INTEGER NOT NULL, filtered INTEGER NOT NULL DEFAULT 0 CHECK(filtered IN (0,1)), filter TEXT, pending TEXT)",
      "INSERT INTO mcp_channel_subscriptions(session,server,status,detail,created_at) VALUES('sources-session','chat','listening',NULL,1)",
      "INSERT INTO mcp_resource_subscriptions(session,server,uri,status,detail,created_at) VALUES('sources-session','docs','file:///a','unavailable','why',2)",
      "INSERT INTO mcp_event_subscriptions(id,session,server,fingerprint,name,arguments,next_at,created_at) VALUES('old-event','sources-session','mail','print','email.received','{}',0,3)",
    ],
    fn(statement) {
      let assert Ok(Nil) = store_fixture.write(db, statement, [])
    },
  )
}

/// Rows an older build saved are configured servers'. A configured
/// subscribe is answered with them, and an editor's subscription to the same
/// name is one of its own.
pub fn rows_an_older_build_saved_are_configured_servers_test() -> Nil {
  let #(db, scope) = open(["mcp", "editor-mcp"], older)
  let assert Ok([chat]) =
    channels_ledger.list(scope, session, origin.Configured)
  assert chat.server == "chat"
  assert chat.status == channels_ledger.Listening
  let assert Ok([docs]) =
    resources_ledger.list(scope, session, origin.Configured)
  assert #(docs.uri, docs.detail) == #("file:///a", Some("why"))
  let assert Ok([mail]) = events_ledger.list(scope, session, origin.Configured)
  assert mail.id == "old-event"
  assert channels_ledger.subscribe(scope, session, origin.Configured, "chat")
    == Ok(chat)
  assert resources_ledger.subscribe(
      scope,
      session,
      origin.Configured,
      "docs",
      "file:///a",
    )
    == Ok(docs)
  let assert Ok(editor_chat) =
    channels_ledger.subscribe(scope, session, origin.Editor, "chat")
  assert editor_chat.source == origin.Editor
  let assert Ok(editor_docs) =
    resources_ledger.subscribe(
      scope,
      session,
      origin.Editor,
      "docs",
      "file:///a",
    )
  assert editor_docs.source == origin.Editor
  assert channels_ledger.list(scope, session, origin.Configured) == Ok([chat])
  assert channels_ledger.list(scope, session, origin.Editor)
    == Ok([editor_chat])
  assert resources_ledger.list(scope, session, origin.Configured) == Ok([docs])
  assert resources_ledger.list(scope, session, origin.Editor)
    == Ok([editor_docs])
  assert events_ledger.list(scope, session, origin.Editor) == Ok([])
  assert store.close(db) == Ok(Nil)
}

/// A configured server added under the name of an editor's server the
/// session already subscribes to is a subscription of its own, and the
/// reverse; removing or reporting on one leaves the other.
pub fn each_source_holds_its_own_subscription_to_a_name_test() -> Nil {
  let #(db, scope) = open(["mcp", "editor-mcp"], fresh)
  let assert Ok(editor_chat) =
    channels_ledger.subscribe(scope, session, origin.Editor, "chat")
  let assert Ok(configured_chat) =
    channels_ledger.subscribe(scope, session, origin.Configured, "chat")
  assert configured_chat.source == origin.Configured
  assert channels_ledger.subscribe(scope, session, origin.Editor, "chat")
    == Ok(editor_chat)
  let assert Ok(configured_docs) =
    resources_ledger.subscribe(
      scope,
      session,
      origin.Configured,
      "docs",
      "file:///a",
    )
  let assert Ok(editor_docs) =
    resources_ledger.subscribe(
      scope,
      session,
      origin.Editor,
      "docs",
      "file:///a",
    )
  assert editor_docs.source == origin.Editor
  assert configured_docs.source == origin.Configured
  let why = Some("the editor does not supply it")
  assert channels_ledger.report(
      scope,
      session,
      origin.EditorServer("chat", session),
      channels_ledger.Unavailable,
      why,
    )
    == Ok(Nil)
  assert channels_ledger.list(scope, session, origin.Configured)
    == Ok([configured_chat])
  assert channels_ledger.unsubscribe(scope, session, origin.Editor, "chat")
    == Ok(True)
  assert channels_ledger.list(scope, session, origin.Configured)
    == Ok([configured_chat])
  assert resources_ledger.unsubscribe(
      scope,
      session,
      origin.Configured,
      "docs",
      "file:///a",
    )
    == Ok(True)
  assert resources_ledger.list(scope, session, origin.Editor)
    == Ok([editor_docs])
  assert store.close(db) == Ok(Nil)
}

/// An event from each source's server of one name is held and kept under
/// a key of its own: neither replaces the other in the inbox.
pub fn each_source_keeps_its_own_inbox_key_test() -> Nil {
  let #(db, scope) = open(["mcp", "editor-mcp"], fresh)
  let deliverable = fn(connection, session, source) {
    selection.deliverable_in(
      scope,
      connection,
      session,
      origin.extension(source),
    )
  }
  let configured = origin.ConfiguredServer("docs")
  let editor = origin.EditorServer("docs", session)
  list.each([origin.Configured, origin.Editor], fn(source) {
    let assert Ok(_) =
      resources_ledger.subscribe(scope, session, source, "docs", "file:///a")
    let assert Ok(_) = channels_ledger.subscribe(scope, session, source, "docs")
  })
  list.each([configured, editor], fn(server) {
    let assert Ok(1) =
      resources_ledger.post(
        scope,
        inbox.extension_inbox(),
        deliverable,
        server,
        "file:///a",
      )
    let assert Ok(True) =
      channels_ledger.post(
        scope,
        inbox.extension_inbox(),
        deliverable,
        session,
        server,
        "[mcp:docs]\nhello",
        1500,
      )
  })
  let assert Ok(keys) =
    store_fixture.read(
      db,
      "SELECT key FROM mail WHERE recipient=? ORDER BY key",
      [sqlight.text(session)],
      decode.field(0, decode.optional(decode.string), decode.success),
    )
  assert list.length(keys) == 4
  assert list.length(list.unique(keys)) == 4
  assert store.close(db) == Ok(Nil)
}

/// A daemon whose session's editor supplies no servers.
fn no_editor() -> events_config.Editor {
  events_config.Editor(editor_mcp.no_servers(), fn(_) {
    Error("no editor in this test")
  })
}

/// One stored subscription of each kind from `source`.
fn subscribe_each(scope: storage.Storage, source: origin.Source) -> Nil {
  let assert Ok(_) = channels_ledger.subscribe(scope, session, source, "chat")
  let assert Ok(_) =
    resources_ledger.subscribe(scope, session, source, "docs", "file:///a")
  let assert Ok(_) =
    events_ledger.create(
      scope,
      session,
      source,
      "mail",
      "print",
      "email.received",
      "{}",
      None,
      events_wire.Batch([], Some("cursor-0"), False, False, 1),
      events_ledger.default_limits(),
    )
  Nil
}

/// `source`'s routes as the session calls them: the route's name is
/// `<prefix>_<kind>.<method>`.
fn call(
  db: store.Store,
  scope: storage.Storage,
  source: origin.Source,
  kind: String,
  method: String,
  fields: List(#(String, json.Json)),
) -> Dynamic {
  let context = mcp_owner_support.route_context(db, scope, session)
  let handler = case kind {
    "channels" -> channels_rpc.handler(source, no_editor())
    "resources" -> resources_rpc.handler(source, no_editor())
    _ ->
      events_rpc.handler(events_rpc.Served(
        inbox.extension_inbox(),
        fn(_, _, _) { True },
        source,
        no_editor(),
      ))
  }
  let name = origin.routes(source) <> "_" <> kind <> "." <> method
  let assert Ok(answer) =
    handler(context, name, json_input(json.object(fields)))
  json_input(answer)
}

fn json_input(value: json.Json) -> Dynamic {
  let assert Ok(parsed) = json.parse(json.to_string(value), decode.dynamic)
  parsed
}

/// The rows a route lists, as #(origin, status, detail).
fn listed(answer: Dynamic) -> List(#(String, String, String)) {
  let assert Ok(rows) =
    decode.run(
      answer,
      decode.list({
        use source <- decode.field("origin", decode.string)
        use status <- decode.field("status", decode.string)
        use detail <- decode.field("detail", decode.optional(decode.string))
        decode.success(#(source, status, option.unwrap(detail, "")))
      }),
    )
  rows
}

/// With `off`'s extension turned off for the session, `on`'s routes list
/// `off`'s rows as unavailable, naming the extension, and remove them.
fn removable_while_off(
  on: origin.Source,
  off: origin.Source,
  defaults: List(String),
) -> Nil {
  let #(db, scope) = open(defaults, fresh)
  subscribe_each(scope, off)
  let other = origin.name(off)
  let shown = fn(kind) {
    call(db, scope, on, kind, "subscriptions", [])
    |> listed
    |> list.filter(fn(row) { row.0 == other })
  }
  list.each(["channels", "resources", "events"], fn(kind) {
    let assert [#(_, "unavailable", detail)] = shown(kind)
    assert string.contains(detail, origin.extension(off))
  })
  assert call(db, scope, on, "channels", "unsubscribe", [
      #("server", json.string("chat")),
    ])
    == dynamic.bool(True)
  assert call(db, scope, on, "resources", "unsubscribe", [
      #("server", json.string("docs")),
      #("uri", json.string("file:///a")),
    ])
    == dynamic.bool(True)
  let assert Ok([event]) = events_ledger.list(scope, session, off)
  assert call(db, scope, on, "events", "unsubscribe", [
      #("id", json.string(event.id)),
    ])
    == dynamic.bool(True)
  assert channels_ledger.list(scope, session, off) == Ok([])
  assert resources_ledger.list(scope, session, off) == Ok([])
  assert events_ledger.list(scope, session, off) == Ok([])
  assert store.close(db) == Ok(Nil)
}

pub fn editor_rows_stay_removable_with_editor_mcp_off_test() -> Nil {
  removable_while_off(origin.Configured, origin.Editor, ["mcp"])
}

pub fn configured_rows_stay_removable_with_mcp_off_test() -> Nil {
  removable_while_off(origin.Editor, origin.Configured, ["editor-mcp"])
}

/// The saved selection decides which route lists a source's rows, so while
/// a session still runs the routes of an extension it turned off, until its
/// next reload, each row is listed once: by the other source's routes.
pub fn a_row_has_one_route_while_a_reload_is_pending_test() -> Nil {
  let #(db, scope) = open(["mcp"], fresh)
  subscribe_each(scope, origin.Editor)
  subscribe_each(scope, origin.Configured)
  list.each(["channels", "resources", "events"], fn(kind) {
    let origins = fn(source) {
      call(db, scope, source, kind, "subscriptions", [])
      |> listed
      |> list.map(fn(row) { row.0 })
      |> list.sort(string.compare)
    }
    assert origins(origin.Configured) == ["configured", "editor"]
    assert origins(origin.Editor) == []
  })
  assert store.close(db) == Ok(Nil)
}

/// While both extensions are on, each route lists and removes only its own
/// source's rows.
pub fn each_route_keeps_to_its_source_while_both_are_on_test() -> Nil {
  let #(db, scope) = open(["mcp", "editor-mcp"], fresh)
  subscribe_each(scope, origin.Editor)
  assert call(db, scope, origin.Configured, "channels", "subscriptions", [])
    |> listed
    == []
  assert call(db, scope, origin.Configured, "channels", "unsubscribe", [
      #("server", json.string("chat")),
    ])
    == dynamic.bool(False)
  let assert Ok([_]) = channels_ledger.list(scope, session, origin.Editor)
  assert store.close(db) == Ok(Nil)
}

/// A session whose editor supplies no server, because it attached with
/// none or had none before a restart, still gets the subscription
/// routes while it holds subscriptions they serve: its editor's, and
/// configured servers' while it has `mcp` off. It gets no instructions and
/// no route to servers. One holding none of those gets nothing.
pub fn a_session_without_editor_servers_keeps_the_routes_to_its_subscriptions_test() -> Nil {
  let subscription_routes = [
    "editor_mcp_events", "editor_mcp_channels", "editor_mcp_resources",
  ]
  let prepared = fn(db, overlay, defaults) {
    mcp_owner_support.prepare_editor_for(db, session, overlay, defaults)
    |> option.map(fn(managed: extension.Managed) {
      #(list.map(managed.routes, fn(route) { route.0 }), managed.instructions)
    })
  }
  let empty =
    Some(
      editor_mcp.Overlay(
        [],
        fn(_, _) { None },
        fn(_, _, _) { Nil },
        fn(_) { Nil },
        fn(_, _) { Nil },
      ),
    )
  let both = ["mcp", "editor-mcp"]
  let #(db, scope) = open(both, fresh)
  assert prepared(db, None, both) == None
  subscribe_each(scope, origin.Configured)
  assert prepared(db, None, both) == None
  subscribe_each(scope, origin.Editor)
  assert prepared(db, None, both) == Some(#(subscription_routes, ""))
  assert prepared(db, empty, both) == Some(#(subscription_routes, ""))
  assert store.close(db) == Ok(Nil)

  let #(db, scope) = open(["editor-mcp"], fresh)
  subscribe_each(scope, origin.Configured)
  assert prepared(db, None, ["editor-mcp"]) == Some(#(subscription_routes, ""))
  assert store.close(db) == Ok(Nil)
}

/// With no server configured, `mcp` prepares what an editor session without
/// servers does: nothing, or the routes alone while the session holds
/// subscriptions they serve. It brings no binding, module or instructions, so
/// the extension being on by default costs such a session nothing.
pub fn a_session_without_configured_servers_carries_only_its_subscription_routes_test() -> Nil {
  let #(db, scope) = open(["mcp"], fresh)
  let prepared = fn() {
    mcp_owner_support.prepare_configured_for(db, session, ["mcp"])
    |> option.map(fn(managed: extension.Managed) {
      #(
        list.map(managed.routes, fn(route) { route.0 }),
        managed.instructions,
        managed.python_modules,
      )
    })
  }
  assert prepared() == None
  subscribe_each(scope, origin.Configured)
  assert prepared()
    == Some(#(["mcp_events", "mcp_channels", "mcp_resources"], "", []))
  assert store.close(db) == Ok(Nil)
}

/// A session whose editor supplies no servers carries nothing of the editor's
/// subscriptions: `editor-mcp` installs no tool of routes or instructions.
/// One whose editor supplies servers carries the three subscription routes
/// and their instructions with the editor's binding.
pub fn editor_subscriptions_join_only_a_session_with_editor_servers_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let editor = albedo_ext_mcp.editor_extension()
  let assert Ok(#([installed], [])) =
    extension.install(
      [editor],
      [editor.name],
      [],
      extension.Startup(
        inbox.extension_inbox(),
        fn(_, _, _) { Nil },
        composition_selection.capability([editor], [editor.name]),
        peers.empty(),
        extension.unscoped(ledger),
        kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
        editor_mcp.no_servers(),
      ),
    )
  assert store.close(ledger) == Ok(Nil)
  assert !list.any(installed.plugins, fn(plugin) {
    case plugin {
      extension.ToolPlugin(_) -> True
      _ -> False
    }
  })
  let control = scratch.directory("albedo-mcp-sources-")
  let overlay =
    editor_mcp.Overlay(
      [mcp_owner_support.fake_editor_server("docs", control)],
      fn(_, _) { None },
      fn(_, _, _) { Nil },
      fn(_) { Nil },
      fn(_, _) { Nil },
    )
  let #(managed, _) =
    mcp_owner_support.prepare_editor(overlay, process.new_subject())
  use <- albedo_protect.finally(after: fn() {
    managed.close()
    scratch.cleanup(control)
  })
  let routes = list.map(managed.routes, fn(route) { route.0 })
  list.each(
    [
      "editor_mcp", "editor_mcp_events", "editor_mcp_channels",
      "editor_mcp_resources",
    ],
    fn(name) {
      assert list.contains(routes, name)
    },
  )
  list.each(
    [
      mcp.event_instructions,
      mcp.channel_instructions,
      mcp.resource_instructions,
    ],
    fn(text) {
      assert string.contains(managed.instructions, text)
    },
  )
  assert managed.shared_python_modules == ["mcp"]
}
