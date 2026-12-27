//// Tests for `albedo_ext_photon/manager`: exponential crash backoff, per-session
//// opt-in gating via `selection.deliverable`, cached state across `Line` and
//// `Lookup`, helper monitor cleanup, and unlinked reply sender resilience.

import albedo_bytes/ids
import albedo_clock
import albedo_ext_photon/config
import albedo_ext_photon/ledger.{type Pair, Pair}
import albedo_ext_photon/manager
import albedo_file
import albedo_ports/subprocess
import albedo_property
import albedo_protect
import albedo_sdk/capability
import albedo_sdk/core_tables
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/helper_port
import albedo_sdk/kernel as sdk_kernel

import albedo_sdk/input
import albedo_sdk/peers
import albedo_sdk/selection
import albedo_sdk/session_info.{Standing}
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/bit_array
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import qcheck

pub fn backoff_ms_doubles_from_1s_and_caps_at_60s_test() -> Nil {
  assert manager.backoff_ms(0) == 0
  assert manager.backoff_ms(-1) == 0
  assert manager.backoff_ms(1) == 1000
  assert manager.backoff_ms(2) == 2000
  assert manager.backoff_ms(3) == 4000
  assert manager.backoff_ms(6) == 32_000
  assert manager.backoff_ms(7) == 60_000

  use failures <- albedo_property.run(60, qcheck.bounded_int(1, 50))
  let current = manager.backoff_ms(failures)
  let next = manager.backoff_ms(failures + 1)
  assert current >= 1000 && current <= 60_000
  assert next == int.min(60_000, current * 2)
}

