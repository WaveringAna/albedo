//// Only the registry dispatcher sees busy ticks, skipped heartbeats and the
//// result of the posting transaction. Exercise a mixed batch on a real store
//// to catch attempts counted as posts, skipped wakes missing from the
//// lateness histogram and occurrence ages counted only on success.

import albedo/generated/sql/records/transfer/transfers_sql
import albedo/observation/metrics_fixture
import albedo/records/storage/mail
import albedo/records/storage/transcript/transcript_text
import albedo/records/transfer/moves
import albedo/records/transfer/transfers
import albedo/runtime
import albedo/session/registry
import albedo/support/fresh_vm
import albedo/support/turn_harness as h
import albedo/telemetry/metric
import albedo_clock
import albedo_process
import albedo_property
import albedo_property/poll
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/oauth_flows
import albedo_sdk/store
import gleam/erlang/process
import gleam/option.{None, Some}

pub fn counts_only_committed_schedule_posts_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  // Starting the registry installs daemon-wide agent and mail callbacks that
  // outlive its actor. They must not refer to this runtime in later tests.
  fresh_vm.run("'albedo@session@agents@schedule_metrics_test':isolated()", [])
}

pub fn isolated() -> Nil {
  use samples <- metrics_fixture.record()
  let entered = process.new_subject()
  let schedules =
    extension.Extension(
      "scheduled",
      "scheduled",
      [],
      [
        extension.SchedulePlugin(fn(_, _) { Error("due query failed") }),
        extension.SchedulePlugin(fn(_, cutoff) {
          let reply = process.new_subject()
          process.send(entered, #(process.self(), reply, cutoff))
          let assert Ok(jobs) = process.receive(reply, 20_000)
          Ok(jobs)
        }),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let reached = process.new_subject()
  let harness =
    h.start(
      [
        h.Reply([], h.Waits(reached, h.text_turn("finished"))),
        h.text("done"),
      ],
      [schedules],
    )
  use <- albedo_protect.finally(after: fn() { h.stop(harness) })
  let ledger = runtime.ledger(harness.host)
  let assert Ok(Nil) = transfers.initialise(ledger)
  let assert Ok(Nil) = moves.initialise(ledger)
  let assert Ok(Nil) = transcript_text.install(ledger)
  // The source delivered occurrence #8 after exporting this session.
  let assert Ok([_]) =
    store.writing(ledger, transfers_sql.record_occurrences(
      db: _,
      kind: "schedule",
      origin: "8",
      key: "1",
      transfer: "source",
      detail: None,
    ))
  let assert Ok(oauth) = oauth_flows.start()
  let config =
    registry.Config(
      home: harness.home,
      token: "",
      idle_ms: 600_000,
      unload_ms: 600_000,
      budget_kb: Some(256 * 1024),
      state_expiry_seconds: 0,
      image_retention_seconds: 0,
      tick_ms: 600_000,
      oauth:,
      halt: fn() { Nil },
    )
  let assert Ok(actor) =
    registry.start(
      config,
      harness.host,
      process.new_name("schedule_metrics_test"),
    )
  use <- albedo_protect.finally(after: fn() {
    albedo_process.unlink_and_kill(actor.pid)
  })
  let _ = h.say(harness, "start")
  let assert Ok(release) = process.receive(reached, 20_000)

  // Startup can still be dispatching the inbox. Drive ticks until a worker
  // enters the due callback; the ordered registry call drains each tick.
  let tick = fn(due_us) {
    process.send(actor.data, registry.ScheduleTick(due_us))
    let assert Ok(_) = registry.existing(actor.data, harness.id)
    Nil
  }
  let assert Ok(#(worker, reply, cutoff)) =
    poll.until(20_000, 10, fn() {
      tick(None)
      process.receive(entered, 10)
    })
  let monitor = process.monitor(worker)
  // Unstamped wakes have no deadline. Both a late and an early wake
  // contribute while busy, the latter with zero lateness.
  assert metrics_fixture.samples(samples, metric.ScheduleTickLateness) == 0
  let before = metrics_fixture.value(samples, metric.ScheduleTickSkipped)
  let now = albedo_clock.monotonic_us()
  tick(Some(now - 1_000_000))
  tick(Some(now + 60_000_000))
  let skipped =
    metrics_fixture.value(samples, metric.ScheduleTickSkipped) - before
  let incomplete = metrics_fixture.samples(samples, metric.ScheduleDispatch)

  let due = fn(id, session, kind, next_at, outcome) {
    extension.Due(id, session, kind, "job", next_at, fn(_, _) { outcome })
  }
  process.send(reply, [
    due(1, harness.id, "heartbeat", cutoff - 59, Ok(True)),
    due(2, harness.id, "heartbeat", cutoff - 60, Error("advance failed")),
    due(3, "missing", "once", cutoff - 3599, Ok(True)),
    due(4, harness.id, "once", cutoff - 120, Ok(False)),
    due(5, harness.id, "once", cutoff - 3600, Error("rolled back")),
    due(6, harness.id, "heartbeat", cutoff - 7200, Ok(False)),
    due(7, harness.id, "once", cutoff - 5000, Ok(True)),
    due(8, harness.id, "once", 1, Ok(True)),
  ])
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(20_000)
  let queued = mail.queued(ledger, harness.id)
  process.send(release, Nil)
  h.idle(harness, 20_000)

  let assert Ok([_]) = queued
  assert skipped == 2
  assert metrics_fixture.samples(samples, metric.ScheduleTickLateness) == 2
  assert metrics_fixture.value(samples, metric.ScheduleAgeUnderMinute) == 1
  assert metrics_fixture.value(samples, metric.ScheduleAgeUnderHour) == 3
  assert metrics_fixture.value(samples, metric.ScheduleAgeHourPlus) == 4
  assert incomplete == 0
  assert metrics_fixture.samples(samples, metric.ScheduleDispatch) == 1
  assert metrics_fixture.value(samples, metric.ScheduleQueryFailed) == 1
  assert metrics_fixture.value(samples, metric.ScheduleHeartbeatSkipped) == 1
  assert metrics_fixture.value(samples, metric.ScheduleAdvanceFailed) == 1
  assert metrics_fixture.value(samples, metric.ScheduleLookupFailed) == 1
  assert metrics_fixture.value(samples, metric.ScheduleStale) == 2
  assert metrics_fixture.value(samples, metric.SchedulePostFailed) == 1
  assert metrics_fixture.value(samples, metric.ScheduleTransferred) == 1
  assert metrics_fixture.value(samples, metric.SchedulePosted) == 1
}
