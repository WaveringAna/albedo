//// The events manager against the fake's Events server: which subscriptions it
//// polls and when, what it keeps from a restart, and the push streams it holds
//// open.
////
//// Defects: a push type polled instead; an occurrence delivered twice or not
//// at all across a reconnect; a reconnect that starts from null instead of the
//// saved cursor; a silent stream never declared dead; a `terminated` Forbidden
//// that does not pause the subscription. Withdrawn types: a NotFound or
//// Unsupported end paused instead of listed again, a reopen from null instead
//// of the saved cursor, a second withdrawal without an occurrence followed
//// round again, a type no longer listed not paused; a type without replay
//// reopened from a stale cursor.

import albedo/assembly/composition/mcp/event_subscriptions
import albedo/assembly/composition/mcp/fake_events
import albedo/assembly/composition/mcp/fake_server.{type Fake}
import albedo/assembly/composition/mcp/payload
import albedo/generated/sql/assembly/composition/selection_sql
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/transfer/moves
import albedo/records/transfer/transfers
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_clock
import albedo_ext_mcp/client
import albedo_ext_mcp/events/events_config
import albedo_ext_mcp/events/events_ledger
import albedo_ext_mcp/events/events_manager
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/servers/origin
import albedo_model
import albedo_protect
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/network_context
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import sqlight

/// The daemon loop must keep polling when there is no session actor or kernel,
/// and a replacement manager must resume from the durable cursor, not null.
pub fn events_manager_resumes_an_idle_subscription_after_restart_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let opened = fake_server.open(fake)
  let assert Ok(descriptors) = events_wire.list(opened, 5000)
  let descriptor = fake_events.descriptor(descriptors, "email.received")
  let arguments = payload.parsed("{\"region\":\"eu\"}")
  let assert Ok(bootstrap) =
    events_wire.poll(opened, descriptor, arguments, None, None, 5000)
  client.close(opened)

  // Batches reach only sessions where `mcp` is enabled.
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp"])
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  let owner = "idle-events-session"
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
  let scope = storage.new(db, "mcp", events_ledger.tables)
  let assert Ok(_) = inbox.extension_inbox().initialise(scope)
  let assert Ok(_) = events_ledger.initialise(scope)
  let assert Ok(subscription) =
    events_ledger.create(
      scope,
      owner,
      origin.Configured,
      "fake",
      "fingerprint",
      descriptor.name,
      "{\"region\":\"eu\"}",
      None,
      events_wire.Batch(..bootstrap, next_poll_ms: 1),
      events_ledger.default_limits(),
    )
  let config =
    events_config.Config(
      payload.parsed(
        "{\"type\":\"http\",\"url\":\""
        <> fake.url
        <> "\",\"callTimeoutMs\":5000}",
      ),
      payload.parsed("{}"),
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
  let assert Ok(first) = events_manager.start_with(host, seams)

  // The first background poll is empty. It must not create any model input.
  fake_server.await(
    fn() { list.length(fake_server.requests(fake, "events/poll")) >= 2 },
    "the daemon never polled the idle subscription",
    10_000,
  )
  assert event_inputs(db) == []
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "emit_event",
          payload.encoded(
            "{\"eventId\":\"first\",\"name\":\"email.received\",\"timestamp\":\"2026-11-25T15:00:00Z\",\"data\":{\"subject\":\"review posted\"}}",
          ),
        ),
      ]),
    )
  event_subscriptions.make_due(db, subscription.id)
  fake_server.await(
    fn() { list.length(event_inputs(db)) == 1 },
    "an occurrence did not reach the session inbox",
    10_000,
  )
  let assert Ok([after_first]) =
    events_ledger.list(scope, owner, origin.Configured)
  let assert [#(kind, delivery), ..] = event_inputs(db)
  assert kind == "event"
  assert delivery == "wait"
  assert after_first.cursor != bootstrap.cursor
  event_subscriptions.end_manager(first.pid)

  // Keep the same store and fake history, then replace only the poll owner.
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "emit_event",
          payload.encoded(
            "{\"eventId\":\"second\",\"name\":\"email.received\",\"timestamp\":\"2026-11-25T15:01:00Z\",\"data\":{\"subject\":\"CI finished\"}}",
          ),
        ),
      ]),
    )
  let sent_before = list.length(fake_server.requests(fake, "events/poll"))
  event_subscriptions.make_due(db, subscription.id)
  let assert Ok(second) = events_manager.start_with(host, seams)
  fake_server.await(
    fn() { list.length(event_inputs(db)) == 2 },
    "the replacement manager did not resume delivery",
    10_000,
  )
  let assert Ok(resumed) =
    fake_server.requests(fake, "events/poll")
    |> list.drop(sent_before)
    |> list.first
  assert payload.field(
      fake_server.params(resumed),
      "cursor",
      decode.optional(decode.string),
    )
    == after_first.cursor
  assert events_ledger.remove(scope, owner, subscription.id) == Ok(True)
  event_subscriptions.end_manager(second.pid)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}

