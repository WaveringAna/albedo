//// Event subscriptions whose server changes under the events manager: its
//// definition is edited, its connection replaced, or its editor detaches,
//// attaches again, or supplies another server under the same name.
////
//// Defects: a stream to the old server left open; a subscription paused, or
//// charged a failure, while it only waits for its editor; one not polled again
//// from its saved cursor once the server is back; and a stored failure that
//// repeats what the server was sent.

import albedo/assembly/composition/mcp/event_subscriptions
import albedo/assembly/composition/mcp/fake_events
import albedo/assembly/composition/mcp/fake_server.{type Fake}
import albedo/assembly/composition/mcp/payload
import albedo/records/storage/inbox
import albedo/support/store_fixture
import albedo_ext_mcp/client
import albedo_ext_mcp/events/events_config
import albedo_ext_mcp/events/events_ledger
import albedo_ext_mcp/events/events_manager
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/events/transfer
import albedo_ext_mcp/servers/origin
import albedo_model
import albedo_protect
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transfer as sdk_transfer
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import sqlight

/// A value a test changes while the manager's processes read it, held by a
/// process that ends with the test's.
type Cell(value) {
  Cell(subject: Subject(CellMessage(value)))
}

type CellMessage(value) {
  ReadCell(reply: Subject(value))
  SetCell(value: value)
  /// The test that made the cell ended.
  Ended
}

fn cell(value: value) -> Cell(value) {
  let owner = process.self()
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let subject = process.new_subject()
    process.send(ready, subject)
    hold_cell(subject, process.monitor(owner), value)
  })
  let assert Ok(subject) = process.receive(ready, 5000)
  Cell(subject)
}

fn hold_cell(
  subject: Subject(CellMessage(value)),
  owner: process.Monitor,
  value: value,
) -> Nil {
  let message =
    process.new_selector()
    |> process.select(subject)
    |> process.select_specific_monitor(owner, fn(_) { Ended })
    |> process.selector_receive_forever
  case message {
    ReadCell(reply) -> {
      process.send(reply, value)
      hold_cell(subject, owner, value)
    }
    SetCell(value) -> hold_cell(subject, owner, value)
    Ended -> Nil
  }
}

fn read_cell(cell: Cell(value)) -> value {
  process.call(cell.subject, 5000, ReadCell)
}

fn set_cell(cell: Cell(value), value: value) -> Nil {
  process.send(cell.subject, SetCell(value))
}

