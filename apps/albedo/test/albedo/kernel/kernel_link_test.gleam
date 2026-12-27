//// A replayed host call must never run twice, and only a call an earlier
//// daemon started without answering may come back as "outcome unknown". The
//// replay that reaches this ledger needs a daemon restart between a call and
//// its acknowledgement, which E2E cannot place; the ledger is driven here.

import albedo/generated/sql/kernel/link_sql
import albedo/kernel as python
import albedo/kernel/driver
import albedo/kernel/driver/owner as driver_owner
import albedo/kernel/journal
import albedo/kernel/kernel_link_fixture
import albedo/kernel/link
import albedo/kernel/process/launch
import albedo/kernel/process/native
import albedo/kernel/protocol/frame as kernel_frame
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import sqlight

fn recorded() -> #(store.Store, link.Record) {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let record =
    link_sql.KernelRow(
      session: "s",
      kernel: "k1",
      token: "t",
      run_dir: "/nowhere",
      cwd: "/tmp",
      modules: "[]",
      out_seq: 0,
      owned: "{}",
    )
  let assert Ok(_) = link.create(ledger, record)
  #(ledger, record)
}

pub fn staged_lookup_does_not_decode_another_sessions_record_test() -> Nil {
  let #(ledger, record) = recorded()
  let staged = link.fresh(record.session, record.cwd, record.modules, "/runs")
  let unrelated = link.fresh("other", record.cwd, record.modules, "/runs")
  assert staged.run_dir == "/runs/" <> staged.kernel
  assert staged.out_seq == 0
  let assert Ok(Nil) = link.stage(ledger, staged)
  let assert Ok(Nil) = link.stage(ledger, unrelated)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        "UPDATE kernel_stages SET groups='malformed' WHERE session='other'",
        on: db,
      )
    })
  let assert Ok(Some(found)) = link.staged(ledger, record.session)
  assert found.kernel == staged.kernel
  assert link.staged(ledger, "absent") == Ok(None)
  assert link.staged_if_available(ledger, record.session) == Ok(Some(found))
  link.staged_if_available(ledger, "other") |> should.be_error
  link.stages(ledger) |> should.be_error
  let assert Ok(Nil) =
    store.query(ledger, albedo_sqlite.exec("DROP TABLE kernel_stages", on: _))
  assert link.staged_if_available(ledger, record.session) == Ok(None)
  link.staged(ledger, record.session) |> should.be_error
  assert store.close(ledger) == Ok(Nil)
}

pub fn only_the_same_named_call_can_replay_a_cell_start_test() -> Nil {
  let #(ledger, record) = recorded()
  let scope = storage.host(ledger)
  let assert Ok(Nil) = journal.initialise(scope)
  let assert Ok(named) = journal.begin(scope, record.session, "pass")
  let assert Ok(anonymous) = journal.begin(scope, record.session, "pass")
  let assert Ok(Nil) = journal.mark_started(scope, named, Some("first"))
  let assert Ok(Nil) = journal.mark_started(scope, named, Some("first"))
  journal.mark_started(scope, named, Some("second")) |> should.be_error
  journal.mark_started(scope, named, None) |> should.be_error
  let assert Ok(Nil) = journal.mark_started(scope, anonymous, None)
  journal.mark_started(scope, anonymous, None) |> should.be_error
  journal.mark_started(scope, anonymous, Some("first")) |> should.be_error
  let assert Ok(Nil) = journal.finish(scope, named, Error(python.Lost))
  journal.mark_started(scope, named, Some("first")) |> should.be_error
  journal.mark_started(scope, "absent", None) |> should.be_error
  assert store.close(ledger) == Ok(Nil)
}