/// Each start of the manager, as a supervisor's restart is, announces the
/// manager it returns, so whoever wakes it holds the one that runs.
pub fn each_events_manager_start_announces_itself_test() -> Nil {
  let #(db, scope) = event_subscriptions.start_store([])
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let announced = process.new_subject()
  let start = fn() {
    events_manager.start(
      host,
      fn(_, _) { events_manager.Polling },
      event_subscriptions.no_editor(),
      process.send(announced, _),
    )
  }
  let assert Ok(first) = start()
  assert process.receive(announced, 0) == Ok(first.data)
  event_subscriptions.end_manager(first.pid)
  let assert Ok(second) = start()
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(second.pid)
    let _closed = store.close(db)
    Nil
  })
  assert process.receive(announced, 0) == Ok(second.data)
  assert second.data != first.data
}

/// A worker that does not start in time is killed, not left to poll beside
/// the one the next tick starts.
pub fn events_manager_kills_a_worker_that_does_not_start_in_time_test() -> Nil {
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let _ = event_subscriptions.subscribe(scope, "owner", "slow")
  event_subscriptions.set_next_at(db, "owner", 0)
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
      fn(_) { Ok(event_subscriptions.config("http://127.0.0.1:9/mcp")) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  // No worker ever starts.
  let spawned = process.new_subject()
  let spawn = fn(_run: fn() -> Nil) {
    network_context.spawn(fn() {
      process.send(spawned, process.self())
      process.sleep_forever()
    })
  }
  let assert Ok(manager) = events_manager.start_spawning(host, seams, spawn)
  use <- albedo_protect.finally(after: fn() {
    event_subscriptions.end_manager(manager.pid)
    let _closed = store.close(db)
  })
  let assert Ok(first) = process.receive(spawned, 10_000)
  let first_down = process.monitor(first)
  let killed =
    process.new_selector()
    |> process.select_specific_monitor(first_down, fn(_) { True })
    |> process.select_map(spawned, fn(_) { False })
    |> process.selector_receive(20_000)
  assert killed == Ok(True)
}

fn received(subject: Subject(String), found: List(String)) -> List(String) {
  case process.receive(subject, 0) {
    Ok(value) -> received(subject, [value, ..found])
    Error(Nil) -> found
  }
}

/// The owner of each poll the fake received, oldest first.
fn poll_owners(fake: Fake) -> List(String) {
  list.map(fake_server.requests(fake, "events/poll"), fn(entry) {
    fake_server.params(entry)
    |> payload.field("arguments", decode.dynamic)
    |> payload.field("who", decode.string)
    |> string.slice(0, 2)
  })
}

/// A worker used to wake every second for every pair, due or not, and a
/// closed session kept its worker, its rows and its share of the limits.
pub fn events_manager_ends_a_closed_session_and_leaves_idle_ones_alone_test() -> Nil {
  let #(db, scope) =
    event_subscriptions.start_store(["closed", "disabled", "quiet", "away"])
  let _ = event_subscriptions.subscribe(scope, "closed", "closed")
  let disabled = event_subscriptions.subscribe(scope, "disabled", "disabled")
  let _ = event_subscriptions.subscribe(scope, "quiet", "quiet")
  event_subscriptions.set_next_at(db, "closed", 0)
  event_subscriptions.set_next_at(db, "disabled", 0)
  event_subscriptions.set_next_at(
    db,
    "quiet",
    albedo_clock.system_ms() + 600_000,
  )
  // An editor's server its editor does not supply is asked for once a tick.
  let _ =
    event_subscriptions.subscribe_to(
      scope,
      "away",
      origin.Editor,
      "digest.ready",
    )
  event_subscriptions.set_next_at(db, "away", 0)
  let ticked = process.new_subject()
  let asked = process.new_subject()
  let config_reads = process.new_subject()
  let seams =
    events_manager.Seams(
      fn(server) {
        case server {
          origin.EditorServer(..) -> {
            process.send(ticked, Nil)
            False
          }
          origin.ConfiguredServer(..) -> True
        }
      },
      fn(server) {
        process.send(config_reads, server.server)
        Error(events_config.Unusable("no server in this test"))
      },
      fn(owner, _) {
        process.send(asked, owner)
        case owner {
          "closed" -> events_manager.Ended
          "disabled" -> events_manager.Suspended
          _ -> events_manager.Polling
        }
      },
      fn(_, _, _) { Ok(Nil) },
    )
  let host =
    events_manager.Host(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  fake_server.await(
    fn() { events_ledger.list(scope, "closed", origin.Configured) == Ok([]) },
    "a closed session kept its subscriptions",
    5000,
  )
  // The fifth tick to ask for the editor's server follows four whole ones.
  event_subscriptions.await_ticks(ticked, 5)
  let asked = received(asked, [])
  let times = fn(owner) { list.count(asked, fn(name) { name == owner }) }
  // Each is asked by the first sweep; only a due pair is asked again, and a
  // suspended one not again within the minute.
  assert times("quiet") <= 1
  assert times("disabled") <= 2
  assert received(config_reads, []) == []
  assert events_ledger.list(scope, "disabled", origin.Configured)
    == Ok([events_ledger.Subscription(..disabled, next_at: 0)])
  event_subscriptions.end_manager(manager.pid)
  assert store.close(db) == Ok(Nil)
}

/// A pair held its lease for all of its due subscriptions, so nine pairs on
/// a slow server left the ninth waiting for every poll of the other eight.
pub fn events_manager_shares_leases_between_pairs_poll_by_poll_test() -> Nil {
  let fake =
    fake_events.start(["--events-page-size", "5", "--events-poll-delay", "0.3"])
  let owners = ["s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9"]
  let #(db, scope) = event_subscriptions.start_store(owners)
  list.each(owners, fn(owner) {
    list.each(["a", "b", "c"], fn(k) {
      event_subscriptions.subscribe(scope, owner, owner <> k)
    })
    event_subscriptions.set_next_at(db, owner, 0)
  })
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
      fn(_) { Ok(event_subscriptions.config(fake.url)) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  fake_server.await(
    fn() { list.length(fake_server.requests(fake, "events/poll")) >= 27 },
    "the due subscriptions were not all polled",
    20_000,
  )
  // Holding the lease for a whole pair puts the ninth pair's first poll
  // after the other eight pairs' 24.
  let early = poll_owners(fake) |> list.take(18) |> list.unique
  assert list.length(early) == 9
  event_subscriptions.end_manager(manager.pid)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}

/// A HeaderMismatch refusal was retried with the same stale descriptor until
/// the server happened to announce a list change.
/// A poll refused because the listed event types are out of date lists them
/// again and asks once more: a changed mirrored header (HeaderMismatch), or a
/// type the extension says to rediscover, removed (NotFound) or changed in
/// place (Unsupported).
pub fn a_poll_refused_for_stale_event_types_lists_them_again_and_asks_once_more_test() -> Nil {
  list.each(
    [
      #(-32_020, "Header mismatch: Mcp-Param-Region"),
      #(-32_023, "NotFound"),
      #(-32_026, "Unsupported"),
    ],
    fn(refusal) { relisted_after(refusal.0, refusal.1) },
  )
}

fn relisted_after(code: Int, message: String) -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let #(db, scope) = event_subscriptions.start_store(["owner"])
  let _ = event_subscriptions.subscribe(scope, "owner", "owner")
  event_subscriptions.set_next_at(db, "owner", 0)
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "event_error",
          json.object([
            #("code", json.int(code)),
            #("message", json.string(message)),
          ]),
        ),
      ]),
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
      fn(_) { Ok(event_subscriptions.config(fake.url)) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, _) { Ok(Nil) },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  fake_server.await(
    fn() { list.length(fake_server.requests(fake, "events/poll")) >= 2 },
    "the refused poll was not asked again",
    10_000,
  )
  assert list.length(fake_server.requests(fake, "events/list")) == 2
  fake_server.await(
    fn() {
      case events_ledger.list(scope, "owner", origin.Configured) {
        Ok([sub]) -> sub.next_at > 0
        _ -> False
      }
    },
    "the second poll was not accepted",
    5000,
  )
  let assert Ok([sub]) = events_ledger.list(scope, "owner", origin.Configured)
  assert sub.failures == 0
  assert sub.detail == None
  event_subscriptions.end_manager(manager.pid)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}