/// The fake's catalogue: `email.received` offered by push alone, and
/// `digest.ready` by poll alone.
fn push_and_poll_catalogue(fake: Fake) -> Nil {
  let digest =
    "{\"name\":\"digest.ready\",\"description\":\"digest\",\"delivery\":[\"poll\"],\"inputSchema\":{\"type\":\"object\"},\"payloadSchema\":{\"type\":\"object\"}}"
  let assert Ok([email]) =
    decode.run(
      payload.parsed(json.to_string(fake_events.email_types("[\"push\"]"))),
      decode.list(decode.dynamic),
    )
  let types =
    json.preprocessed_array([
      albedo_model.encode_value(email),
      payload.encoded(digest),
    ])
  let _ = fake_server.ask(fake, json.object([#("event_types", types)]))
  Nil
}

fn held_sub(
  scope: storage.Storage,
  owner: String,
  id: String,
) -> events_ledger.Subscription {
  let assert Ok(Some(sub)) = events_ledger.get(scope, owner, id)
  sub
}

/// An open push stream whose server changed under it, with nothing of its
/// own due, closes and pauses its subscription at the worker's next pass,
/// as a due one is.
pub fn a_stream_whose_server_changed_closes_and_pauses_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let pushed =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Configured,
      "email.received",
    )
  let polled =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Configured,
      "digest.ready",
    )
  event_subscriptions.set_next_at(db, "owner", 0)
  let config = cell(event_subscriptions.config(fake.url))
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(read_cell(config)) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
    fake_server.stop(fake)
  })
  assert fake_events.open_streams(fake, 1)
  // The fake records the request before the worker saves its reply. Wait for
  // that write so it cannot overwrite make_due's change to next_at.
  fake_server.await(
    fn() { held_sub(scope, "owner", polled.id).next_at > 0 },
    "the worker did not settle the first poll",
    10_000,
  )
  assert fake_server.requests(fake, "events/poll") != []
  set_cell(
    config,
    events_config.Config(
      ..event_subscriptions.config(fake.url),
      fingerprint: "another server",
    ),
  )
  // The poll subscription coming due wakes the worker for a pass.
  event_subscriptions.make_due(db, polled.id)
  fake_server.await(
    fn() { held_sub(scope, "owner", pushed.id).status == events_ledger.Paused },
    "the stream's subscription was not paused",
    10_000,
  )
  let assert Some(detail) = held_sub(scope, "owner", pushed.id).detail
  assert string.contains(detail, events_ledger.configuration_changed)
  // The fake finds the stream closed when it next writes to it.
  fake_server.await(
    fn() {
      fake_events.emit_email(fake, "evt_after")
      fake_server.ask(fake, json.object([#("closed_streams", json.null())]))
      == dynamic.int(1)
    },
    "the stream to the changed server stayed open",
    10_000,
  )
}

/// An editor that stops supplying the server between two passes leaves its
/// subscription waiting, never failed: a pass reads the server once, so the
/// pass under way polls with the reading it started with.
pub fn an_editor_that_detaches_between_passes_is_a_detach_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  // Each poll asks for the next one at once, so the next pass follows at
  // the manager's next tick.
  let _ =
    fake_server.ask(fake, json.object([#("events_next_poll_ms", json.int(0))]))
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let polled =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Editor,
      "digest.ready",
    )
  event_subscriptions.set_next_at(db, "owner", 0)
  // Each read of the server waits for the test's answer.
  let reads = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) {
        let answer = process.new_subject()
        process.send(reads, #(process.self(), answer))
        process.receive_forever(answer)
      },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
    fake_server.stop(fake)
  })
  let #(_, first) = process.receive_forever(reads)
  process.send(first, Ok(event_subscriptions.config(fake.url)))
  // The server is read again only by the next pass, after this one polled.
  let #(worker, second) = process.receive_forever(reads)
  assert list.length(fake_server.requests(fake, "events/poll")) == 1
  let ended = process.monitor(worker)
  process.send(second, Error(events_config.Detached))
  // The worker ends with that reading. Only a later worker reads again,
  // once this one is gone; this one reads again only if it went on.
  let went_on =
    process.new_selector()
    |> process.select_specific_monitor(ended, fn(_) { False })
    |> process.select_map(reads, fn(read) { read.0 == worker })
    |> process.selector_receive_forever
  assert !went_on
  let waiting = held_sub(scope, "owner", polled.id)
  assert waiting.detail == Some(events_config.detached)
  assert waiting.failures == 0
  assert waiting.status == events_ledger.Active
}

/// A pair whose editor supplies no server of its name is asked each tick
/// whether it does, which reads only the overlay: its server is not read
/// until it is supplied.
pub fn a_detached_pair_reads_only_whether_its_editor_supplies_the_server_test() -> Nil {
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let polled =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Editor,
      "digest.ready",
    )
  event_subscriptions.set_next_at(db, "owner", 0)
  let asked = cell(0)
  let reads = cell(0)
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) {
        set_cell(asked, read_cell(asked) + 1)
        False
      },
      fn(_) {
        set_cell(reads, read_cell(reads) + 1)
        Error(events_config.Detached)
      },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
  })
  fake_server.await(
    fn() {
      held_sub(scope, "owner", polled.id).detail == Some(events_config.detached)
      && read_cell(asked) >= 3
    },
    "the manager did not keep asking whether the editor supplies the server",
    10_000,
  )
  assert read_cell(reads) == 0
}

