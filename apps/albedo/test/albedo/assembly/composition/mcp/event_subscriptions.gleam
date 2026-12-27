//// Stored event subscriptions and the manager that polls them, as the suites
//// set them up: a store with idle sessions, the server a subscription names,
//// and when it is next due.

import albedo/assembly/composition/mcp/payload
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/transfer/moves
import albedo/records/transfer/transfers
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_mcp/events/events_config
import albedo_ext_mcp/events/events_ledger
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/servers/origin
import albedo_model
import albedo_sdk/editor_mcp
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import sqlight

/// Waits for the manager to ask `count` times whether the editor supplies
/// the server, once a tick.
pub fn await_ticks(asked: Subject(Nil), count: Int) -> Nil {
  case count {
    0 -> Nil
    _ -> {
      let assert Ok(Nil) = process.receive(asked, 10_000)
        as "the manager stopped asking"
      await_ticks(asked, count - 1)
    }
  }
}

/// The deliverable check the MCP extension supplies.
pub fn deliverable(scope: storage.Storage) -> events_ledger.Deliverable {
  fn(connection, session, source) {
    selection.deliverable_in(
      scope,
      connection,
      session,
      origin.extension(source),
    )
  }
}

/// A daemon whose sessions have no editor.
pub fn no_editor() -> events_config.Editor {
  events_config.Editor(editor_mcp.no_servers(), fn(_) {
    Error("no editor in this test")
  })
}

/// A store with one idle session for each owner.
pub fn start_store(owners: List(String)) -> #(store.Store, storage.Storage) {
  // Batches reach only sessions where `mcp` is enabled.
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp"])
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  list.each(owners, fn(owner) {
    let assert Ok(_) =
      conversation.create(
        db,
        session_info.Info(
          owner,
          "events",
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
  })
  let scope = storage.new(db, "mcp", events_ledger.tables)
  let assert Ok(_) = inbox.extension_inbox().initialise(scope)
  let assert Ok(_) = events_ledger.initialise(scope)
  #(db, scope)
}

/// One subscription to the fake's `email.received`; `who` tells its polls
/// apart in the fake's log.
pub fn subscribe(
  scope: storage.Storage,
  owner: String,
  who: String,
) -> events_ledger.Subscription {
  let assert Ok(subscription) =
    events_ledger.create(
      scope,
      owner,
      origin.Configured,
      "fake",
      "fingerprint",
      "email.received",
      "{\"region\":\"eu\",\"who\":\"" <> who <> "\"}",
      None,
      events_wire.Batch([], Some("cursor-0"), False, False, 1),
      events_ledger.default_limits(),
    )
  subscription
}

/// One subscription of `owner` to `name` on the server `source` supplies.
pub fn subscribe_to(
  scope: storage.Storage,
  owner: String,
  source: origin.Source,
  name: String,
) -> events_ledger.Subscription {
  let assert Ok(sub) =
    events_ledger.create(
      scope,
      owner,
      source,
      "fake",
      "fingerprint",
      name,
      "{}",
      None,
      events_wire.Batch([], Some("cursor-0"), False, False, 0),
      events_ledger.default_limits(),
    )
  sub
}

/// The configured server at `url`, as its subscriptions saved it.
pub fn config(url: String) -> events_config.Config {
  events_config.Config(
    payload.parsed(
      "{\"type\":\"http\",\"url\":\"" <> url <> "\",\"callTimeoutMs\":5000}",
    ),
    payload.parsed("{}"),
    "fingerprint",
    "fingerprint",
  )
}

/// Makes `owner`'s subscriptions of both sources due at `at`.
pub fn set_next_at(db: store.Store, owner: String, at: Int) -> Nil {
  list.each(event_tables, fn(table) {
    let assert Ok(_) =
      store_fixture.write(
        db,
        "UPDATE " <> table <> " SET next_at=? WHERE session=?",
        [sqlight.int(at), sqlight.text(owner)],
      )
  })
}

/// The configured servers' Events subscriptions, and editors'.
const event_tables = [
  "mcp_event_subscriptions", "mcp_editor_event_subscriptions",
]

/// Makes the subscription `id` due now.
pub fn make_due(db: store.Store, id: String) -> Nil {
  list.each(event_tables, fn(table) {
    let assert Ok(_) =
      store_fixture.write(
        db,
        "UPDATE " <> table <> " SET next_at=0 WHERE id=?",
        [
          sqlight.text(id),
        ],
      )
  })
}

/// Kills a manager the test started and waits for its end.
pub fn end_manager(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.unlink(pid)
  process.kill(pid)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  Nil
}

/// The frame's nonce, as the kernel reads it.
pub fn frame_nonce(frame: json.Json) -> String {
  let assert Ok(nonce) =
    decode.run(
      payload.parsed(json.to_string(frame)),
      decode.at(["nonce"], decode.string),
    )
  nonce
}

/// The ids of the events a `mcp_event_batch` frame carries.
pub fn frame_events(frame: json.Json) -> List(String) {
  let assert Ok(ids) =
    decode.run(
      payload.parsed(json.to_string(frame)),
      decode.at(["events"], decode.list(decode.at(["eventId"], decode.string))),
    )
  ids
}