fn event_inputs(db: store.Store) -> List(#(String, String)) {
  let decoder = {
    use kind <- decode.field(0, decode.string)
    use delivery <- decode.field(1, decode.string)
    decode.success(#(kind, delivery))
  }
  let assert Ok(rows) =
    store_fixture.read(
      db,
      "SELECT kind,deliver FROM mail WHERE recipient='idle-events-session' ORDER BY position",
      [],
      decoder,
    )
  rows
}

/// A filtered poll posts its frame instead of a letter, and a session whose
/// kernel cannot be attached has its subscription retried through the ledger's
/// backoff, not paused: the kernel, not the daemon's inability to reach one,
/// decides whether a filter is lost.
pub fn events_manager_posts_a_filtered_batch_and_retries_a_kernelless_one_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  let #(db, scope) = event_subscriptions.start_store(["filtered", "kernelless"])
  let filtered = event_subscriptions.subscribe(scope, "filtered", "filtered")
  let kernelless =
    event_subscriptions.subscribe(scope, "kernelless", "kernelless")
  list.each([filtered, kernelless], fn(sub) {
    let assert Ok(_) =
      events_ledger.set_filter(scope, sub.session, sub.id, Some("filter"))
    event_subscriptions.set_next_at(db, sub.session, 0)
  })
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "emit_event",
          payload.encoded(
            "{\"eventId\":\"first\",\"name\":\"email.received\",\"timestamp\":\"2026-11-25T15:00:00Z\",\"data\":{\"subject\":\"review posted\"}}",
          ),
        ),
      ]),
    )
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
      fn(_) { Ok(event_subscriptions.config(fake.url)) },
      fn(_, _) { events_manager.Polling },
      // The two sessions' workers post in either order, so only the frame
      // the kernel took is collected.
      fn(owner, name, payload) {
        case owner {
          "filtered" -> {
            process.send(frames, #(name, payload))
            Ok(Nil)
          }
          _ -> Error("the session has no kernel")
        }
      },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  let assert Ok(#(name, payload)) = process.receive(frames, 20_000)
  assert name == "mcp_event_batch"
  assert event_subscriptions.frame_events(payload) == ["first"]
  // The held batch keeps its cursor until the kernel decides.
  let assert Ok([held]) =
    events_ledger.list(scope, "filtered", origin.Configured)
  assert held.cursor == Some("cursor-0")
  assert held.pending == Some(json.to_string(payload))
  fake_server.await(
    fn() {
      case events_ledger.list(scope, "kernelless", origin.Configured) {
        Ok([sub]) -> sub.failures >= 1
        _ -> False
      }
    },
    "a subscription whose kernel could not be attached was not retried",
    10_000,
  )
  // A kernel that could not be attached is transient: the subscription stays
  // active with a backoff, so the held batch is retried rather than lost.
  let assert Ok([retried]) =
    events_ledger.list(scope, "kernelless", origin.Configured)
  assert retried.status == events_ledger.Active
  assert retried.pending != None
  assert retried.detail
    == Some("the kernel could not take the batch: the session has no kernel")
  assert retried.next_at > albedo_clock.system_ms()
  // Neither subscription is told; the other waits for its decision.
  assert notices(db, "kernelless") == []
  assert notices(db, "filtered") == []
  event_subscriptions.end_manager(manager.pid)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}

/// One session's notice letters: their display line and body.
fn notices(db: store.Store, owner: String) -> List(#(String, String)) {
  let decoder = {
    use display <- decode.field(0, decode.optional(decode.string))
    use body <- decode.field(1, decode.string)
    decode.success(#(option.unwrap(display, ""), body))
  }
  let assert Ok(rows) =
    store_fixture.read(
      db,
      "SELECT display,body FROM mail WHERE recipient=? AND kind='event' ORDER BY position",
      [sqlight.text(owner)],
      decoder,
    )
  rows
}

/// A manager for one push subscription of `owner` on the fake.
fn push_manager(
  fake: Fake,
  db: store.Store,
  scope: storage.Storage,
  owner: String,
  cursor: Option(String),
) -> #(events_ledger.Subscription, process.Pid) {
  filtered_push_manager(fake, db, scope, owner, cursor, None)
}

/// A manager for one push subscription of `owner` on the fake. With
/// `frames`, the subscription has a filter, and each batch its kernel would
/// decide on is sent there.
fn filtered_push_manager(
  fake: Fake,
  db: store.Store,
  scope: storage.Storage,
  owner: String,
  cursor: Option(String),
  frames: Option(Subject(json.Json)),
) -> #(events_ledger.Subscription, process.Pid) {
  let assert Ok(sub) =
    events_ledger.create(
      scope,
      owner,
      origin.Configured,
      "fake",
      "fingerprint",
      "email.received",
      "{\"region\":\"eu\"}",
      None,
      events_wire.Batch([], cursor, False, False, 0),
      events_ledger.default_limits(),
    )
  case frames {
    Some(_) -> {
      let assert Ok(_) =
        events_ledger.set_filter(scope, owner, sub.id, Some("filter"))
      Nil
    }
    None -> Nil
  }
  event_subscriptions.set_next_at(db, owner, 0)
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
      fn(_) { Ok(event_subscriptions.config(fake.url)) },
      fn(_, _) { events_manager.Polling },
      fn(_, _, payload) {
        case frames {
          Some(frames) -> process.send(frames, payload)
          None -> Nil
        }
        Ok(Nil)
      },
    )
  let assert Ok(manager) = events_manager.start_with(host, seams)
  #(sub, manager.pid)
}