/// An editor's subscription that moved here kept the fingerprint the other
/// daemon's key gave its endpoint, which no endpoint here matches. The move
/// leaves it unbound, saying so, and the first time this daemon's editor
/// supplies a server of that name it binds to it and is polled, never paused.
pub fn a_moved_editor_subscription_binds_on_its_first_attach_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let moved =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Editor,
      "digest.ready",
    )
  let configured =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Configured,
      "digest.ready",
    )
  let assert Ok(_) =
    storage.query(scope, fn(connection) {
      transfer.adapter().activate(
        sdk_transfer.Activation(["owner"], inbox.extension_inbox(), scope),
        connection,
      )
    })
  let unbound = held_sub(scope, "owner", moved.id)
  assert unbound.fingerprint == events_ledger.unbound
  assert unbound.detail == Some(events_ledger.moved)
  // A configured server's subscription keeps its fingerprint.
  assert held_sub(scope, "owner", configured.id).fingerprint == "fingerprint"
  let assert Ok(_) = events_ledger.remove(scope, "owner", configured.id)
  event_subscriptions.set_next_at(db, "owner", 0)
  let attached = cell(False)
  let asked = cell(0)
  let here =
    events_config.Config(
      ..event_subscriptions.config(fake.url),
      fingerprint: "this daemon's key",
    )
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) {
        set_cell(asked, read_cell(asked) + 1)
        read_cell(attached)
      },
      fn(_) {
        case read_cell(attached) {
          True -> Ok(here)
          False -> Error(events_config.Detached)
        }
      },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
    fake_server.stop(fake)
  })
  // While no editor supplies it, it keeps saying it waits to bind.
  fake_server.await(
    fn() { read_cell(asked) >= 2 },
    "the manager did not ask whether the editor supplies the server",
    10_000,
  )
  assert held_sub(scope, "owner", moved.id).detail == Some(events_ledger.moved)
  set_cell(attached, True)
  fake_server.await(
    fn() { fake_server.requests(fake, "events/poll") != [] },
    "the moved subscription was not polled once its editor attached",
    10_000,
  )
  let bound = held_sub(scope, "owner", moved.id)
  assert bound.fingerprint == "this daemon's key"
  assert bound.status == events_ledger.Active
  assert bound.failures == 0
}

/// What an editor's server was sent never reaches what its subscription
/// stores, which a move exports: a failure that echoes a header value and a
/// URL query value is kept without them.
pub fn a_failure_echoing_what_the_server_was_sent_is_stored_without_it_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let polled =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Editor,
      "digest.ready",
    )
  event_subscriptions.set_next_at(db, "owner", 0)
  let header = "header-secret-4567"
  let query = "query-secret-1234"
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "event_error",
          json.object([
            #("code", json.int(-32_603)),
            #(
              "message",
              json.string("refused " <> header <> " for key=" <> query),
            ),
          ]),
        ),
      ]),
    )
  let config =
    events_config.Config(
      payload.parsed(
        "{\"type\":\"editor_http\",\"url\":\""
        <> fake.url
        <> "?key="
        <> query
        <> "\"}",
      ),
      payload.parsed("{\"headers\":{\"x-api-key\":\"" <> header <> "\"}}"),
      "fingerprint",
      "fingerprint",
    )
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(config) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
    fake_server.stop(fake)
  })
  fake_server.await(
    fn() { held_sub(scope, "owner", polled.id).failures > 0 },
    "the refused poll was not recorded",
    10_000,
  )
  assert fake_server.requests(fake, "events/poll") != []
  let assert Ok([stored]) =
    store_fixture.read(
      db,
      "SELECT coalesce(detail,'')||fingerprint||arguments||coalesce(cursor,'')||coalesce(pending,'') FROM mcp_editor_event_subscriptions WHERE id=?",
      [sqlight.text(polled.id)],
      decode.field(0, decode.string, decode.success),
    )
  assert string.contains(stored, "refused")
  assert !string.contains(stored, header)
  assert !string.contains(stored, query)
  let assert Ok(letters) =
    store_fixture.read(
      db,
      "SELECT body FROM mail WHERE recipient='owner'",
      [],
      decode.field(0, decode.string, decode.success),
    )
  assert !list.any(letters, fn(body) {
    string.contains(body, header) || string.contains(body, query)
  })
}

