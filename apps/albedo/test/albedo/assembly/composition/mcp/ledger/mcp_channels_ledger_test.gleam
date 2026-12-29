//// Channel subscriptions and what one pushed event becomes in a session's
//// inbox, through the real store and inbox.
////
//// Defects: an event posted to a session that never subscribed, that
//// unsubscribed, or that stopped taking MCP events; two events of one run
//// sharing an inbox key, so the second is stored as a repeat and lost; a
//// quiet window that never reaches the row or a zero window that still
//// holds; a session holding more subscriptions than it may. No test restarts
//// the daemon between posts: keys are random, not a counter, so none repeats
//// after a restart.

import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/transfer/moves
import albedo/records/transfer/transfers
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_clock
import albedo_ext_mcp/channels/channels_ledger as ledger
import albedo_ext_mcp/servers/origin
import albedo_model
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import sqlight

const session = "channel-session"

const body = "[mcp:fake chat_id=\"C1\"]\nhello from the channel"

fn open() -> #(store.Store, storage.Storage) {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  // Events reach only sessions where `mcp` is enabled.
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp"])
  let assert Ok(_) =
    conversation.create(
      db,
      session_info.Info(
        session,
        "channels",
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
  let scope = storage.new(db, "mcp", ledger.tables)
  let assert Ok(_) = inbox.extension_inbox().initialise(scope)
  let assert Ok(_) = ledger.initialise(scope)
  #(db, scope)
}

/// Posts one event from the configured `server` as the extension does.
fn post(
  scope: storage.Storage,
  server: String,
  debounce_ms: Int,
) -> Result(Bool, String) {
  post_from(scope, origin.ConfiguredServer(server), debounce_ms)
}

fn post_from(
  scope: storage.Storage,
  server: origin.Origin,
  debounce_ms: Int,
) -> Result(Bool, String) {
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
    session,
    server,
    body,
    debounce_ms,
  )
}

/// A posted event's row in `mail`, as the inbox keeps it.
type Row {
  Row(
    id: String,
    sender: String,
    kind: String,
    body: String,
    deliver: String,
    group: Option(String),
    held_until: Option(Int),
    created_at: Int,
  )
}

fn rows(db: store.Store) -> List(Row) {
  let assert Ok(read) =
    store_fixture.read(
      db,
      "SELECT id,sender_name,kind,body,deliver,key,held_until,created_at FROM mail WHERE recipient=? ORDER BY created_at,id",
      [sqlight.text(session)],
      {
        use id <- decode.field(0, decode.string)
        use sender <- decode.field(1, decode.string)
        use kind <- decode.field(2, decode.string)
        use body <- decode.field(3, decode.string)
        use deliver <- decode.field(4, decode.string)
        use group <- decode.field(5, decode.optional(decode.string))
        use held_until <- decode.field(6, decode.optional(decode.int))
        use created_at <- decode.field(7, decode.int)
        decode.success(Row(
          id,
          sender,
          kind,
          body,
          deliver,
          group,
          held_until,
          created_at,
        ))
      },
    )
  read
}