pub fn a_replayed_call_is_answered_not_run_again_test() -> Nil {
  let #(ledger, record) = recorded()
  link.call(ledger, record, "c1") |> should.equal(link.Fresh)
  let assert Ok(_) =
    link.reply(ledger, record, "c1", 1, "{\"type\":\"reply\"}", 0)
  // The kernel never saw our ack and sends the call again: its reply is
  // already on the way through the outbox.
  link.call(ledger, record, "c1") |> should.equal(link.Answered)
  link.pending(ledger, record)
  |> should.equal(Ok([#(1, "{\"type\":\"reply\"}")]))
  // Once the kernel has the reply, the call and its frame are gone.
  let assert Ok(_) = link.ack(ledger, record, 1)
  link.pending(ledger, record) |> should.equal(Ok([]))
  assert store.close(ledger) == Ok(Nil)
}

pub fn the_replay_limit_counts_utf8_bytes_test() -> Nil {
  let #(ledger, record) = recorded()
  // Fill the outbox to 1024 bytes below its limit with eight frames.
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "WITH RECURSIVE frames(seq) AS (
         VALUES(1) UNION ALL SELECT seq + 1 FROM frames WHERE seq < 8
       )
       INSERT INTO kernel_outbox(session,kernel,seq,frame)
       SELECT ?,?,seq,printf('%.*c', 8388480, 'x') FROM frames",
      [sqlight.text(record.session), sqlight.text(record.kernel)],
    )
  let frame = json.string(string.repeat("🙂", 300)) |> json.to_string
  let assert Ok(_) = link.persist(ledger, record, 9, frame, 0, None)
  let assert Ok([2]) =
    store_fixture.read(
      ledger,
      "SELECT min(seq) FROM kernel_outbox",
      [],
      decode.field(0, decode.int, decode.success),
    )
  assert store.close(ledger) == Ok(Nil)
}

pub fn a_replayed_call_whose_reply_the_outbox_dropped_is_not_answered_test() -> Nil {
  let #(ledger, record) = recorded()
  link.call(ledger, record, "c1") |> should.equal(link.Fresh)
  let assert Ok(_) =
    link.reply(ledger, record, "c1", 1, "{\"type\":\"reply\"}", 0)
  // While the kernel is detached, newer frames push the reply out of the
  // outbox: one frame past its 64 MiB, which drops every older one.
  let assert Ok(_) =
    link.persist(
      ledger,
      record,
      2,
      json.string(string.repeat("x", 67_108_864)) |> json.to_string,
      0,
      None,
    )
  let assert Ok([2]) =
    store_fixture.read(
      ledger,
      "SELECT seq FROM kernel_outbox",
      [],
      decode.field(0, decode.int, decode.success),
    )
  // The kernel sends the call again. No reply is on its way, so the call
  // must not read as answered, which would leave the cell waiting for good,
  // and it must not run a second time either.
  link.call(ledger, record, "c1") |> should.equal(link.Dropped)
  assert store.close(ledger) == Ok(Nil)
}

pub fn a_call_an_earlier_daemon_never_answered_is_unknown_test() -> Nil {
  let #(ledger, record) = recorded()
  link.call(ledger, record, "c1") |> should.equal(link.Fresh)
  // The daemon restarted before answering: a replay must not run it again.
  link.call(ledger, record, "c1") |> should.equal(link.Unknown)
  assert store.close(ledger) == Ok(Nil)
}

pub fn a_restarted_daemon_resends_and_keeps_counting_test() -> Nil {
  let #(ledger, record) = recorded()
  let assert Ok(_) =
    link.persist(ledger, record, 1, "{\"a\":1}", 0, option.None)
  // The kernel's ack of frame 1 is applied with the next saved frame.
  let assert Ok(_) =
    link.persist(ledger, record, 2, "{\"a\":2}", 1, option.None)
  let assert Ok(found) = link.find(ledger, "s") |> option.to_result(Nil)
  found.out_seq |> should.equal(2)
  link.pending(ledger, found) |> should.equal(Ok([#(2, "{\"a\":2}")]))
  let assert Ok(_) = link.forget(ledger, found)
  link.find(ledger, "s") |> should.equal(option.None)
  assert store.close(ledger) == Ok(Nil)
}

pub fn failed_renumber_restore_preserves_frames_claim_and_counter_test() -> Nil {
  let #(ledger, record) = recorded()
  link.call(ledger, record, "c") |> should.equal(link.Fresh)
  let assert Ok(Nil) = link.reply(ledger, record, "c", 1, "reply", 0)
  let assert Ok(Nil) = link.persist(ledger, record, 2, "output", 0, None)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        "CREATE TRIGGER fail_restore BEFORE UPDATE OF seq ON kernel_outbox
         WHEN OLD.seq < 0 AND NEW.seq > 0
         BEGIN SELECT RAISE(ABORT, 'restore failed'); END",
        on: db,
      )
    })
  link.renumber(ledger, record, 1, 3) |> should.equal(Error("restore failed"))
  // Inspect durable rows before making any further changes to the ledger.
  let assert Ok(frames) = link.pending(ledger, record)
  let counter = link.find(ledger, record.session)
  let claims =
    store_fixture.read(
      ledger,
      "SELECT reply_seq FROM kernel_calls WHERE kernel=? AND call='c'",
      [sqlight.text(record.kernel)],
      decode.field(0, decode.int, decode.success),
    )
  assert store.close(ledger) == Ok(Nil)
  frames |> should.equal([#(1, "reply"), #(2, "output")])
  claims |> should.equal(Ok([1]))
  let assert option.Some(found) = counter
  found.out_seq |> should.equal(2)
}

pub fn the_jobs_of_a_kernel_found_gone_are_named_until_the_next_one_boots_test() -> Nil {
  let #(ledger, record) = recorded()
  // Two awaited jobs (one with no command) and a service, as the port owner
  // records them; only what a model waits on is reported, by id.
  let owned =
    "{\"pid\":1,\"groups\":{\"b\":{\"command\":\"sleep 5\",\"service\":false},\"a\":{\"command\":null,\"service\":false},\"s\":{\"command\":\"serve\",\"service\":true}}}"
  link.lose_with_reason(
    ledger,
    link_sql.KernelRow(..record, owned: owned),
    option.Some("received SIGTERM"),
  )
  link.lost_with_reason(ledger, "s")
  |> should.equal(#(
    [#("a", ""), #("b", "sleep 5")],
    option.Some("received SIGTERM"),
  ))
  link.lost_with_reason(ledger, "other").0 |> should.equal([])
  // A kernel that booted has taken the report with its own record.
  let assert Ok(_) =
    link.create(ledger, link_sql.KernelRow(..record, kernel: "k2"))
  link.lost_with_reason(ledger, "s").0 |> should.equal([])
  assert store.close(ledger) == Ok(Nil)
}

pub fn failed_claim_and_persistence_return_unavailable_or_error_test() -> Nil {
  let #(ledger, record) = recorded()
  let bound = link.bind(ledger, record)
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      let _ =
        albedo_sqlite.exec(
          "CREATE TRIGGER fail_calls BEFORE INSERT ON kernel_calls BEGIN SELECT RAISE(ABORT, 'disk full'); END;",
          on: db,
        )
      albedo_sqlite.exec(
        "CREATE TRIGGER fail_outbox BEFORE INSERT ON kernel_outbox BEGIN SELECT RAISE(ABORT, 'disk full'); END;",
        on: db,
      )
    })
  link.call(ledger, record, "c1") |> should.equal(link.Unavailable)
  bound.call("c1") |> should.equal(link.Unavailable)
  let assert Error(_) = bound.persist(1, "{}", 0, option.None)
  let assert Error(_) = bound.reply("c1", 1, "{}", 0)
  assert store.close(ledger) == Ok(Nil)
}

// The driver's call, reply, and execute paths with failing link persistence:
// duplicate external effects and false outbox sequence advancement cannot
// happen across storage failures and reconnects.

fn failing_link(
  call: link.CallState,
  persist: Result(Nil, String),
  reply: Result(Nil, String),
) -> link.Link {
  link.Link(
    ..kernel_link_fixture.new(),
    persist: fn(_, _, _, _) { persist },
    call: fn(_) { call },
    reply: fn(_, _, _, _) { reply },
  )
}

/// A host that says each time it runs.
fn effecting(effects: Subject(Nil)) -> fn(String, Dynamic) -> String {
  fn(_, _) {
    process.send(effects, Nil)
    "{\"ok\":true}"
  }
}

fn call_frame() -> kernel_frame.Frame {
  let assert Ok(body) =
    json.parse(
      "{\"type\":\"call\",\"id\":\"c1\",\"method\":\"mcp.ping\",\"args\":{}}",
      decode.dynamic,
    )
  kernel_frame.read(body)
}

fn effects_seen(effects: Subject(Nil), count: Int) -> Int {
  case process.receive(effects, 50) {
    Ok(Nil) -> effects_seen(effects, count + 1)
    Error(Nil) -> count
  }
}

pub fn failed_claim_does_not_execute_host_call_test() -> Nil {
  let effects = process.new_subject()
  let state =
    driver.detached(
      process.self(),
      failing_link(link.Unavailable, Ok(Nil), Error("disk full")),
      effecting(effects),
      "k1",
    )
  let handled = driver.handle_frame(call_frame(), state)
  assert handled.out == 0
  assert effects_seen(effects, 0) == 0
}

pub fn failed_reply_persistence_does_not_advance_out_or_rerun_effect_test() -> Nil {
  let effects = process.new_subject()
  let failing = failing_link(link.Fresh, Ok(Nil), Error("disk full"))
  let state = driver.detached(process.self(), failing, effecting(effects), "k1")
  let handled = driver.handle_frame(call_frame(), state)
  // The host call runs off the driver and answers on its tick subject.
  let assert Ok(driver.HostReply("c1", answer)) =
    process.receive(driver.ticks(process.self()), 2000)
  let replied = driver.host_reply("c1", answer, handled)
  assert replied.out == 0
  assert !dict.has_key(replied.calls, "c1")
  // Reconnect and replay after storage recovers: the ledger has no reply,
  // so the call's outcome is unknown and it is not run again.
  let recovered =
    driver.State(..replied, link: failing_link(link.Unknown, Ok(Nil), Ok(Nil)))
  let replayed = driver.handle_frame(call_frame(), recovered)
  assert replayed.out == 1
  assert effects_seen(effects, 0) == 1
}

pub fn failed_execute_persistence_returns_error_without_advancing_out_test() -> Nil {
  let state =
    driver.detached(
      process.self(),
      failing_link(link.Fresh, Error("disk full"), Ok(Nil)),
      fn(_, _) { "{\"ok\":true}" },
      "k1",
    )
  let kernel = process.spawn_unlinked(fn() { driver_owner.serve(state) })
  let result = driver.execute(kernel, "cell-1", "{\"code\":\"1\"}", 5000, None)
  process.kill(kernel)
  assert result
    == Error(driver.Unavailable("kernel ledger persistence failed: disk full"))
}

/// A link that hands each reply frame it persists to `frames`.
fn recording_link(frames: Subject(String)) -> link.Link {
  link.Link(
    ..failing_link(link.Fresh, Ok(Nil), Ok(Nil)),
    reply: fn(_, _, frame, _) {
      process.send(frames, frame)
      Ok(Nil)
    },
  )
}

pub fn a_reply_too_deep_for_the_kernel_fails_its_call_test() -> Nil {
  // The kernel's reader cannot take this reply. Sent as it came, it would
  // detach the kernel and come back on every reattach, so the call would
  // never end. It goes out as a failed reply instead, and the call is done.
  let frames = process.new_subject()
  let state =
    driver.detached(
      process.self(),
      recording_link(frames),
      fn(_, _) { "{\"ok\":true}" },
      "k1",
    )
  let deep =
    "{\"ok\":true,\"value\":"
    <> string.repeat("[", 100_000)
    <> string.repeat("]", 100_000)
    <> "}"
  let replied = driver.host_reply("c1", deep, state)
  assert replied.out == 1
  let assert Ok(frame) = process.receive(frames, 0)
  let assert Ok(#(False, "too_deep")) =
    json.parse(frame, {
      use ok <- decode.subfield(["value", "ok"], decode.bool)
      use code <- decode.subfield(["value", "code"], decode.string)
      decode.success(#(ok, code))
    })
  Nil
}

pub fn a_restarted_daemon_numbers_past_an_unsaved_reply_test() -> Nil {
  // A replayable call's reply to a greeted kernel is not saved: the kernel
  // resends the call to a restarted daemon. Its seq must still count, or the restarted daemon
  // numbers its next frame (the next cell's execute) at a seq the kernel has
  // already seen, and the kernel drops that cell as a repeat.
  let #(ledger, record) = recorded()
  let state =
    driver.State(
      ..driver.detached(
        process.self(),
        link.bind(ledger, record),
        fn(_, _) { "{\"ok\":true,\"value\":null}" },
        "k1",
      ),
      // The reply goes to a connected kernel that has greeted.
      greeted: True,
    )
  let assert Ok(body) =
    json.parse(
      "{\"type\":\"call\",\"id\":\"c1\",\"method\":\"cells.started\",\"args\":{\"id\":\"cell-1\"}}",
      decode.dynamic,
    )
  let handled = driver.handle_frame(kernel_frame.read(body), state)
  let assert Ok(driver.HostReply("c1", answer)) =
    process.receive(driver.ticks(process.self()), 2000)
  let replied = driver.host_reply("c1", answer, handled)
  assert replied.out == 1
  link.pending(ledger, record) |> should.equal(Ok([]))
  let assert option.Some(restarted) = link.find(ledger, "s")
  assert restarted.out_seq == 1
  assert store.close(ledger) == Ok(Nil)
}

/// The sequenced frames a driver wrote to its relay (this process), oldest
/// first, as #(seq, frame type).
fn written() -> List(#(Int, String)) {
  let commands = launch.commands(process.self(), process.self())
  written_from(commands, [])
}

fn written_from(
  commands: Subject(launch.Command),
  seen: List(#(Int, String)),
) -> List(#(Int, String)) {
  case process.receive(commands, 0) {
    Error(Nil) -> list.reverse(seen)
    Ok(launch.Command(data)) -> {
      let text =
        bytes_tree.to_bit_array(data)
        |> bit_array.to_string
        |> result.unwrap("")
      let sequenced =
        json.parse(text, {
          use seq <- decode.field("seq", decode.int)
          use kind <- decode.subfield(["frame", "type"], decode.string)
          decode.success(#(seq, kind))
        })
      case sequenced {
        Ok(frame) -> written_from(commands, [frame, ..seen])
        Error(_) -> written_from(commands, seen)
      }
    }
    Ok(_) -> written_from(commands, seen)
  }
}

fn stepped(state: driver.State, message: driver.Message) -> driver.State {
  let assert driver.Continue(next) = driver_owner.step(state, message)
  next
}

fn connected(state: driver.State) -> Bool {
  let reply = process.new_subject()
  let _ = stepped(state, driver.FromCaller(driver.Observe(reply)))
  let assert Ok(observation) = process.receive(reply, 0)
  observation.linked
}

fn greeting(protocol: Int, ack: Int) -> driver.Message {
  json.object([
    #(
      "hello",
      json.object([
        #("protocol", json.int(protocol)),
        #("ack", json.int(ack)),
        #("ready", json.bool(True)),
      ]),
    ),
  ])
  |> json.to_string
  |> bit_array.from_string
  |> native.Data
  |> driver.FromKernel
}

fn clock_with_private_timers() -> driver.Clock {
  let parked = process.new_subject()
  driver.Clock(..driver.real_clock(), after: fn(_, tick) {
    process.send_after(parked, 0, tick)
  })
}

pub fn unreadable_outbox_defers_attach_until_pending_frames_replay_test() -> Nil {
  let #(ledger, record) = recorded()
  let assert Ok(Nil) =
    link.persist(ledger, record, 1, "{\"type\":\"acknowledged\"}", 0, None)
  let assert Ok(Nil) =
    link.persist(ledger, record, 2, "{\"type\":\"first\"}", 0, None)
  let assert Ok(Nil) =
    link.persist(ledger, record, 3, "{\"type\":\"second\"}", 0, None)
  let conn = Some(driver.Relay(process.self()))
  let opening =
    driver.State(
      ..driver.detached(
        process.self(),
        link.bind(ledger, record),
        fn(_, _) { "{}" },
        record.kernel,
      ),
      conn:,
      clock: clock_with_private_timers(),
      out: 3,
      retries: 3,
      give_up: Some(123_456),
    )
  let assert Ok(Nil) =
    store.query(ledger, albedo_sqlite.exec(
      "ALTER TABLE kernel_outbox RENAME TO hidden_outbox",
      on: _,
    ))
  let hello = greeting(driver.protocol, 1)
  let failed = stepped(opening, hello)
  assert !connected(failed)
  assert !failed.greeted
  assert failed.conn == None
  assert failed.retries == opening.retries
  assert failed.give_up == opening.give_up
  let assert Some(_) = failed.reattach
  let commands = launch.commands(process.self(), process.self())
  let assert Ok(launch.Close) = process.receive(commands, 0)
  assert written() == []

  let assert Ok(Nil) =
    store.query(ledger, albedo_sqlite.exec(
      "ALTER TABLE hidden_outbox RENAME TO kernel_outbox",
      on: _,
    ))
  let reopened = driver.State(..failed, conn:, reattach: None)
  assert !connected(reopened)
  let recovered = stepped(reopened, hello)
  assert connected(recovered)
  assert recovered.retries == 0
  assert recovered.give_up == None
  assert written() == [#(2, "first"), #(3, "second")]
  assert store.close(ledger) == Ok(Nil)
}

pub fn stale_protocol_discards_pending_frames_without_replaying_test() -> Nil {
  let #(ledger, record) = recorded()
  let assert Ok(Nil) =
    link.persist(ledger, record, 1, "{\"type\":\"old\"}", 0, None)
  let bound = link.bind(ledger, record)
  let opening =
    driver.State(
      ..driver.detached(
        process.self(),
        link.Link(..bound, pending: fn() { Error("unreadable") }),
        fn(_, _) { "{}" },
        record.kernel,
      ),
      conn: Some(driver.Relay(process.self())),
      out: 1,
    )
  let stale = stepped(opening, greeting(driver.protocol + 1, 0))
  assert connected(stale)
  assert stale.stale == Some(driver.Protocol)
  assert link.pending(ledger, record) == Ok([])
  assert written() == []
  assert store.close(ledger) == Ok(Nil)
}

pub fn frames_numbered_before_a_late_hello_go_past_what_the_kernel_saw_test() -> Nil {
  // An older daemon's record lags: it never counted its replies to
  // replayable calls, so it says 0 frames went out where the kernel saw 3.
  // The attach could not reach the kernel, and a cell queued meanwhile is
  // numbered from the record. When the kernel's hello finally arrives, that
  // cell must reach it once, numbered past 3, or the kernel drops it as a
  // repeat and the cell never runs.
  let _ = written()
  let #(ledger, record) = recorded()
  let state =
    driver.State(
      ..driver.detached(
        process.self(),
        link.bind(ledger, record),
        fn(_, _) { "{}" },
        "k1",
      ),
      conn: option.Some(driver.Relay(process.self())),
      clock: clock_with_private_timers(),
    )
  let cell = process.new_subject()
  let state =
    stepped(
      state,
      driver.FromCaller(driver.Execute(
        cell,
        "cell-1",
        "{\"type\":\"execute\",\"id\":\"cell-1\",\"code\":\"pass\"}",
        1000,
        None,
      )),
    )
  let hello = greeting(driver.protocol, 3)
  let bound = state.link
  let broken =
    driver.State(
      ..state,
      link: link.Link(..bound, renumber: fn(_, _) { Error("disk full") }),
    )
  let failed = stepped(broken, hello)
  assert !connected(failed)
  assert written() == []
  let reopened =
    driver.State(..failed, conn: state.conn, link: bound, reattach: None)
  let state = stepped(reopened, hello)
  assert connected(state)
  let executes = list.filter(written(), fn(frame) { frame.1 == "execute" })
  assert executes == [#(4, "execute")]
  let assert Ok([#(4, _)]) = link.pending(ledger, record)
  assert state.out == 4
  let assert option.Some(restarted) = link.find(ledger, "s")
  assert restarted.out_seq == 4
  assert store.close(ledger) == Ok(Nil)
}

pub fn a_replayable_reply_before_the_hello_waits_for_it_test() -> Nil {
  // The connection dropped while the call ran, and the new one has not been
  // greeted. The kernel already has the call acknowledged and waits for the
  // reply with no deadline, so the reply is saved for the hello to send.
  let _ = written()
  let #(ledger, record) = recorded()
  let state =
    driver.State(
      ..driver.detached(
        process.self(),
        link.bind(ledger, record),
        fn(_, _) { "{\"ok\":true,\"value\":null}" },
        "k1",
      ),
      conn: option.Some(driver.Relay(process.self())),
    )
  let assert Ok(body) =
    json.parse(
      "{\"type\":\"call\",\"id\":\"c1\",\"method\":\"cells.started\",\"args\":{\"id\":\"cell-1\"}}",
      decode.dynamic,
    )
  let handled = driver.handle_frame(kernel_frame.read(body), state)
  let assert Ok(driver.HostReply("c1", answer)) =
    process.receive(driver.ticks(process.self()), 2000)
  let replied = driver.host_reply("c1", answer, handled)
  let assert Ok([#(1, _)]) = link.pending(ledger, record)
  let hello =
    json.object([
      #(
        "hello",
        json.object([
          #("protocol", json.int(driver.protocol)),
          #("ack", json.int(0)),
        ]),
      ),
    ])
    |> json.to_string
    |> bit_array.from_string
  let _ = stepped(replied, driver.FromKernel(native.Data(hello)))
  assert list.filter(written(), fn(frame) { frame.1 == "reply" })
    == [#(1, "reply")]
  assert store.close(ledger) == Ok(Nil)
}

/// The kernel must be able to replay a call if the daemon dies after the
/// effect but before its worker's answer reaches the driver.
pub fn ack_waits_for_the_host_reply_test() -> Nil {
  list.each(["cells.started", "mcp.ping"], fn(method) {
    let _ = written()
    let state =
      driver.State(
        ..driver.detached(
          process.self(),
          failing_link(link.Fresh, Ok(Nil), Ok(Nil)),
          fn(_, _) { "{\"ok\":true}" },
          "k1",
        ),
        conn: Some(driver.Relay(process.self())),
        greeted: True,
        clock: clock_with_private_timers(),
        in_seq: 1,
      )
    let call =
      "{\"seq\":2,\"frame\":{\"type\":\"call\",\"id\":\"c1\",\"method\":\""
      <> method
      <> "\",\"args\":{\"id\":\"cell-1\"}}}"
    let pending =
      stepped(
        state,
        driver.FromKernel(native.Data(bit_array.from_string(call))),
      )
    let assert Ok(driver.HostReply("c1", answer)) =
      process.receive(driver.ticks(process.self()), 2000)
    let flushed = stepped(pending, driver.FromTimer(driver.FlushAck))
    assert flushed.in_seq == 2
    assert next_ack() == 1
    let replied = driver.host_reply("c1", answer, flushed)
    assert next_ack() == 2
    assert replied.acked == 2
  })
}

fn next_ack() -> Int {
  let commands = launch.commands(process.self(), process.self())
  let assert Ok(launch.Command(data)) = process.receive(commands, 0)
  let assert Ok(text) = bit_array.to_string(bytes_tree.to_bit_array(data))
  let assert Ok(ack) =
    json.parse(text, decode.field("ack", decode.int, decode.success))
  ack
}