/// A stream left unread while its filter decides, on a connection whose
/// server definition changed under it (a rotated header, a new URL), closes
/// at the worker's next pass with that connection, though nothing of it is
/// due; a healthy stream beside it closes too and opens again at once.
pub fn a_stream_on_a_replaced_connection_closes_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let pushed =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Configured,
      "email.received",
    )
  let assert Ok(_) =
    events_ledger.set_filter(scope, "owner", pushed.id, Some("filter"))
  // Beside it, a healthy stream without a filter.
  let _unfiltered = event_subscriptions.subscribe(scope, "owner", "unfiltered")
  event_subscriptions.set_next_at(db, "owner", 0)
  // Heartbeats a quarter second apart let the fake find a closed stream
  // without more occurrences, which an unread stream would take until its
  // intake bound breaks it.
  let _ =
    fake_server.ask(fake, json.object([#("event_heartbeat_ms", json.int(250))]))
  let config = cell(event_subscriptions.config(fake.url))
  let frames = process.new_subject()
  let readers = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) {
        process.send(readers, process.self())
        Ok(read_cell(config))
      },
      fn(_, _) { events_manager.Polling },
      fn(_, name, _) {
        process.send(frames, name)
        Ok(Nil)
      },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
    fake_server.stop(fake)
  })
  assert fake_events.open_streams(fake, 2)
  fake_events.emit_email(fake, "evt_held")
  // The batch waits for the kernel's decision, so the worker reads its
  // subscriptions again each second with nothing due.
  let assert Ok("mcp_event_batch") = process.receive(frames, 10_000)
  let assert Ok(worker) = process.receive(readers, 10_000)
  let clients = list.map(connections_of(worker, manager.pid), process.monitor)
  assert clients != []
  set_cell(
    config,
    events_config.Config(
      ..event_subscriptions.config(fake.url),
      connection: "a rotated header",
    ),
  )
  assert streams_closed(fake, 2)
  // The connection closes with its streams, not when the decision commits.
  list.each(clients, fn(client) {
    let assert Ok(Nil) =
      process.new_selector()
      |> process.select_specific_monitor(client, fn(_) { Nil })
      |> process.selector_receive(10_000)
      as "the replaced connection stayed open"
  })
  // The healthy stream opens again over the replacing connection at once;
  // the deciding one waits for its decision.
  assert fake_events.open_streams(fake, 1)
}

/// A healthy push stream on a connection whose definition changed, as a
/// rotated header value changes it, opens again at once over the connection
/// that replaces it, though its subscription is not due for three
/// heartbeats: an event sent after the old connection closed is delivered.
pub fn a_push_stream_opens_again_at_once_over_a_replaced_connection_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let _pushed =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Editor,
      "email.received",
    )
  event_subscriptions.set_next_at(db, "owner", 0)
  // Heartbeats ten seconds apart leave the stream's subscription undue for
  // thirty.
  let _ =
    fake_server.ask(
      fake,
      json.object([#("event_heartbeat_ms", json.int(10_000))]),
    )
  let config = cell(event_subscriptions.config(fake.url))
  let readers = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) {
        process.send(readers, process.self())
        Ok(read_cell(config))
      },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
    fake_server.stop(fake)
  })
  assert fake_events.open_streams(fake, 1)
  let assert Ok(worker) = process.receive(readers, 10_000)
  let clients = list.map(connections_of(worker, manager.pid), process.monitor)
  assert clients != []
  let before = letters(db, "owner")
  set_cell(
    config,
    events_config.Config(
      ..event_subscriptions.config(fake.url),
      connection: "a rotated header",
    ),
  )
  events_manager.editor_changed(manager.data, "owner")
  list.each(clients, fn(client) {
    let assert Ok(Nil) =
      process.new_selector()
      |> process.select_specific_monitor(client, fn(_) { Nil })
      |> process.selector_receive(10_000)
      as "the replaced connection stayed open"
  })
  fake_events.emit_email(fake, "evt_after_rotation")
  fake_server.await(
    fn() { letters(db, "owner") > before },
    "the event sent after the rotation was not delivered",
    5000,
  )
}