pub fn per_session_opt_in_runs_when_globally_disabled_and_revokes_cleanly_test() -> Nil {
  let #(ledger_store, db, startup, posted) = open_fixture(False)
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair = Pair("s1", "spectrum:p1", "+15550101111")
  let loaded = config.loaded_for_test(pair, [], "sec-1")
  let helpers = process.new_subject()
  let gw = manager.new()
  let deps =
    manager.Deps(
      tick_ms: 60_000,
      read_config: fn() { Some(loaded) },
      is_permitted: fn(p) { selection.deliverable(db, p.session, "photon") },
      read_threaded: fn() { False },
      open_helper: spawn_stub_helper(helpers, ready: True),
      send_reply: fn(_, _, _, _, _, _) { Ok("sent-ok") },
    )
  let assert Ok(_) = manager.start_with(gw, startup, deps)
  use <- albedo_protect.finally(run: _, after: fn() { manager.stop(gw) })

  let helper = await_subject(helpers)
  let helper_pid = helper_port.pid(helper)
  let helper_mon = process.monitor(helper_pid)
  use <-
    albedo_protect.finally(run: _, after: fn() {
      process.demonitor_process(helper_mon)
    })
  let _ = await_ready(gw, pair)

  // Verify incoming event intake works under per-session opt-in.
  helper_port.notify(helper, [#("op", json.string("emit_event"))])
  let got = await_subject(posted)
  assert got == "iMessage [g-11]: hello"

  // Disable s1 and reconcile: helper closes cleanly via helper_port.close.
  let assert Ok(Nil) =
    store.writing(ledger_store, fn(conn) {
      albedo_sqlite.run(
        "UPDATE session_extensions SET enabled=0 WHERE session='s1' AND name='photon'",
        on: conn,
        with: [],
      )
    })
  manager.reconcile(gw)
  await_down(helper_mon)
  assert !process.is_alive(helper_pid)
  assert manager.connected(gw, pair) == Error("Photon is disconnected")
}

pub fn cached_state_avoids_rereads_on_line_and_lookup_and_invalidates_on_change_test() -> Nil {
  let #(ledger_store, db, startup, posted) = open_fixture(False)
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair = Pair("s1", "spectrum:p1", "+15550101111")
  let state_cell =
    new_cell(#(Some(config.loaded_for_test(pair, [], "sec-1")), 0, 0))
  use <- albedo_protect.finally(run: _, after: fn() { stop_cell(state_cell) })
  let helpers = process.new_subject()
  let gw = manager.new()
  let deps = counted_deps(db, helpers, state_cell)
  let assert Ok(_) = manager.start_with(gw, startup, deps)
  use <- albedo_protect.finally(run: _, after: fn() { manager.stop(gw) })

  let helper1 = await_subject(helpers)
  let helper1_mon = process.monitor(helper_port.pid(helper1))
  use <-
    albedo_protect.finally(run: _, after: fn() {
      process.demonitor_process(helper1_mon)
    })
  let _ = await_ready(gw, pair)

  let #(_, cfg_before, perm_before) = read_cell(state_cell)
  // Lookups read neither the pairing nor the selection. An event rereads only
  // the pairing; the ledger checks the selection in its own transaction.
  list.each([1, 2, 3, 4, 5], fn(_) {
    let assert Ok(_) = manager.connected(gw, pair)
    Nil
  })
  let #(_, cfg_after, perm_after) = read_cell(state_cell)
  assert cfg_after == cfg_before
  assert perm_after == perm_before
  list.each([1, 2, 3], fn(_) {
    helper_port.notify(helper1, [#("op", json.string("emit_event"))])
    let _ = await_subject(posted)
    Nil
  })
  let #(_, _, perm_after) = read_cell(state_cell)
  assert perm_after == perm_before

  // Rotating config secret while keeping pair invalidates and reconnects helper.
  let _ =
    update_cell(state_cell, fn(s) {
      #(Some(config.loaded_for_test(pair, [], "sec-2")), s.1, s.2)
    })
  manager.reconcile(gw)
  await_down(helper1_mon)
  let helper2 = await_subject(helpers)
  let helper2_mon = process.monitor(helper_port.pid(helper2))
  use <-
    albedo_protect.finally(run: _, after: fn() {
      process.demonitor_process(helper2_mon)
    })
  let _ = await_ready(gw, pair)
  assert helper_port.pid(helper2) != helper_port.pid(helper1)
}

fn counted_deps(
  db: storage.Storage,
  helpers: Subject(helper_port.Helper),
  state_cell: Subject(CellMsg(#(option.Option(config.Loaded), Int, Int))),
) -> manager.Deps {
  manager.Deps(
    tick_ms: 60_000,
    read_config: fn() {
      update_cell(state_cell, fn(s) { #(s.0, s.1 + 1, s.2) }).0
    },
    is_permitted: fn(p) {
      let _ = update_cell(state_cell, fn(s) { #(s.0, s.1, s.2 + 1) })
      selection.deliverable(db, p.session, "photon")
    },
    read_threaded: fn() { False },
    open_helper: spawn_stub_helper(helpers, ready: True),
    send_reply: fn(_, _, _, _, _, _) { Ok("sent-ok") },
  )
}

/// Regression: `photon setup --session B` while session A's helper still runs.
/// The manager used to trust its cached pair until the next tick, so an event
/// from A's chat reached A after the pairing had moved to B.
pub fn an_event_after_repairing_is_neither_posted_nor_acknowledged_test() -> Nil {
  let #(ledger_store, db, startup, posted) = open_fixture(False)
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair_a = Pair("s1", "spectrum:p1", "+15550101111")
  let pair_b = Pair("s2", "spectrum:p1", "+15550101111")
  let cell = new_cell(Some(config.loaded_for_test(pair_a, [], "sec")))
  use <- albedo_protect.finally(run: _, after: fn() { stop_cell(cell) })
  let helpers = process.new_subject()
  let gw = manager.new()
  let deps =
    manager.Deps(
      tick_ms: 60_000,
      read_config: fn() { read_cell(cell) },
      is_permitted: fn(p) { selection.deliverable(db, p.session, "photon") },
      read_threaded: fn() { False },
      open_helper: spawn_stub_helper(helpers, ready: True),
      send_reply: fn(_, _, _, _, _, _) { Ok("sent-ok") },
    )
  let assert Ok(_) = manager.start_with(gw, startup, deps)
  use <- albedo_protect.finally(run: _, after: fn() { manager.stop(gw) })
  let helper = await_subject(helpers)
  let helper_mon = process.monitor(helper_port.pid(helper))
  use <-
    albedo_protect.finally(run: _, after: fn() {
      process.demonitor_process(helper_mon)
    })
  let _ = await_ready(gw, pair_a)

  let _ =
    update_cell(cell, fn(_) { Some(config.loaded_for_test(pair_b, [], "sec")) })
  helper_port.notify(helper, [#("op", json.string("emit_event"))])
  await_down(helper_mon)
  assert process.receive(posted, 100) == Error(Nil)
  assert ledger.cursor(db, pair_a) == Ok(None)
}

/// Regression: the recording transaction compared the event with the
/// pairing in photon.json, which changes outside SQLite, so a re-pairing
/// could land between that read and the commit, and the event reached A
/// after the pairing had moved on. Each helper now runs under a pairing
/// generation published in SQLite, checked inside the recording
/// transaction: a re-pairing published while the event waits for the writer,
/// after the manager's own reread, refuses it, and nothing is acknowledged.
pub fn a_pairing_published_while_an_event_waits_refuses_it_test() -> Nil {
  let #(ledger_store, db, startup, posted) = open_fixture(False)
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair_a = Pair("s1", "spectrum:p1", "+15550101111")
  let pair_b = Pair("s2", "spectrum:p1", "+15550101111")
  let loaded_a = config.loaded_for_test(pair_a, [], "sec")
  let acks = "/tmp/albedo-photon-acks-" <> ids.random_hex(8)
  use <-
    albedo_protect.finally(run: _, after: fn() { albedo_file.delete(acks) })
  let helpers = process.new_subject()
  let gw = manager.new()
  let deps = recording_deps(db, helpers, loaded_a, acks)
  let assert Ok(_) = manager.start_with(gw, startup, deps)
  use <- albedo_protect.finally(run: _, after: fn() { manager.stop(gw) })
  let helper = await_subject(helpers)
  let helper_mon = process.monitor(helper_port.pid(helper))
  use <-
    albedo_protect.finally(run: _, after: fn() {
      process.demonitor_process(helper_mon)
    })
  let _ = await_ready(gw, pair_a)

  // Hold the writer. The manager's reread still finds A, and the event
  // queues behind the held transaction, which publishes B ahead of it.
  let held = process.new_subject()
  process.spawn(fn() {
    store.writing(ledger_store, fn(conn) {
      let release = process.new_subject()
      process.send(held, release)
      let assert Ok(Nil) = process.receive(release, 5000)
      ledger.publish_pairing_in(conn, Some(pair_b)) |> result.replace(Nil)
    })
  })
  let release = await_subject(held)
  helper_port.notify(helper, [#("op", json.string("emit_event"))])
  await_condition(fn() { queue_length(store.owner(ledger_store)) > 0 })
  process.send(release, Nil)
  // The refused event stops its helper.
  assert process.new_selector()
    |> process.select_specific_monitor(helper_mon, fn(_) { Nil })
    |> process.selector_receive(2000)
    == Ok(Nil)
  assert process.receive(posted, 100) == Error(Nil)
  assert ledger.cursor(db, pair_a) == Ok(None)
  assert read_acks(acks) == []
}

fn recording_deps(
  db: storage.Storage,
  helpers: Subject(helper_port.Helper),
  loaded_a: config.Loaded,
  acks: String,
) -> manager.Deps {
  manager.Deps(
    tick_ms: 60_000,
    read_config: fn() { Some(loaded_a) },
    is_permitted: fn(p) { selection.deliverable(db, p.session, "photon") },
    read_threaded: fn() { False },
    open_helper: recording_stub_helper(helpers, acks),
    send_reply: fn(_, _, _, _, _, _) { Ok("sent-ok") },
  )
}

/// The other order: an event whose transaction has checked its generation
/// commits before a re-pairing, which waits for the writer, so it is
/// recorded and acknowledged under the pairing it belongs to and never
/// after the re-pairing.
pub fn a_pairing_published_during_an_events_transaction_waits_for_it_test() -> Nil {
  let #(ledger_store, db, startup, posted) = open_fixture(False)
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair_a = Pair("s1", "spectrum:p1", "+15550101111")
  let pair_b = Pair("s2", "spectrum:p1", "+15550101111")
  let loaded_a = config.loaded_for_test(pair_a, [], "sec")
  let acks = "/tmp/albedo-photon-acks-" <> ids.random_hex(8)
  use <-
    albedo_protect.finally(run: _, after: fn() { albedo_file.delete(acks) })
  // The event's transaction pauses as it posts, after its generation check.
  let inside = process.new_subject()
  let pausing =
    extension.Startup(
      ..startup,
      inbox: input.Inbox(..startup.inbox, post_in: fn(conn, item) {
        let release = process.new_subject()
        process.send(inside, release)
        let assert Ok(Nil) = process.receive(release, 5000)
        startup.inbox.post_in(conn, item)
      }),
    )
  let helpers = process.new_subject()
  let gw = manager.new()
  let deps =
    manager.Deps(
      tick_ms: 60_000,
      read_config: fn() { Some(loaded_a) },
      is_permitted: fn(p) { selection.deliverable(db, p.session, "photon") },
      read_threaded: fn() { False },
      open_helper: recording_stub_helper(helpers, acks),
      send_reply: fn(_, _, _, _, _, _) { Ok("sent-ok") },
    )
  let assert Ok(_) = manager.start_with(gw, pausing, deps)
  use <- albedo_protect.finally(run: _, after: fn() { manager.stop(gw) })
  let helper = await_subject(helpers)
  let _ = await_ready(gw, pair_a)

  helper_port.notify(helper, [#("op", json.string("emit_event"))])
  let release = await_subject(inside)
  let published = process.new_subject()
  process.spawn(fn() {
    process.send(published, ledger.publish_pairing(db, Some(pair_b)))
  })
  assert process.receive(published, 200) == Error(Nil)
  process.send(release, Nil)
  let assert Ok(Ok(_)) = process.receive(published, 5000)
  assert await_subject(posted) == "iMessage [g-11]: hello"
  assert ledger.cursor(db, pair_a) == Ok(Some(11))
  await_condition(fn() { read_acks(acks) == ["11"] })
}

/// Regression: the helper wrote an event whose GUID was too long, or whose
/// text no cut fitted, as an output line over the daemon's limit. The daemon
/// dropped the line unread, so replay waited forever for its
/// acknowledgement. The helper now sends such an event as `lost`, and the
/// manager posts a note in its place and acknowledges it.
pub fn a_lost_event_is_noted_and_acknowledged_test() -> Nil {
  let #(ledger_store, db, startup, posted) = open_fixture(False)
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair = Pair("s1", "spectrum:p1", "+15550101111")
  let acks = "/tmp/albedo-photon-acks-" <> ids.random_hex(8)
  use <-
    albedo_protect.finally(run: _, after: fn() { albedo_file.delete(acks) })
  let helpers = process.new_subject()
  let gw = manager.new()
  let deps =
    manager.Deps(
      tick_ms: 60_000,
      read_config: fn() { Some(config.loaded_for_test(pair, [], "sec")) },
      is_permitted: fn(p) { selection.deliverable(db, p.session, "photon") },
      read_threaded: fn() { False },
      open_helper: recording_stub_helper(helpers, acks),
      send_reply: fn(_, _, _, _, _, _) { Ok("sent-ok") },
    )
  let assert Ok(_) = manager.start_with(gw, startup, deps)
  use <- albedo_protect.finally(run: _, after: fn() { manager.stop(gw) })
  let helper = await_subject(helpers)
  let _ = await_ready(gw, pair)

  helper_port.notify(helper, [#("op", json.string("emit_lost"))])
  let assert Ok(body) = process.receive(posted, 2000)
  assert string.ends_with(body, ledger.lost)
  assert ledger.cursor(db, pair) == Ok(Some(11))
  await_condition(fn() { read_acks(acks) == ["11"] })
}

/// Regression: when a reply's sender exited, the manager drained the next
/// queued reply for the pairing it had cached, so after `photon setup`
/// re-paired, the old helper still sent the old chat's queued answers. The
/// manager now rereads the pairing when a sender exits, and a claim commits
/// only while the helper's generation is published.
pub fn a_repairing_stops_the_old_outbox_test() -> Nil {
  let #(ledger_store, db, startup, _) = open_fixture(False)
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair_a = Pair("s1", "spectrum:p1", "+15550101111")
  let pair_b = Pair("s2", "spectrum:p1", "+15550101111")
  let cell = new_cell(Some(config.loaded_for_test(pair_a, [], "sec")))
  use <- albedo_protect.finally(run: _, after: fn() { stop_cell(cell) })
  let sent = process.new_subject()
  let unblock = process.new_subject()
  let helpers = process.new_subject()
  let gw = manager.new()
  let deps = blocked_deps(db, helpers, cell, sent, unblock)
  let assert Ok(_) = manager.start_with(gw, startup, deps)
  use <- albedo_protect.finally(run: _, after: fn() { manager.stop(gw) })
  let _ = await_subject(helpers)
  let _ = await_ready(gw, pair_a)
  let generation = paired(db, pair_a)
  let key = fn(guid) {
    "[\"photon\",\"s1\",\"spectrum:p1\",\"+15550101111\",\"" <> guid <> "\"]"
  }
  list.each(["g-1", "g-2"], fn(guid) {
    let assert Ok(True) =
      ledger.receive_event(
        db,
        startup.inbox,
        pair_a,
        generation,
        case guid {
          "g-1" -> 1
          _ -> 2
        },
        Some(ledger.Received(ledger.Text(guid, "hi", []))),
      )
    Nil
  })
  let assert Ok(Nil) =
    store.writing(ledger_store, fn(conn) {
      use _ <- result.try(ledger.enqueue_answer(conn, "s1", key("g-1"), "a1"))
      ledger.enqueue_answer(conn, "s1", key("g-2"), "a2")
    })
  manager.reconcile(gw)
  // The first answer is being sent when the pairing moves to B.
  let wait = await_subject(unblock)
  let _ =
    update_cell(cell, fn(_) { Some(config.loaded_for_test(pair_b, [], "sec")) })
  process.send(wait, Nil)
  let assert Ok(_) = process.receive(sent, 5000)
  assert process.receive(unblock, 300) == Error(Nil)
  // A's second answer stays queued for A, and no claim for A's old
  // generation commits once B is published.
  let assert Ok(_) = ledger.publish_pairing(db, Some(pair_b))
  assert ledger.claim_queued(db, pair_a, generation) == Ok(None)
}

fn blocked_deps(
  db: storage.Storage,
  helpers: Subject(helper_port.Helper),
  cell: Subject(CellMsg(option.Option(config.Loaded))),
  sent: Subject(String),
  unblock: Subject(Subject(Nil)),
) -> manager.Deps {
  manager.Deps(
    tick_ms: 60_000,
    read_config: fn() { read_cell(cell) },
    is_permitted: fn(p) { selection.deliverable(db, p.session, "photon") },
    read_threaded: fn() { False },
    open_helper: spawn_stub_helper(helpers, ready: True),
    send_reply: fn(_, _, _, guid, _, _) {
      let wait = process.new_subject()
      process.send(unblock, wait)
      let _ = process.receive(wait, 5000)
      process.send(sent, guid)
      Ok("sent-ok")
    },
  )
}

pub fn helper_down_triggers_backoff_and_ready_or_pair_change_resets_it_test() -> Nil {
  let previous_scale = albedo_clock.scale()
  albedo_clock.set_scale(50)
  use <-
    albedo_protect.finally(run: _, after: fn() {
      albedo_clock.set_scale(previous_scale)
    })

  let #(ledger_store, db, startup, _) = open_fixture(False)
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair1 = Pair("s1", "spectrum:p1", "+15550101111")
  let pair2 = Pair("s2", "spectrum:p2", "+15550102222")
  let mode_cell =
    new_cell(#(Some(config.loaded_for_test(pair1, [], "sec")), False, 0))
  use <- albedo_protect.finally(run: _, after: fn() { stop_cell(mode_cell) })
  let helpers = process.new_subject()
  let gw = manager.new()
  let deps = backoff_deps(db, helpers, mode_cell)
  let assert Ok(_) = manager.start_with(gw, startup, deps)
  use <- albedo_protect.finally(run: _, after: fn() { manager.stop(gw) })

  check_backoff(gw, helpers, mode_cell)
  // Changing pair resets failures to 0 and connects immediately without waiting.
  let _ =
    update_cell(mode_cell, fn(s) {
      #(Some(config.loaded_for_test(pair2, [], "sec")), True, s.2)
    })
  manager.reconcile(gw)
  let helper2 = await_subject(helpers)
  let helper2_pid = helper_port.pid(helper2)
  let helper2_mon = process.monitor(helper2_pid)
  use <-
    albedo_protect.finally(run: _, after: fn() {
      process.demonitor_process(helper2_mon)
    })
  let _ = await_ready(gw, pair2)
  let assert Some(snap_ready) = manager.snapshot(gw)
  assert snap_ready.failures == 0

  check_recovery(gw, helpers, pair2, helper2_pid, helper2_mon)
}

fn backoff_deps(
  db: storage.Storage,
  helpers: Subject(helper_port.Helper),
  mode_cell: Subject(CellMsg(#(option.Option(config.Loaded), Bool, Int))),
) -> manager.Deps {
  manager.Deps(
    tick_ms: 60_000,
    read_config: fn() { read_cell(mode_cell).0 },
    is_permitted: fn(p) { selection.deliverable(db, p.session, "photon") },
    read_threaded: fn() { False },
    open_helper: fn(env, on_line) {
      let #(_, should_ready, opens) =
        update_cell(mode_cell, fn(s) { #(s.0, s.1, s.2 + 1) })
      case opens < 2 {
        True -> Error("simulated open failure")
        False -> spawn_stub_helper(helpers, ready: should_ready)(env, on_line)
      }
    },
    send_reply: fn(_, _, _, _, _, _) { Ok("sent-ok") },
  )
}

fn check_backoff(
  gw: manager.Manager,
  helpers: Subject(helper_port.Helper),
  mode_cell: Subject(CellMsg(#(option.Option(config.Loaded), Bool, Int))),
) -> Nil {
  manager.reconcile(gw)
  let assert Some(snap1) = manager.snapshot(gw)
  assert snap1.failures == 1
  assert !snap1.has_helper

  // Immediate reconcile before backoff expires must NOT open again. A busy
  // machine can take longer than the backoff to get here, and then it may.
  manager.reconcile(gw)
  let opens = read_cell(mode_cell).2
  assert opens == 1 || albedo_clock.monotonic_ms() >= snap1.retry_at

  // Once scaled backoff (1000 / 50 = 20 ms) passes, reconcile opens again.
  await_condition(fn() { albedo_clock.monotonic_ms() >= snap1.retry_at })
  manager.reconcile(gw)
  let helper1 = await_subject(helpers)
  let helper1_pid = helper_port.pid(helper1)
  let helper1_mon = process.monitor(helper1_pid)
  use <-
    albedo_protect.finally(run: _, after: fn() {
      process.demonitor_process(helper1_mon)
    })
  // Killing helper before it sends "ready" keeps incrementing failures.
  process.kill(helper1_pid)
  await_down(helper1_mon)
  await_condition(fn() {
    case manager.snapshot(gw) {
      Some(s) -> !s.has_helper && s.failures == 2
      None -> False
    }
  })
}

fn check_recovery(
  gw: manager.Manager,
  helpers: Subject(helper_port.Helper),
  pair2: Pair,
  helper2_pid: process.Pid,
  helper2_mon: process.Monitor,
) -> Nil {
  // Exiting via child exit resets cleanly on next "ready" too.
  process.kill(helper2_pid)
  await_down(helper2_mon)
  await_condition(fn() {
    case manager.snapshot(gw) {
      Some(s) -> !s.has_helper && s.failures == 1
      None -> False
    }
  })
  let assert Some(snap_after_kill) = manager.snapshot(gw)
  await_condition(fn() {
    albedo_clock.monotonic_ms() >= snap_after_kill.retry_at
  })
  manager.reconcile(gw)
  let helper3 = await_subject(helpers)
  let helper3_mon = process.monitor(helper_port.pid(helper3))
  use <-
    albedo_protect.finally(run: _, after: fn() {
      process.demonitor_process(helper3_mon)
    })
  let _ = await_ready(gw, pair2)
  let assert Some(snap_reset) = manager.snapshot(gw)
  assert snap_reset.failures == 0
}

pub fn unlinked_sender_crash_and_kill_clear_sender_without_crashing_manager_test() -> Nil {
  let #(ledger_store, db, startup, _) = open_fixture(False)
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair = Pair("s1", "spectrum:p1", "+15550101111")
  let loaded = config.loaded_for_test(pair, [], "sec")
  let helpers = process.new_subject()
  let sent = process.new_subject()
  let blocked_pid = process.new_subject()
  let gw = manager.new()
  let deps = crashing_sender_deps(db, helpers, loaded, sent, blocked_pid)
  let assert Ok(started) = manager.start_with(gw, startup, deps)
  let manager_pid = started.pid
  use <- albedo_protect.finally(run: _, after: fn() { manager.stop(gw) })

  let helper = await_subject(helpers)
  let helper_mon = process.monitor(helper_port.pid(helper))
  use <-
    albedo_protect.finally(run: _, after: fn() {
      process.demonitor_process(helper_mon)
    })
  let _ = await_ready(gw, pair)

  // 1. Panic inside send_reply is caught by albedo_protect.attempt, SenderDown
  //    clears state.sender and drains the next queued message.
  let assert Ok(True) =
    ledger.receive_event(
      db,
      startup.inbox,
      pair,
      paired(db, pair),
      1,
      Some(ledger.Received(ledger.Text("g-panic", "hi 1", []))),
    )
  let assert Ok(True) =
    ledger.receive_event(
      db,
      startup.inbox,
      pair,
      paired(db, pair),
      2,
      Some(ledger.Received(ledger.Text("g-ok", "hi 2", []))),
    )
  let key1 = "[\"photon\",\"s1\",\"spectrum:p1\",\"+15550101111\",\"g-panic\"]"
  let key2 = "[\"photon\",\"s1\",\"spectrum:p1\",\"+15550101111\",\"g-ok\"]"
  let assert Ok(Nil) =
    store.writing(ledger_store, fn(conn) {
      use _ <- result.try(ledger.enqueue_answer(conn, "s1", key1, "ans-1"))
      ledger.enqueue_answer(conn, "s1", key2, "ans-2")
    })

  manager.reconcile(gw)
  assert await_subject(sent) == #("g-ok", "ans-2")
  await_idle_sender(gw)

  // 2. Directly killing the spawned sender PID does NOT crash the manager.
  let assert Ok(True) =
    ledger.receive_event(
      db,
      startup.inbox,
      pair,
      paired(db, pair),
      3,
      Some(ledger.Received(ledger.Text("g-kill", "hi 3", []))),
    )
  let key3 = "[\"photon\",\"s1\",\"spectrum:p1\",\"+15550101111\",\"g-kill\"]"
  let assert Ok(Nil) =
    store.writing(ledger_store, fn(conn) {
      ledger.enqueue_answer(conn, "s1", key3, "ans-3")
    })
  manager.reconcile(gw)
  let sender_pid = await_subject(blocked_pid)
  let sender_mon = process.monitor(sender_pid)
  use <-
    albedo_protect.finally(run: _, after: fn() {
      process.demonitor_process(sender_mon)
    })
  process.kill(sender_pid)
  await_down(sender_mon)
  await_idle_sender(gw)
  assert process.is_alive(manager_pid)
  let assert Ok(_) = manager.connected(gw, pair)
  Nil
}

fn crashing_sender_deps(
  db: storage.Storage,
  helpers: Subject(helper_port.Helper),
  loaded: config.Loaded,
  sent: Subject(#(String, String)),
  blocked_pid: Subject(process.Pid),
) -> manager.Deps {
  manager.Deps(
    tick_ms: 60_000,
    read_config: fn() { Some(loaded) },
    is_permitted: fn(p) { selection.deliverable(db, p.session, "photon") },
    read_threaded: fn() { True },
    open_helper: spawn_stub_helper(helpers, ready: True),
    send_reply: fn(_, _, _, guid, text, thread) {
      assert thread == True
      case guid {
        "g-panic" -> panic as "simulated sender panic"
        "g-kill" -> {
          process.send(blocked_pid, process.self())
          process.sleep_forever()
          Ok("unreachable")
        }
        _ -> {
          process.send(sent, #(guid, text))
          Ok("sent-" <> guid)
        }
      }
    },
  )
}

fn await_idle_sender(gw: manager.Manager) -> Nil {
  await_condition(fn() {
    case manager.snapshot(gw) {
      Some(s) -> !s.has_sender
      None -> False
    }
  })
}

// --- Helpers ----------------------------------------------------------------

fn open_fixture(
  global_enabled: Bool,
) -> #(store.Store, storage.Storage, extension.Startup, Subject(String)) {
  let posted = process.new_subject()
  let tables = fixture_tables()
  let assert Ok(ledger_store) =
    store.start(
      ":memory:",
      fn(conn) {
        use _ <- result.try(albedo_sqlite.exec(
          "CREATE TABLE sessions(id TEXT PRIMARY KEY, stage TEXT NOT NULL DEFAULT 'idle', moved TEXT);INSERT INTO sessions(id, stage, moved) VALUES('s1', 'idle', NULL), ('s2', 'idle', NULL);",
          on: conn,
        ))
        use _ <- result.try(extension_sql.create_session_extensions(db: conn))
        use _ <- result.try(
          grants.publish_in(conn, case global_enabled {
            True -> ["photon"]
            False -> []
          }),
        )
        albedo_sqlite.run(
          "INSERT INTO session_extensions(session, name, enabled) VALUES('s1', 'photon', 1), ('s2', 'photon', 1)",
          on: conn,
          with: [],
        )
      },
      tables,
    )
  let inbox = fixture_inbox(posted)
  let db =
    storage.new(ledger_store, "photon", ledger.tables)
    |> storage.declare([
      capability.Selection,
      capability.Inbox,
      capability.Correspondence,
    ])
  let assert Ok(Nil) = ledger.initialise(db, inbox)
  let startup = fixture_startup(inbox, db, global_enabled)
  #(ledger_store, db, startup, posted)
}

fn unused_one(_: a) -> Result(value, String) {
  Error("unused")
}

fn unused_two(_: a, _: b) -> Result(value, String) {
  Error("unused")
}

fn unused_three(_: a, _: b, _: c) -> Result(value, String) {
  Error("unused")
}

fn unused_four(_: a, _: b, _: c, _: d) -> Result(value, String) {
  Error("unused")
}

fn unused_five(_: a, _: b, _: c, _: d, _: e) -> Result(value, String) {
  Error("unused")
}

fn empty_rows(_: a, _: b) -> Result(List(row), String) {
  Ok([])
}

fn mail_tables() -> core_tables.Mail {
  core_tables.Mail(
    statuses: empty_rows,
    queued: empty_rows,
    filed: fn(_, _, _, _, _) { Ok([]) },
    unfiled_recipients: empty_rows,
    file: fn(_, _, _) { Ok(Nil) },
    requested: empty_rows,
    open_counts: unused_two,
  )
}

fn fixture_tables() -> core_tables.Tables {
  core_tables.Tables(
    sessions: core_tables.Sessions(
      names: unused_two,
      summaries: unused_two,
      find: unused_two,
      all: unused_one,
      occupied: unused_two,
      standing: fn(_, _) { Ok(Some(Standing(importing: False, moved: False))) },
      importing: unused_two,
      info: unused_two,
      listing: unused_four,
      acp_marker: unused_two,
      context_use: unused_two,
      prompts_metadata: unused_two,
      prompt_snapshot: unused_two,
      assistant_name: unused_two,
      agent_snapshots: unused_two,
      counts_by_cwd: unused_two,
      in_origins: unused_two,
    ),
    family: core_tables.Family(
      member: unused_two,
      children: unused_two,
      named: unused_three,
      address: unused_two,
      remote: unused_three,
      started_by: unused_two,
      role: unused_two,
      set_role: unused_three,
      verifier: unused_two,
      set_verifier: unused_three,
      peer_closed: unused_two,
    ),
    transcript: core_tables.Transcript(
      snapshot: unused_two,
      source_stats: unused_three,
      latest_user_seq: unused_four,
      rows_before: unused_three,
      seqs: unused_four,
      span: unused_three,
      image_fits: unused_four,
      sources: unused_five,
      conversation_page: unused_four,
      user_payload: unused_three,
      uploads: unused_four,
      newest: unused_three,
      bounds: unused_two,
      window: unused_two,
      candidates: unused_three,
      holding: unused_four,
      payloads: unused_four,
    ),
    mail: mail_tables(),
    images: core_tables.Images(payload: unused_two, insert: fn(_, _) { Ok(Nil) }),
    requests: core_tables.Requests(last_turn: unused_two, outputs: unused_three),
    trace: core_tables.untraced(),
    transfers: core_tables.Transfers(occurrence: unused_four),
  )
}

fn fixture_inbox(posted: Subject(String)) -> input.Inbox {
  input.Inbox(
    initialise: fn(_) { Ok(Nil) },
    post: fn(_, item) {
      process.send(posted, item.text)
      Ok(True)
    },
    post_in: fn(_, item) {
      process.send(posted, item.text)
      Ok(True)
    },
    post_image_event_in: fn(_, _) { Ok(True) },
    defer_events_in: fn(_, _, _, _) { Ok(Nil) },
    withdraw: fn(_, _, _) { Ok(False) },
    waiting: fn(_, _, _) { Ok([]) },
  )
}

fn fixture_startup(
  inbox: input.Inbox,
  db: storage.Storage,
  global_enabled: Bool,
) -> extension.Startup {
  extension.Startup(
    inbox: inbox,
    invalidate: fn(_, _, _) { Nil },
    selection: selection.Selection(
      enabled_by_default: fn(name) { name == "photon" && global_enabled },
      session_allows: fn(_, _, _) { True },
      raised_caps: fn() { [] },
      raise_cap: fn(_, _) { Ok(Nil) },
    ),
    peers: peers.empty(),
    storage: db,
    kernel_events: sdk_kernel.no_events(),
    editor_servers: editor_mcp.no_servers(),
  )
}

fn spawn_stub_helper(
  opened: Subject(helper_port.Helper),
  ready ready: Bool,
) -> manager.Opener {
  stub_helper(opened, ready, "None")
}

/// A ready stub helper that appends each acknowledged sequence to `acks`.
fn recording_stub_helper(
  opened: Subject(helper_port.Helper),
  acks: String,
) -> manager.Opener {
  stub_helper(opened, True, json.to_string(json.string(acks)))
}

/// `acks` is a Python expression: `None`, or the path to append ACKs to.
fn stub_helper(
  opened: Subject(helper_port.Helper),
  ready: Bool,
  acks: String,
) -> manager.Opener {
  fn(_, on_line) {
    let assert Ok(python) = subprocess.on_path("python3")
    let ready_line = case ready {
      True -> "sys.stdout.write(json.dumps({'type': 'ready'}) + '\\n')\n"
      False -> ""
    }
    let script =
      "import json, sys\n"
      <> "seq = 10\n"
      <> "acks = "
      <> acks
      <> "\n"
      <> ready_line
      <> "sys.stdout.flush()\n"
      <> "for raw in sys.stdin:\n"
      <> "    msg = json.loads(raw)\n"
      <> "    if msg.get('op') == 'emit_event':\n"
      <> "        seq += 1\n"
      <> "        sys.stdout.write(json.dumps({'type': 'event', 'sequence': seq, 'message': {'guid': f'g-{seq}', 'text': 'hello'}}) + '\\n')\n"
      <> "        sys.stdout.flush()\n"
      <> "    elif msg.get('op') == 'emit_lost':\n"
      <> "        seq += 1\n"
      <> "        sys.stdout.write(json.dumps({'type': 'event', 'sequence': seq, 'message': None, 'lost': True}) + '\\n')\n"
      <> "        sys.stdout.flush()\n"
      // The real helper refuses a start without the daemon's limits.
      <> "    elif msg.get('op') == 'start':\n"
      <> "        limits = msg.get('limits') or {}\n"
      <> "        if not all(isinstance(limits.get(k), int) and limits[k] > 0 for k in ('frame', 'text', 'guid')):\n"
      <> "            sys.exit(3)\n"
      <> "    elif msg.get('op') == 'ack' and acks:\n"
      <> "        with open(acks, 'a') as out:\n"
      <> "            out.write(str(msg['sequence']) + '\\n')\n"
    let result =
      helper_port.open_command(python, ["-u", "-c", script], 65_536, on_line)
    case result {
      Ok(helper) -> {
        process.send(opened, helper)
        Ok(helper)
      }
      Error(reason) -> Error(reason)
    }
  }
}

fn await_subject(subject: Subject(a)) -> a {
  let assert Ok(value) = process.receive(subject, 10_000)
  value
}

fn await_down(monitor: process.Monitor) -> Nil {
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(10_000)
  Nil
}

fn await_ready(gw: manager.Manager, pair: Pair) -> helper_port.Helper {
  await_condition(fn() { result.is_ok(manager.connected(gw, pair)) })
  let assert Ok(helper) = manager.connected(gw, pair)
  helper
}

fn await_condition(check: fn() -> Bool) -> Nil {
  await_condition_loop(check, albedo_clock.monotonic_ms() + 10_000)
}

fn await_condition_loop(check: fn() -> Bool, deadline: Int) -> Nil {
  case check() {
    True -> Nil
    False -> {
      assert albedo_clock.monotonic_ms() < deadline
      // nolint: albedo_test_sleep -- Polling interval in await_condition_loop.
      process.sleep(5)
      await_condition_loop(check, deadline)
    }
  }
}

type CellMsg(s) {
  Read(Subject(s))
  Update(fn(s) -> s, Subject(s))
  StopCell
}

fn new_cell(initial: s) -> Subject(CellMsg(s)) {
  let assert Ok(started) =
    actor.new(initial)
    |> actor.on_message(fn(state, msg) {
      case msg {
        Read(reply) -> {
          process.send(reply, state)
          actor.continue(state)
        }
        Update(f, reply) -> {
          let next = f(state)
          process.send(reply, next)
          actor.continue(next)
        }
        StopCell -> actor.stop()
      }
    })
    |> actor.start
  started.data
}

fn read_cell(cell: Subject(CellMsg(s))) -> s {
  process.call(cell, 5000, Read)
}

fn update_cell(cell: Subject(CellMsg(s)), f: fn(s) -> s) -> s {
  process.call(cell, 5000, Update(f, _))
}

fn stop_cell(cell: Subject(CellMsg(s))) -> Nil {
  process.send(cell, StopCell)
}

fn read_acks(path: String) -> List(String) {
  let text =
    albedo_file.read(path)
    |> result.try(bit_array.to_string)
    |> result.unwrap("")
  string.split(text, "\n") |> list.filter(fn(line) { line != "" })
}

/// The generation that publishes `pair`, publishing it when it is not.
fn paired(db: storage.Storage, pair: Pair) -> Int {
  let assert Ok(generation) = ledger.publish_pairing(db, Some(pair))
  generation
}

fn queue_length(pid: Pid) -> Int {
  process_info(pid, atom.create("message_queue_len")).1
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: Atom) -> #(Atom, Int)
