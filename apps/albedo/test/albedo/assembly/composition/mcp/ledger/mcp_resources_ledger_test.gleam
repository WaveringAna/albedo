//// Resource subscriptions and what one update becomes in the inboxes of the
//// sessions that watch it, through the real store and inbox.
////
//// Defects: an update posted to a session that does not watch it, watches
//// another server's URI, unsubscribed, or stopped taking MCP events; an
//// update to a resource under a watched one not reaching it, or one beside
//// it reaching it; a burst of updates to one URI stored as more than one
//// waiting letter; a session holding more subscriptions than it may, or an
//// empty, oversized or multi-line URI kept; the daemon holding more
//// subscriptions than it reads, by subscribing or any other insert; a new
//// subscriber to a watched URI shown as connecting while it is watched.

import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/transfer/moves
import albedo/records/transfer/transfers
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_mcp/channels/channels_ledger
import albedo_ext_mcp/resources/resources_ledger as ledger
import albedo_ext_mcp/servers/origin
import albedo_model
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import sqlight

const watcher = "resource-watcher"

const bystander = "resource-bystander"

fn open() -> #(store.Store, storage.Storage) {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  // Updates reach only sessions where `mcp` is enabled.
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp"])
  list.each([watcher, bystander], create(db, _))
  let scope = storage.new(db, "mcp", ledger.tables)
  let assert Ok(_) = inbox.extension_inbox().initialise(scope)
  let assert Ok(_) = ledger.initialise(scope)
  #(db, scope)
}