pub fn an_event_reaches_only_a_session_that_subscribed_test() -> Nil {
  let #(db, scope) = open()
  assert post(scope, "fake", 1500) == Ok(False)
  let assert Ok(subscribed) =
    ledger.subscribe(scope, session, origin.Configured, "fake")
  assert subscribed.status == ledger.Connecting
  // Subscribing again answers the one stored.
  assert ledger.subscribe(scope, session, origin.Configured, "fake")
    == Ok(subscribed)
  assert ledger.pairs(scope)
    == Ok([#(session, origin.ConfiguredServer("fake"))])
  let before = albedo_clock.system_ms()
  assert post(scope, "fake", 1500) == Ok(True)
  let after = albedo_clock.system_ms()
  // Another server's event is not this subscription's.
  assert post(scope, "other", 1500) == Ok(False)
  let assert [row] = rows(db)
  assert row.sender == "mcp"
  assert row.kind == "event"
  assert row.body == body
  assert row.deliver == "wait"
  // A configured server's group is the one every build files it under.
  assert row.group == Some("mcp-channel:fake")
  // Held for the quiet window the posting transaction set, and no longer.
  let assert Some(held_until) = row.held_until
  assert held_until >= before + 1500
  assert held_until <= after + 1500
  assert ledger.unsubscribe(scope, session, origin.Configured, "fake")
    == Ok(True)
  assert ledger.unsubscribe(scope, session, origin.Configured, "fake")
    == Ok(False)
  assert post(scope, "fake", 1500) == Ok(False)
  assert list.length(rows(db)) == 1
  assert store.close(db) == Ok(Nil)
}

/// Every event is stored under a key of its own: two hundred posts leave two
/// hundred rows.
pub fn every_event_is_stored_under_a_key_of_its_own_test() -> Nil {
  let #(db, scope) = open()
  let assert Ok(_) = ledger.subscribe(scope, session, origin.Configured, "fake")
  let posts =
    int.range(from: 0, to: 200, with: [], run: fn(posts, _) {
      [post(scope, "fake", 0), ..posts]
    })
  assert list.all(posts, fn(posted) { posted == Ok(True) })
  let stored = rows(db)
  assert list.length(stored) == 200
  assert set.size(set.from_list(list.map(stored, fn(row) { row.id }))) == 200
  // A zero window holds nothing.
  assert list.all(stored, fn(row) { row.held_until == None })
  assert store.close(db) == Ok(Nil)
}

pub fn a_session_that_stopped_taking_mcp_events_gets_none_test() -> Nil {
  let #(db, scope) = open()
  let assert Ok(_) = ledger.subscribe(scope, session, origin.Configured, "fake")
  let assert Ok(_) = store_fixture.publish_defaults(db, [])
  assert post(scope, "fake", 0) == Ok(False)
  assert rows(db) == []
  // The subscription stays for when it opts in again.
  assert ledger.pairs(scope)
    == Ok([#(session, origin.ConfiguredServer("fake"))])
  assert store.close(db) == Ok(Nil)
}

pub fn a_session_holds_a_bounded_number_of_subscriptions_test() -> Nil {
  let #(db, scope) = open()
  let names =
    int.range(from: 0, to: ledger.per_session, with: [], run: fn(names, n) {
      ["server-" <> int.to_string(n), ..names]
    })
  list.each(names, fn(name) {
    let assert Ok(_) = ledger.subscribe(scope, session, origin.Configured, name)
  })
  let assert Error(_) =
    ledger.subscribe(scope, session, origin.Configured, "one-more")
  // One it already holds is still answered at the limit.
  let assert [held, ..] = names
  let assert Ok(_) = ledger.subscribe(scope, session, origin.Configured, held)
  assert store.close(db) == Ok(Nil)
}

/// A listener's report shows in the session's list, and ending the session
/// removes what it held.
pub fn a_report_shows_in_the_list_and_an_ended_session_holds_nothing_test() -> Nil {
  let #(db, scope) = open()
  let assert Ok(_) = ledger.subscribe(scope, session, origin.Configured, "fake")
  let why = Some("the server declared no claude/channel capability")
  assert ledger.report(
      scope,
      session,
      origin.ConfiguredServer("fake"),
      ledger.Unavailable,
      why,
    )
    == Ok(Nil)
  let assert Ok([listed]) = ledger.list(scope, session, origin.Configured)
  assert listed.status == ledger.Unavailable
  assert listed.detail == why
  assert ledger.end_session(scope, session) == Ok(Nil)
  assert ledger.list(scope, session, origin.Configured) == Ok([])
  assert store.close(db) == Ok(Nil)
}

/// An editor's server delivers while the session takes `editor-mcp`, whether
/// or not it takes `mcp`, and turning `editor-mcp` off holds only its events.
pub fn an_editor_servers_event_follows_the_editor_extension_test() -> Nil {
  let #(db, scope) = open()
  let editor = origin.EditorServer("fake", session)
  let assert Ok(subscribed) =
    ledger.subscribe(scope, session, origin.Editor, "fake")
  assert subscribed.source == origin.Editor
  assert ledger.pairs(scope) == Ok([#(session, editor)])
  // The configured list does not show it.
  assert ledger.list(scope, session, origin.Configured) == Ok([])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  assert post_from(scope, editor, 0) == Ok(True)
  // A configured server of the same name is not this subscription's.
  assert post(scope, "fake", 0) == Ok(False)
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp"])
  assert post_from(scope, editor, 0) == Ok(False)
  assert list.length(rows(db)) == 1
  assert store.close(db) == Ok(Nil)
}

/// The servers `table` keeps subscriptions to.
fn servers_in(db: store.Store, table: String) -> List(String) {
  let assert Ok(servers) =
    store_fixture.read(
      db,
      "SELECT server FROM " <> table <> " ORDER BY server",
      [],
      decode.field(0, decode.string, decode.success),
    )
  servers
}

/// An editor's subscription is kept in the editor table and a configured
/// server's in the configured one, under one name; each source's report,
/// unsubscribe and inbox group keep to its own, and the session's limit
/// counts both.
pub fn each_source_keeps_its_subscriptions_in_its_own_table_test() -> Nil {
  let #(db, scope) = open()
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp", "editor-mcp"])
  let assert Ok(editor) =
    ledger.subscribe(scope, session, origin.Editor, "fake")
  let assert Ok(configured) =
    ledger.subscribe(scope, session, origin.Configured, "fake")
  assert configured.source == origin.Configured
  assert ledger.subscribe(scope, session, origin.Editor, "fake") == Ok(editor)
  assert servers_in(db, "mcp_editor_channel_subscriptions") == ["fake"]
  assert servers_in(db, "mcp_channel_subscriptions") == ["fake"]
  let why = Some("the editor does not supply it")
  assert ledger.report(
      scope,
      session,
      origin.EditorServer("fake", session),
      ledger.Unavailable,
      why,
    )
    == Ok(Nil)
  assert ledger.list(scope, session, origin.Configured) == Ok([configured])
  assert post_from(scope, origin.EditorServer("fake", session), 0) == Ok(True)
  let assert [row] = rows(db)
  assert row.group == Some("mcp-editor-channel:fake")
  // The configured subscription and the editor's fill the limit together.
  list.each(
    int.range(from: 2, to: ledger.per_session, with: [], run: fn(names, n) {
      ["server-" <> int.to_string(n), ..names]
    }),
    fn(name) {
      let assert Ok(_) =
        ledger.subscribe(scope, session, origin.Configured, name)
    },
  )
  let assert Error(_) =
    ledger.subscribe(scope, session, origin.Editor, "one-more")
  assert ledger.unsubscribe(scope, session, origin.Editor, "fake") == Ok(True)
  assert servers_in(db, "mcp_editor_channel_subscriptions") == []
  assert ledger.list(scope, session, origin.Configured)
    |> result.map(list.length)
    == Ok(ledger.per_session - 1)
  assert ledger.end_session(scope, session) == Ok(Nil)
  assert servers_in(db, "mcp_channel_subscriptions") == []
  assert store.close(db) == Ok(Nil)
}