/// An editor's subscription whose worker ended while the editor did not
/// supply its server starts again as soon as the editor supplies it again,
/// though it is not due: it no longer says it waits, and an event sent then
/// is delivered.
pub fn a_reattached_editor_server_starts_its_subscriptions_again_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let pushed =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Editor,
      "email.received",
    )
  event_subscriptions.set_next_at(db, "owner", 0)
  let _ =
    fake_server.ask(
      fake,
      json.object([#("event_heartbeat_ms", json.int(10_000))]),
    )
  let supplied = cell(True)
  let readers = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { read_cell(supplied) },
      fn(_) {
        process.send(readers, process.self())
        case read_cell(supplied) {
          True -> Ok(event_subscriptions.config(fake.url))
          False -> Error(events_config.Detached)
        }
      },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
    fake_server.stop(fake)
  })
  assert fake_events.open_streams(fake, 1)
  let assert Ok(worker) = process.receive(readers, 10_000)
  let ended = process.monitor(worker)
  set_cell(supplied, False)
  events_manager.editor_changed(manager.data, "owner")
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(ended, fn(_) { Nil })
    |> process.selector_receive(10_000)
    as "the worker went on without its server"
  assert held_sub(scope, "owner", pushed.id).detail
    == Some(events_config.detached)
  let before = letters(db, "owner")
  set_cell(supplied, True)
  events_manager.editor_changed(manager.data, "owner")
  fake_server.await(
    fn() { held_sub(scope, "owner", pushed.id).detail == None },
    "the subscription still says it waits for the editor",
    5000,
  )
  fake_events.emit_email(fake, "evt_after_reattach")
  fake_server.await(
    fn() { letters(db, "owner") > before },
    "the event sent after the reattach was not delivered",
    5000,
  )
}

/// A subscription whose batch waits for its filter's decision, and is due
/// for nothing, pauses at the worker's next pass once its server changed.
pub fn a_deciding_subscription_whose_server_changed_pauses_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let pushed =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Configured,
      "email.received",
    )
  let assert Ok(_) =
    events_ledger.set_filter(scope, "owner", pushed.id, Some("filter"))
  event_subscriptions.set_next_at(db, "owner", 0)
  let _ =
    fake_server.ask(fake, json.object([#("event_heartbeat_ms", json.int(250))]))
  let config = cell(event_subscriptions.config(fake.url))
  let frames = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(read_cell(config)) },
      fn(_, _) { events_manager.Polling },
      fn(_, name, _) {
        process.send(frames, name)
        Ok(Nil)
      },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
    fake_server.stop(fake)
  })
  assert fake_events.open_streams(fake, 1)
  fake_events.emit_email(fake, "evt_held")
  let assert Ok("mcp_event_batch") = process.receive(frames, 10_000)
  set_cell(config, events_config_for_server(fake.url, "another server"))
  // The pass that pauses it closes its stream after.
  assert streams_closed(fake, 1)
  let paused = held_sub(scope, "owner", pushed.id)
  assert paused.status == events_ledger.Paused
  let assert Some(detail) = paused.detail
  assert string.contains(detail, events_ledger.configuration_changed)
}

/// An editor that replaces a server under the same name wakes the pair's
/// worker at once: the stream to the old server pauses and closes long
/// before anything of it is due.
pub fn a_replaced_editor_server_stops_its_stream_at_once_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  push_and_poll_catalogue(fake)
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let pushed =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Editor,
      "email.received",
    )
  event_subscriptions.set_next_at(db, "owner", 0)
  // Heartbeats keep the stream's subscription from coming due, and let the
  // fake find the stream closed.
  let _ =
    fake_server.ask(fake, json.object([#("event_heartbeat_ms", json.int(250))]))
  let config = cell(event_subscriptions.config(fake.url))
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) { True },
      fn(_) { Ok(read_cell(config)) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
    fake_server.stop(fake)
  })
  assert fake_events.open_streams(fake, 1)
  set_cell(config, events_config_for_server(fake.url, "another server"))
  events_manager.editor_changed(manager.data, "owner")
  assert streams_closed(fake, 1)
  let paused = held_sub(scope, "owner", pushed.id)
  assert paused.status == events_ledger.Paused
}

/// A subscription that becomes active while its editor supplies no server of
/// its name, as one resumed then, says it waits for the editor at the next
/// tick, though its pair already said so.
pub fn a_subscription_active_again_while_its_editor_is_away_waits_test() -> Nil {
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let waiting =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Editor,
      "digest.ready",
    )
  let resumed =
    event_subscriptions.subscribe_to(
      scope,
      "owner",
      origin.Editor,
      "email.received",
    )
  let assert Ok(_) =
    events_ledger.fail(
      scope,
      inbox.extension_inbox(),
      resumed,
      client.Invalid("paused by the test"),
    )
  event_subscriptions.set_next_at(db, "owner", 0)
  let asked = process.new_subject()
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) {
        process.send(asked, Nil)
        False
      },
      fn(_) { Error(events_config.Detached) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
  })
  // The first tick marks the pair; the second begins after it did.
  event_subscriptions.await_ticks(asked, 2)
  assert held_sub(scope, "owner", waiting.id).detail
    == Some(events_config.detached)
  let assert Ok(_) =
    events_ledger.resume(scope, "owner", resumed.id, "fingerprint")
  assert held_sub(scope, "owner", resumed.id).detail == None
  event_subscriptions.await_ticks(asked, 2)
  assert held_sub(scope, "owner", resumed.id).detail
    == Some(events_config.detached)
}