fn create(db: store.Store, session: String) -> Nil {
  let assert Ok(_) =
    conversation.create(
      db,
      session_info.Info(
        session,
        "resources",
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
  Nil
}

/// Posts one update to `uri` on `server` as the extension does.
fn post(
  scope: storage.Storage,
  server: String,
  uri: String,
) -> Result(Int, String) {
  post_to(scope, origin.ConfiguredServer(server), uri)
}

fn post_to(
  scope: storage.Storage,
  server: origin.Origin,
  uri: String,
) -> Result(Int, String) {
  ledger.post(
    scope,
    inbox.extension_inbox(),
    fn(connection, session, source) {
      selection.deliverable_in(
        scope,
        connection,
        session,
        origin.extension(source),
      )
    },
    server,
    uri,
  )
}

/// The bodies of the letters still waiting for `session`, in the order the
/// session receives them: by queue position, as the inbox reads them.
fn waiting(db: store.Store, session: String) -> List(String) {
  let assert Ok(read) =
    store_fixture.read(
      db,
      "SELECT body FROM mail WHERE recipient=? AND dropped_at IS NULL ORDER BY position,created_at,id",
      [sqlight.text(session)],
      decode.field(0, decode.string, decode.success),
    )
  read
}

pub fn an_update_reaches_only_the_sessions_that_watch_it_test() -> Nil {
  let #(db, scope) = open()
  assert post(scope, "fake", "file:///docs/a.md") == Ok(0)
  let assert Ok(subscribed) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", "file:///docs")
  assert subscribed.status == channels_ledger.Connecting
  // Subscribing again answers the one stored.
  assert ledger.subscribe(
      scope,
      watcher,
      origin.Configured,
      "fake",
      "file:///docs",
    )
    == Ok(subscribed)
  let assert Ok(_) =
    ledger.subscribe(
      scope,
      bystander,
      origin.Configured,
      "other",
      "file:///docs",
    )
  // The server sends updates for every URI its sessions watch: one reaches
  // only the sessions whose own subscription covers it.
  let assert Ok(_) =
    ledger.subscribe(
      scope,
      bystander,
      origin.Configured,
      "fake",
      "file:///elsewhere",
    )
  // A resource under the watched one reaches it; one beside it does not.
  assert post(scope, "fake", "file:///docs/a.md") == Ok(1)
  assert post(scope, "fake", "file:///docsy") == Ok(0)
  assert post(scope, "fake", "file:///docs") == Ok(1)
  let assert [first, second] = waiting(db, watcher)
  assert string.starts_with(first, "[mcp:fake uri=\"file:///docs/a.md\"]")
  assert string.starts_with(second, "[mcp:fake uri=\"file:///docs\"]")
  assert waiting(db, bystander) == []
  assert ledger.unsubscribe(
      scope,
      watcher,
      origin.Configured,
      "fake",
      "file:///docs",
    )
    == Ok(True)
  assert ledger.unsubscribe(
      scope,
      watcher,
      origin.Configured,
      "fake",
      "file:///docs",
    )
    == Ok(False)
  assert post(scope, "fake", "file:///docs") == Ok(0)
  assert store.close(db) == Ok(Nil)
}

/// One session's full inbox costs only that session its letter: the others
/// it reaches are still woken.
pub fn a_full_inbox_does_not_roll_back_other_wakes_test() -> Nil {
  let #(db, scope) = open()
  let assert Ok(_) =
    ledger.subscribe(scope, bystander, origin.Configured, "fake", "file:///a")
  let assert Ok(_) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", "file:///a")
  let assert Ok(_) =
    store_fixture.write(
      db,
      "WITH RECURSIVE n(v) AS (SELECT 1 UNION ALL SELECT v+1 FROM n WHERE v<1000) INSERT INTO mail(id,recipient,sender_name,kind,body,position,deliver,created_at) SELECT 'full-'||v,?,'outside','event','queued',v,'wait',0 FROM n",
      [sqlight.text(bystander)],
    )
  assert post(scope, "fake", "file:///a") == Ok(1)
  assert list.length(waiting(db, watcher)) == 1
  assert store.close(db) == Ok(Nil)
}

/// A newer update to one URI replaces the one still waiting, so a burst
/// leaves one letter however long the session is busy.
pub fn a_burst_of_updates_leaves_one_waiting_letter_test() -> Nil {
  let #(db, scope) = open()
  let assert Ok(_) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", "file:///a")
  let assert Ok(_) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", "file:///b")
  let posts =
    int.range(from: 0, to: 50, with: [], run: fn(posts, n) {
      let uri = case n % 2 {
        0 -> "file:///a"
        _ -> "file:///b"
      }
      [post(scope, "fake", uri), ..posts]
    })
  assert list.all(posts, fn(posted) { posted == Ok(1) })
  assert list.length(waiting(db, watcher)) == 2
  assert store.close(db) == Ok(Nil)
}

pub fn a_session_that_stopped_taking_mcp_events_gets_none_test() -> Nil {
  let #(db, scope) = open()
  let assert Ok(_) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", "file:///a")
  let assert Ok(_) = store_fixture.publish_defaults(db, [])
  assert post(scope, "fake", "file:///a") == Ok(0)
  assert waiting(db, watcher) == []
  // The subscription stays for when it opts in again.
  assert ledger.watches(scope)
    == Ok([ledger.Watch(watcher, origin.ConfiguredServer("fake"), "file:///a")])
  assert store.close(db) == Ok(Nil)
}

pub fn a_session_watches_a_bounded_number_of_valid_uris_test() -> Nil {
  let #(db, scope) = open()
  let assert Error(_) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", "")
  let assert Error(_) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", "file:///a\nb")
  let assert Error(_) =
    ledger.subscribe(
      scope,
      watcher,
      origin.Configured,
      "fake",
      string.repeat("x", 2049),
    )
  let uris =
    int.range(from: 0, to: ledger.per_session, with: [], run: fn(uris, n) {
      ["file:///" <> int.to_string(n), ..uris]
    })
  list.each(uris, fn(uri) {
    let assert Ok(_) =
      ledger.subscribe(scope, watcher, origin.Configured, "fake", uri)
  })
  let assert Error(_) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", "file:///more")
  // One it already holds is still answered at the limit.
  let assert [held, ..] = uris
  let assert Ok(_) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", held)
  assert store.close(db) == Ok(Nil)
}

/// The daemon holds `overall` subscriptions at most, however they arrive
/// (a session moved in writes its rows directly), and every one it holds is
/// read: an update to the row read last still reaches its session.
pub fn the_daemon_holds_a_bounded_number_of_subscriptions_test() -> Nil {
  let #(db, scope) = open()
  let sessions = ledger.overall / ledger.per_session
  int.range(from: 0, to: sessions, with: Nil, run: fn(_, n) {
    create(db, "filler-" <> string.pad_start(int.to_string(n), 2, "0"))
  })
  let assert Ok(_) =
    store_fixture.write(
      db,
      "WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM n WHERE i+1<?) INSERT INTO mcp_resource_subscriptions(session,server,uri,status,created_at) SELECT printf('filler-%02d',i/?),'fake',printf('file:///%04d',i),'connecting',0 FROM n",
      [sqlight.int(ledger.overall), sqlight.int(ledger.per_session)],
    )
  let assert Ok(all) = ledger.watches(scope)
  assert list.length(all) == ledger.overall
  assert post(scope, "fake", "file:///4095") == Ok(1)
  let assert Error(_) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", "file:///more")
  let assert Error(_) =
    store_fixture.write(
      db,
      "INSERT INTO mcp_resource_subscriptions(session,server,uri,status,created_at) VALUES(?,'fake','file:///moved','connecting',0)",
      [sqlight.text(watcher)],
    )
  assert ledger.unsubscribe(
      scope,
      "filler-00",
      origin.Configured,
      "fake",
      "file:///0000",
    )
    == Ok(True)
  let assert Ok(_) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", "file:///more")
  assert store.close(db) == Ok(Nil)
}

/// A report shows on every session's subscription to that URI, a session
/// that subscribes to a URI already watched starts with its status, and
/// ending a session removes what it held.
pub fn a_report_reaches_every_subscriber_of_the_uri_test() -> Nil {
  let #(db, scope) = open()
  let assert Ok(_) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", "file:///a")
  let assert Ok(_) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", "file:///b")
  assert ledger.report(
      scope,
      origin.ConfiguredServer("fake"),
      ["file:///a"],
      channels_ledger.Listening,
      None,
    )
    == Ok(Nil)
  let why = Some("the server did not agree to watch it")
  assert ledger.report(
      scope,
      origin.ConfiguredServer("fake"),
      ["file:///b"],
      channels_ledger.Unavailable,
      why,
    )
    == Ok(Nil)
  let assert Ok(late) =
    ledger.subscribe(scope, bystander, origin.Configured, "fake", "file:///a")
  assert late.status == channels_ledger.Listening
  let assert Ok([a, b]) = ledger.list(scope, watcher, origin.Configured)
  assert #(a.status, b.status, b.detail)
    == #(channels_ledger.Listening, channels_ledger.Unavailable, why)
  assert ledger.end_session(scope, watcher) == Ok(Nil)
  assert ledger.list(scope, watcher, origin.Configured) == Ok([])
  assert ledger.watches(scope)
    == Ok([
      ledger.Watch(bystander, origin.ConfiguredServer("fake"), "file:///a"),
    ])
  assert store.close(db) == Ok(Nil)
}

/// An editor's server is its session's alone: its updates reach only that
/// session's subscriptions, while it takes `editor-mcp`, and its reports
/// and a new subscriber's starting status never mix with another session's
/// server of the same name.
pub fn an_editor_servers_resources_are_its_sessions_alone_test() -> Nil {
  let #(db, scope) = open()
  let mine = origin.EditorServer("fake", watcher)
  let theirs = origin.EditorServer("fake", bystander)
  let assert Ok(subscribed) =
    ledger.subscribe(scope, watcher, origin.Editor, "fake", "file:///a")
  assert subscribed.source == origin.Editor
  assert ledger.report(
      scope,
      mine,
      ["file:///a"],
      channels_ledger.Listening,
      None,
    )
    == Ok(Nil)
  let assert Ok([listening]) = ledger.list(scope, watcher, origin.Editor)
  assert listening.status == channels_ledger.Listening
  let assert Ok(late) =
    ledger.subscribe(scope, bystander, origin.Editor, "fake", "file:///a")
  assert late.status == channels_ledger.Connecting
  let assert Ok(_) =
    ledger.subscribe(scope, bystander, origin.Configured, "other", "file:///a")
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  assert post_to(scope, mine, "file:///a") == Ok(1)
  assert post_to(scope, theirs, "file:///a") == Ok(1)
  assert post(scope, "fake", "file:///a") == Ok(0)
  assert post(scope, "other", "file:///a") == Ok(0)
  assert list.length(waiting(db, watcher)) == 1
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp"])
  assert post_to(scope, mine, "file:///a") == Ok(0)
  assert post(scope, "other", "file:///a") == Ok(1)
  assert store.close(db) == Ok(Nil)
}

/// The URIs `table` keeps subscriptions to.
fn uris_in(db: store.Store, table: String) -> List(String) {
  let assert Ok(uris) =
    store_fixture.read(
      db,
      "SELECT uri FROM " <> table <> " ORDER BY uri",
      [],
      decode.field(0, decode.string, decode.success),
    )
  uris
}

/// The inbox keys of the letters waiting for `session`.
fn keys(db: store.Store, session: String) -> List(String) {
  let assert Ok(keys) =
    store_fixture.read(
      db,
      "SELECT key FROM mail WHERE recipient=? ORDER BY key",
      [sqlight.text(session)],
      decode.field(0, decode.string, decode.success),
    )
  keys
}

/// An editor's subscription is kept in the editor table and a configured
/// server's in the configured one, under one server and URI; each source's
/// report, update key and unsubscribe keep to its own, and the session's
/// limit and the editor table's storage ceiling count both.
pub fn each_source_keeps_its_subscriptions_in_its_own_table_test() -> Nil {
  let #(db, scope) = open()
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp", "editor-mcp"])
  let editor = origin.EditorServer("fake", watcher)
  let uri = "file:///docs"
  let assert Ok(configured) =
    ledger.subscribe(scope, watcher, origin.Configured, "fake", uri)
  let assert Ok(theirs) =
    ledger.subscribe(scope, watcher, origin.Editor, "fake", uri)
  assert theirs.source == origin.Editor
  assert ledger.subscribe(scope, watcher, origin.Configured, "fake", uri)
    == Ok(configured)
  assert uris_in(db, "mcp_editor_resource_subscriptions") == [uri]
  assert uris_in(db, "mcp_resource_subscriptions") == [uri]
  let why = Some("the editor does not supply it")
  assert ledger.report(scope, editor, [uri], channels_ledger.Unavailable, why)
    == Ok(Nil)
  assert ledger.list(scope, watcher, origin.Configured) == Ok([configured])
  assert post(scope, "fake", uri) == Ok(1)
  assert post_to(scope, editor, uri) == Ok(1)
  // A configured server's key is the one every build posts it under.
  assert keys(db, watcher)
    == ["mcp-editor-resource:fake:" <> uri, "mcp-resource:fake:" <> uri]
  let more =
    int.range(from: 2, to: ledger.per_session, with: [], run: fn(uris, n) {
      ["file:///" <> int.to_string(n), ..uris]
    })
  list.each(more, fn(more_uri) {
    let assert Ok(_) =
      ledger.subscribe(scope, watcher, origin.Configured, "fake", more_uri)
  })
  let assert Error(_) =
    ledger.subscribe(scope, watcher, origin.Editor, "fake", "file:///more")
  assert result.is_error(
    store_fixture.write(
      db,
      "INSERT INTO mcp_editor_resource_subscriptions(session,server,uri,created_at) VALUES(?,'fake','file:///more',0)",
      [sqlight.text(watcher)],
    ),
  )
  assert ledger.unsubscribe(scope, watcher, origin.Editor, "fake", uri)
    == Ok(True)
  assert uris_in(db, "mcp_editor_resource_subscriptions") == []
  assert ledger.end_session(scope, watcher) == Ok(Nil)
  assert uris_in(db, "mcp_resource_subscriptions") == []
  assert store.close(db) == Ok(Nil)
}