fn stream_cursors(fake: Fake) -> List(Option(String)) {
  list.map(fake_server.requests(fake, "events/stream"), fn(entry) {
    payload.field(
      fake_server.params(entry),
      "cursor",
      decode.optional(decode.string),
    )
  })
}

pub fn events_manager_streams_a_push_type_and_reopens_from_the_saved_cursor_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  fake_events.offer_push(fake)
  let #(db, scope) = event_subscriptions.start_store(["streamed"])
  let #(sub, manager) =
    push_manager(fake, db, scope, "streamed", Some("cursor-0"))
  fake_server.await(
    fn() { fake_events.open_streams(fake, 1) },
    "no stream was opened",
    10_000,
  )
  fake_events.emit_email(fake, "evt_1")
  fake_server.await(
    fn() { list.length(notices(db, "streamed")) == 1 },
    "a pushed occurrence did not reach the inbox",
    10_000,
  )
  let assert Ok(Some(after)) = events_ledger.get(scope, "streamed", sub.id)
  assert after.cursor == Some("cursor-1")
  assert fake_server.requests(fake, "events/poll") == []
  // The server ends the stream: it opens again from the saved cursor, and
  // what happened meanwhile arrives once.
  fake_events.signal(fake, json.object([#("result", json.null())]))
  fake_events.emit_email(fake, "evt_2")
  fake_server.await(
    fn() { list.length(notices(db, "streamed")) == 2 },
    "the reopened stream did not deliver what it missed",
    20_000,
  )
  assert stream_cursors(fake) == [Some("cursor-0"), Some("cursor-1")]
  let assert [_, #(_, missed)] = notices(db, "streamed")
  assert string.contains(missed, "evt_2")
  assert !string.contains(missed, "evt_1")
  event_subscriptions.end_manager(manager)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}

/// A batch the ledger did not take closes its stream, which opens again,
/// rather than counting the occurrences as delivered. Here the session
/// stopped taking MCP events after its stream opened, so the ledger skipped
/// the batch of an event type without replay.
pub fn events_manager_a_batch_the_ledger_did_not_take_reopens_its_stream_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  fake_events.offer_push(fake)
  let _ =
    fake_server.ask(
      fake,
      json.object([#("event_null_cursor", json.bool(True))]),
    )
  let #(db, scope) = event_subscriptions.start_store(["revoked"])
  let #(sub, manager) = push_manager(fake, db, scope, "revoked", None)
  // The stream's opening notice is settled once the due time moves out by
  // the stream's quiet time; until then a revoked session would refuse it too.
  fake_server.await(
    fn() {
      case events_ledger.get(scope, "revoked", sub.id) {
        Ok(Some(row)) -> row.next_at > albedo_clock.system_ms() + 30_000
        _ -> False
      }
    },
    "the opened stream was not settled",
    10_000,
  )
  let assert Ok(_) =
    store.writing(db, fn(connection) {
      let _ = extension_sql.create_session_extensions(db: connection)
      selection_sql.set_extension_enabled(
        db: connection,
        session: "revoked",
        name: "mcp",
        enabled: 0,
      )
    })
  fake_events.emit_email(fake, "evt_1")
  fake_server.await(
    fn() { list.length(fake_server.requests(fake, "events/stream")) >= 2 },
    "a batch the ledger did not take left its stream open",
    10_000,
  )
  assert notices(db, "revoked") == []
  event_subscriptions.end_manager(manager)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}

pub fn events_manager_unknown_stream_notices_refresh_liveness_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  fake_events.offer_push(fake)
  let _ =
    fake_server.ask(
      fake,
      json.object([#("event_heartbeat_ms", json.int(1000))]),
    )
  let #(db, scope) = event_subscriptions.start_store(["alive"])
  let #(_, manager) = push_manager(fake, db, scope, "alive", Some("cursor-0"))
  fake_server.await(
    fn() { fake_events.open_streams(fake, 1) },
    "no stream was opened",
    10_000,
  )
  let _ =
    fake_server.ask(fake, json.object([#("streams_silent", json.bool(True))]))
  // Make the stale due time observable. Only Alive notices can now keep the
  // stream from being closed by the manager's next tick.
  event_subscriptions.set_next_at(db, "alive", 0)
  let notice = json.object([#("notifications/events/unknown", json.null())])
  fake_events.signal(fake, notice)
  let deadline = albedo_clock.monotonic_ms() + 1500
  fake_server.await(
    fn() { albedo_clock.monotonic_ms() >= deadline },
    "first liveness interval",
    2000,
  )
  fake_events.signal(fake, notice)
  let deadline = albedo_clock.monotonic_ms() + 1500
  fake_server.await(
    fn() { albedo_clock.monotonic_ms() >= deadline },
    "second liveness interval",
    2000,
  )
  fake_events.signal(fake, notice)
  let deadline = albedo_clock.monotonic_ms() + 1500
  fake_server.await(
    fn() { albedo_clock.monotonic_ms() >= deadline },
    "third liveness interval",
    2000,
  )
  assert list.length(fake_server.requests(fake, "events/stream")) == 1
  event_subscriptions.end_manager(manager)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}

pub fn events_manager_reopens_a_silent_stream_and_pauses_a_terminated_one_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  fake_events.offer_push(fake)
  // The smallest grant the client waits for: dead after three seconds.
  let _ =
    fake_server.ask(
      fake,
      json.object([#("event_heartbeat_ms", json.int(1000))]),
    )
  let #(db, scope) = event_subscriptions.start_store(["silent"])
  let #(sub, manager) =
    push_manager(fake, db, scope, "silent", Some("cursor-0"))
  fake_server.await(
    fn() { fake_events.open_streams(fake, 1) },
    "no stream was opened",
    10_000,
  )
  let _ =
    fake_server.ask(fake, json.object([#("streams_silent", json.bool(True))]))
  fake_server.await(
    fn() { list.length(fake_server.requests(fake, "events/stream")) >= 2 },
    "a silent stream was never declared dead",
    20_000,
  )
  let _ =
    fake_server.ask(fake, json.object([#("streams_silent", json.bool(False))]))
  fake_server.await(
    fn() { fake_events.open_streams(fake, 1) },
    "the stream was not reopened",
    10_000,
  )
  let forbidden = "{\"code\":-32024,\"message\":\"Forbidden\"}"
  fake_events.signal(
    fake,
    json.object([
      #("notifications/events/terminated", payload.encoded(forbidden)),
    ]),
  )
  fake_server.await(
    fn() {
      case events_ledger.get(scope, "silent", sub.id) {
        Ok(Some(paused)) -> paused.status == events_ledger.Paused
        _ -> False
      }
    },
    "a terminated subscription was not paused",
    10_000,
  )
  let assert Ok(Some(paused)) = events_ledger.get(scope, "silent", sub.id)
  assert paused.detail
    == Some("the MCP server refused the request (-32024): Forbidden")
  event_subscriptions.end_manager(manager)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}

fn terminate(fake: Fake, error: String) -> Nil {
  fake_events.signal(
    fake,
    json.object([#("notifications/events/terminated", payload.encoded(error))]),
  )
}

fn streams_requested(fake: Fake, count: Int) -> Bool {
  list.length(fake_server.requests(fake, "events/stream")) == count
}

fn paused(scope: storage.Storage, owner: String, id: String) -> Bool {
  case events_ledger.get(scope, owner, id) {
    Ok(Some(sub)) -> sub.status == events_ledger.Paused
    _ -> False
  }
}

pub fn events_manager_lists_again_when_the_server_withdraws_a_type_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  fake_events.offer_push(fake)
  let #(db, scope) = event_subscriptions.start_store(["withdrawn"])
  let #(sub, manager) =
    push_manager(fake, db, scope, "withdrawn", Some("cursor-0"))
  fake_server.await(
    fn() { fake_events.open_streams(fake, 1) },
    "no stream was opened",
    10_000,
  )
  let listed = list.length(fake_server.requests(fake, "events/list"))
  // Removed (NotFound) while the type is still listed: the event types are
  // listed again and the stream opens again from the saved cursor, with
  // nothing failed.
  terminate(fake, "{\"code\":-32023,\"message\":\"NotFound\"}")
  fake_server.await(
    fn() { streams_requested(fake, 2) },
    "it was not opened again",
    10_000,
  )
  fake_server.await(
    fn() { fake_events.open_streams(fake, 1) },
    "the stream did not open",
    10_000,
  )
  assert list.length(fake_server.requests(fake, "events/list")) > listed
  assert stream_cursors(fake) == [Some("cursor-0"), Some("cursor-0")]
  let assert Ok(Some(after)) = events_ledger.get(scope, "withdrawn", sub.id)
  assert after.status == events_ledger.Active
  assert after.failures == 0
  // After an occurrence, a change in place (Unsupported) is followed too.
  fake_events.emit_email(fake, "evt_1")
  fake_server.await(
    fn() { list.length(notices(db, "withdrawn")) == 1 },
    "the reopened stream did not deliver",
    10_000,
  )
  terminate(fake, "{\"code\":-32026,\"message\":\"Unsupported\"}")
  fake_server.await(
    fn() { streams_requested(fake, 3) },
    "it was not opened again",
    10_000,
  )
  fake_server.await(
    fn() { fake_events.open_streams(fake, 1) },
    "the stream did not open",
    10_000,
  )
  assert list.last(stream_cursors(fake)) == Ok(Some("cursor-1"))
  // A second withdrawal with no occurrence since pauses, saying why.
  terminate(fake, "{\"code\":-32023,\"message\":\"NotFound\"}")
  fake_server.await(
    fn() { paused(scope, "withdrawn", sub.id) },
    "a repeated withdrawal was followed round",
    10_000,
  )
  let assert Ok(Some(stopped)) = events_ledger.get(scope, "withdrawn", sub.id)
  assert stopped.detail
    == Some(
      "the MCP server refused the request (-32023): the event type was removed or changed in place: NotFound",
    )
  assert streams_requested(fake, 3)
  event_subscriptions.end_manager(manager)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}

pub fn events_manager_pauses_a_stream_whose_type_is_no_longer_listed_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  fake_events.offer_push(fake)
  let #(db, scope) = event_subscriptions.start_store(["gone"])
  let #(sub, manager) = push_manager(fake, db, scope, "gone", Some("cursor-0"))
  fake_server.await(
    fn() { fake_events.open_streams(fake, 1) },
    "no stream was opened",
    10_000,
  )
  let _ =
    fake_server.ask(
      fake,
      json.object([#("event_types", json.preprocessed_array([]))]),
    )
  terminate(fake, "{\"code\":-32023,\"message\":\"NotFound\"}")
  fake_server.await(
    fn() { paused(scope, "gone", sub.id) },
    "a removed type was not paused",
    10_000,
  )
  let assert Ok(Some(stopped)) = events_ledger.get(scope, "gone", sub.id)
  assert stopped.detail
    == Some(
      "the MCP server refused the request (-32023): the event type was removed or changed in place: event type is no longer offered",
    )
  assert streams_requested(fake, 1)
  assert fake_server.requests(fake, "events/poll") == []
  event_subscriptions.end_manager(manager)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}

pub fn events_manager_reopens_a_type_without_replay_from_null_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  fake_events.offer(fake, "[\"push\"]")
  let _ =
    fake_server.ask(
      fake,
      json.object([#("event_null_cursor", json.bool(True))]),
    )
  let #(db, scope) = event_subscriptions.start_store(["replayless"])
  // Saved at a position, then streamed by a server that sends null cursors.
  let #(sub, manager) =
    push_manager(fake, db, scope, "replayless", Some("cursor-0"))
  fake_server.await(
    fn() { fake_events.open_streams(fake, 1) },
    "no stream was opened",
    10_000,
  )
  fake_events.emit_email(fake, "evt_1")
  fake_server.await(
    fn() { list.length(notices(db, "replayless")) == 1 },
    "a pushed occurrence did not reach the inbox",
    10_000,
  )
  let assert Ok(Some(after)) = events_ledger.get(scope, "replayless", sub.id)
  assert after.cursor == None
  // A null cursor is no position: it replaces the saved one, and the stream
  // opens again from null.
  fake_events.signal(fake, json.object([#("result", json.null())]))
  fake_server.await(
    fn() { streams_requested(fake, 2) },
    "it was not opened again",
    20_000,
  )
  assert stream_cursors(fake) == [Some("cursor-0"), None]
  // What the server sent before it opened again is gone, so the next letter
  // warns of the gap.
  fake_server.await(
    fn() { fake_events.open_streams(fake, 1) },
    "the stream did not open",
    10_000,
  )
  fake_events.emit_email(fake, "evt_2")
  fake_server.await(
    fn() { list.length(notices(db, "replayless")) == 2 },
    "the reopened stream did not deliver",
    10_000,
  )
  let assert [_, #(_, body)] = notices(db, "replayless")
  assert string.contains(body, "occurrences may be missing")
  event_subscriptions.end_manager(manager)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}

/// While a filtered push subscription's batch waits for its kernel's
/// decision, its stream stays open: an occurrence of a type without replay
/// sent meanwhile settles once the decision commits. Defect: the stream
/// closes for the decision and opens again from null, so that occurrence is
/// gone without a word.
pub fn a_filtered_stream_stays_open_while_its_batch_is_decided_test() -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  fake_events.offer(fake, "[\"push\"]")
  let _ =
    fake_server.ask(
      fake,
      json.object([#("event_null_cursor", json.bool(True))]),
    )
  let #(db, scope) = event_subscriptions.start_store(["decided"])
  let frames = process.new_subject()
  let #(sub, manager) =
    filtered_push_manager(fake, db, scope, "decided", None, Some(frames))
  fake_server.await(
    fn() { fake_events.open_streams(fake, 1) },
    "no stream was opened",
    10_000,
  )
  fake_events.emit_email(fake, "evt_1")
  let assert Ok(first) = process.receive(frames, 10_000)
  assert event_subscriptions.frame_events(first) == ["evt_1"]
  // Sent while the kernel decides, by a server that cannot replay it.
  fake_events.emit_email(fake, "evt_2")
  let assert Ok(_) =
    events_ledger.decide(
      scope,
      inbox.extension_inbox(),
      event_subscriptions.deliverable(scope),
      "decided",
      sub.id,
      event_subscriptions.frame_nonce(first),
      ["evt_1"],
    )
  let assert Ok(second) = process.receive(frames, 10_000)
  assert event_subscriptions.frame_events(second) == ["evt_2"]
  assert streams_requested(fake, 1)
  assert list.length(notices(db, "decided")) == 1
  event_subscriptions.end_manager(manager)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}

/// A request refused because the listed event types are out of date is
/// asked again in the mode the new listing gives: a stream refused when the
/// type now only polls is polled, and a poll refused when it now only pushes
/// opens a stream. Defect: the retry keeps the old mode, which the client
/// refuses itself, so a subscription that could go on is paused.
pub fn a_request_is_asked_again_in_the_mode_listed_again_test() -> Nil {
  list.each(
    [
      #(-32_026, "Unsupported", "[\"push\"]", "[\"poll\"]", "events/poll"),
      #(
        -32_020,
        "Header mismatch: Mcp-Name",
        "[\"push\"]",
        "[\"poll\"]",
        "events/poll",
      ),
      #(-32_026, "Unsupported", "[\"poll\"]", "[\"push\"]", "events/stream"),
    ],
    fn(change) {
      asked_again_after(change.0, change.1, change.2, change.3, change.4)
    },
  )
}

fn asked_again_after(
  code: Int,
  message: String,
  before: String,
  after: String,
  method_name: String,
) -> Nil {
  let fake = fake_events.start(["--events-page-size", "5"])
  fake_events.offer(fake, before)
  let _ =
    fake_server.ask(
      fake,
      json.object([
        #(
          "event_error",
          json.object([
            #("code", json.int(code)),
            #("message", json.string(message)),
          ]),
        ),
        #("event_types_after", fake_events.email_types(after)),
      ]),
    )
  let #(db, scope) = event_subscriptions.start_store(["switched"])
  let #(sub, manager) =
    push_manager(fake, db, scope, "switched", Some("cursor-0"))
  fake_server.await(
    fn() {
      case events_ledger.get(scope, "switched", sub.id) {
        Ok(Some(row)) -> row.next_at > 0
        _ -> False
      }
    },
    "the refused request was not settled",
    10_000,
  )
  let assert Ok(Some(settled)) = events_ledger.get(scope, "switched", sub.id)
  assert settled.status == events_ledger.Active
  assert settled.failures == 0
  assert list.length(fake_server.requests(fake, "events/list")) == 2
  assert list.length(fake_server.requests(fake, method_name)) == 1
  event_subscriptions.end_manager(manager)
  assert store.close(db) == Ok(Nil)
  fake_server.stop(fake)
}