/// `events_config_for` a server saved as `fingerprint`, behind a connection
/// of its own.
fn events_config_for_server(
  url: String,
  fingerprint: String,
) -> events_config.Config {
  events_config.Config(
    ..event_subscriptions.config(url),
    fingerprint: fingerprint,
    connection: fingerprint,
  )
}

/// Whether the fake has seen `count` push streams closed, waiting for them.
fn streams_closed(fake: Fake, count: Int) -> Bool {
  fake_server.ask(fake, json.object([#("closed_streams", json.int(count))]))
  == dynamic.bool(True)
}

type ProcessItem {
  MonitoredBy
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: ProcessItem) -> #(ProcessItem, List(Pid))

/// The clients of the connections `worker` holds, which monitor it as their
/// owner, leaving out the manager and the test.
fn connections_of(worker: Pid, manager: Pid) -> List(Pid) {
  let #(_, watchers) = process_info(worker, MonitoredBy)
  list.filter(watchers, fn(pid) { pid != manager && pid != process.self() })
}

/// An editor's server its editor does not supply has no worker: its
/// subscription says why without counting a failure, and once the editor
/// supplies the server again it is polled from its saved cursor.
pub fn an_editor_servers_subscription_waits_for_its_editor_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  let assert Ok(_) =
    events_ledger.create(
      scope,
      "owner",
      origin.Editor,
      "fake",
      "fingerprint",
      "email.received",
      "{\"region\":\"eu\",\"who\":\"owner\"}",
      None,
      events_wire.Batch([], Some("cursor-0"), False, False, 1),
      events_ledger.default_limits(),
    )
  event_subscriptions.set_next_at(db, "owner", 0)
  let supplied = cell(False)
  let asked = cell(0)
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let seams =
    events_manager.Seams(
      fn(_) {
        set_cell(asked, read_cell(asked) + 1)
        read_cell(supplied)
      },
      fn(server) {
        case server, read_cell(supplied) {
          origin.EditorServer("fake", "owner"), True ->
            Ok(event_subscriptions.config(fake.url))
          _, _ -> Error(events_config.Detached)
        }
      },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
    fake_server.stop(fake)
  })
  let held = fn() {
    let assert Ok([sub]) = events_ledger.list(scope, "owner", origin.Editor)
    sub
  }
  fake_server.await(
    fn() { held().detail == Some(events_config.detached) },
    "the subscription did not say it waits for its editor",
    5000,
  )
  // Two more ticks ask after it, and neither counts a failure.
  let marked = read_cell(asked)
  fake_server.await(
    fn() { read_cell(asked) >= marked + 2 },
    "the manager stopped asking whether the editor supplies the server",
    5000,
  )
  let waiting = held()
  assert waiting.failures == 0
  assert waiting.status == events_ledger.Active
  assert fake_server.requests(fake, "events/poll") == []
  set_cell(supplied, True)
  fake_server.await(
    fn() { fake_server.requests(fake, "events/poll") != [] },
    "the subscription was not polled once its editor supplied the server",
    10_000,
  )
  let assert [first, ..] = fake_server.requests(fake, "events/poll")
  assert payload.field(
      fake_server.params(first),
      "cursor",
      decode.optional(decode.string),
    )
    == Some("cursor-0")
}

/// How many letters `owner` has, events or otherwise.
fn letters(db: store.Store, owner: String) -> Int {
  let assert Ok([count]) =
    store_fixture.read(
      db,
      "SELECT count(*) FROM mail WHERE recipient=?",
      [sqlight.text(owner)],
      decode.field(0, decode.int, decode.success),
    )
  count
}
