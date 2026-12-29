//// Only a real poller sees the competing poll replies and monitor exits.
//// Replay discovery and expiry against the same projection with an injected
//// clock: a stale or removed reading must not become live again by accident.

import albedo/observation/metrics_fixture
import albedo/platform/accounts/quota
import albedo/platform/accounts/quota_metrics as readings
import albedo/platform/accounts/quota_schedule as schedule
import albedo/runtime/ownership_support
import albedo/runtime/services/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_property
import albedo_property/poll
import albedo_protect
import albedo_sdk/key_environment
import albedo_sdk/store
import albedo_sdk/usage_feed.{Limit, Report}
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import qcheck

fn fixture(run: fn(metrics.Registry, String, store.Store) -> Nil) -> Nil {
  use registry <- metrics_fixture.record()
  let home = scratch.directory("quota-metrics-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  use <- albedo_protect.finally(after: fn() {
    assert store.close(db) == Ok(Nil)
  })
  let assert Ok(_) = quota.initialise(db)
  run(registry, home, db)
}

fn with_poller(
  home: String,
  db: store.Store,
  fetch: quota.Fetch,
  sources: List(#(String, usage_feed.Source)),
  run: fn(process.Subject(quota.Message)) -> Nil,
) -> Nil {
  let assert Ok(started) =
    quota.start(home, db, fetch, sources, key_environment.empty())
  use <- albedo_protect.finally(after: fn() {
    process.unlink(started.pid)
    process.kill(started.pid)
    ownership_support.await_down(started.pid)
  })
  run(started.data)
}

pub fn every_worker_settles_once_but_only_success_supplies_headroom_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use registry, home, db <- fixture()
  // A broken profile listing must not suppress the sign-in accounts.
  let _ = scratch.write(home, "config.json", "{")
  let sources =
    list.map(["ok", "provider", "driver", "crash"], fn(name) {
      #(
        name,
        usage_feed.accounts_source(name, fn(_) { [#("test", json.null())] }),
      )
    })
  let fetch = fn(name, _, now) {
    let reset = Some(now + 900_000)
    let limits = [
      Limit("a", "", Some(100.0), None, None, reset, None, "", None),
      Limit("b", "", Some(0.0), None, None, reset, None, "", None),
    ]
    case name {
      "ok" -> Ok(Report(None, None, None, limits, None))
      "provider" -> Ok(Report(None, None, None, limits, Some("unavailable")))
      "crash" -> {
        process.kill(process.self())
        Error("unreachable")
      }
      _ -> Error("driver")
    }
  }
  use poller <- with_poller(home, db, fetch, sources)
  let gauge = metrics_fixture.gauge(registry, _)
  let count = metrics_fixture.value(registry, _)
  assert poll.eventually(10_000, 10, fn() {
    gauge(metric.QuotaDiscoveryState) == 3
  })
  assert gauge(metric.QuotaSnapshotTimestamp) > 0
  process.send(poller, quota.Tick)
  assert poll.eventually(10_000, 10, fn() {
    metrics_fixture.samples(registry, metric.QuotaPoll) == 4
    && count(metric.QuotaPollSuccess) == 1
    && count(metric.QuotaPollDriverError) == 1
    && count(metric.QuotaPollReportError) == 1
    && count(metric.QuotaPollCrash) == 1
    && gauge(metric.QuotaAccountsExhausted) == 1
    && gauge(metric.QuotaAccountsUnknown) == 3
  })
  assert count(metric.QuotaResetSoon) == 1
  assert count(metric.QuotaDiscoveryPartial) == 1
  assert count(metric.QuotaDiscoveryReturned) == 0
  assert count(metric.QuotaDiscoveryCrashed) == 0
  assert gauge(metric.QuotaDiscoveryState) == 3
  Nil
}

pub fn unsupported_profiles_are_not_failed_discoveries_but_a_dead_worker_is_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use registry, home, db <- fixture()
  let _ =
    scratch.write(
      home,
      "config.json",
      "{\"providers\":{\"unused\":{\"extension\":\"other\",\"model\":\"m\",\"protocol\":\"responses\"},\"unsupported\":{\"extension\":\"fake\",\"model\":\"m\",\"protocol\":\"responses\"}}}",
    )
  let gauge = metrics_fixture.gauge(registry, _)
  let count = metrics_fixture.value(registry, _)
  let discover = fn(source) {
    let fetch = fn(_, _, _) { Error("no accounts") }
    use _ <- with_poller(home, db, fetch, [#("fake", source)])
    assert poll.eventually(10_000, 10, fn() {
      gauge(metric.QuotaDiscoveryState) != 0
    })
    Nil
  }
  let called = process.new_subject()
  let source = usage_feed.accounts_source("fake", fn(_) { [] })
  discover(
    usage_feed.Source(..source, profile: fn(_, name, _) {
      process.send(called, name)
      Error(Nil)
    }),
  )
  assert process.receive(called, 10_000) == Ok("unsupported")
  assert gauge(metric.QuotaDiscoveryState) == 2
  assert gauge(metric.QuotaSnapshotTimestamp) > 0
  discover(
    usage_feed.Source(..source, accounts: fn(_, _) {
      process.kill(process.self())
      []
    }),
  )
  assert gauge(metric.QuotaDiscoveryState) == 4
  assert gauge(metric.QuotaSnapshotTimestamp) == 0
  assert count(metric.QuotaDiscoveryReturned) == 1
  assert count(metric.QuotaDiscoveryPartial) == 0
  assert count(metric.QuotaDiscoveryCrashed) == 1
  Nil
}

const now = 1_000_000

const settings = schedule.Settings(600, 120, True)

pub fn late_install_and_reenable_do_not_imply_a_discovery_test() -> Nil {
  let #(started, _) = schedule.tick(schedule.new(), settings, now)
  let listed = schedule.enumerated(started, ["a"], now)
  let snapshot =
    readings.refresh(
      readings.new(),
      listed,
      settings,
      readings.Discovered(False),
      now,
    )
  use registry <- metrics_fixture.record()
  let gauge = metrics_fixture.gauge(registry, _)
  let count = metrics_fixture.value(registry, _)
  let snapshot =
    readings.refresh(snapshot, listed, settings, readings.Tick, now + 1000)
  assert gauge(metric.QuotaDiscoveryState) == 0
  assert gauge(metric.QuotaSnapshotTimestamp) == 0
  assert count(metric.QuotaDiscoveryReturned) == 0
  let disabled = schedule.Settings(..settings, enabled: False)
  let snapshot =
    readings.finished(
      snapshot,
      readings.Attempt("a", now, None),
      readings.DriverError,
      listed,
      disabled,
      now + 1500,
    )
  assert gauge(metric.QuotaDiscoveryState) == 1
  assert count(metric.QuotaPollDriverError) == 0
  // An in-flight discovery counts, but cannot republish the disabled snapshot.
  let snapshot =
    readings.refresh(
      snapshot,
      listed,
      disabled,
      readings.Discovered(True),
      now + 2000,
    )
  assert count(metric.QuotaDiscoveryPartial) == 1
  assert gauge(metric.QuotaDiscoveryState) == 1
  assert gauge(metric.QuotaSnapshotTimestamp) == 0
  let _ =
    readings.refresh(snapshot, listed, settings, readings.Tick, now + 3000)
  assert gauge(metric.QuotaDiscoveryState) == 0
  assert count(metric.QuotaDiscoveryPartial) == 1
  Nil
}

pub fn discovery_and_expiry_partition_only_current_accounts_test() -> Nil {
  use registry <- metrics_fixture.record()
  let gauge = metrics_fixture.gauge(registry, _)
  let partition = fn() {
    list.map(
      [
        metric.QuotaAccountsAvailable,
        metric.QuotaAccountsNear,
        metric.QuotaAccountsExhausted,
        metric.QuotaAccountsUnknown,
        metric.QuotaAccountsStale,
      ],
      gauge,
    )
  }
  use #(low, near, spent) <- albedo_property.run(
    80,
    qcheck.tuple3(
      qcheck.bounded_int(0, 79),
      qcheck.bounded_int(80, 99),
      qcheck.bounded_int(100, 120),
    ),
  )
  let initial = schedule.enumerated(schedule.new(), ["a", "b", "c", "d"], now)
  let snapshot =
    readings.refresh(
      readings.new(),
      initial,
      settings,
      readings.Discovered(False),
      now,
    )
  let finish = fn(snapshot, key, outcome) {
    let next = schedule.polled(initial, key, False, False, now, settings)
    readings.finished(
      snapshot,
      readings.Attempt(key, now, metrics.timer()),
      outcome,
      next,
      settings,
      now,
    )
  }
  let limit = fn(value, reset) {
    Limit("", "", Some(int.to_float(value)), None, None, reset, None, "", None)
  }
  let reported = fn(limits) {
    readings.report(Report(None, None, None, limits, None), now)
  }
  let full = reported([limit(spent, Some(now + 60_000)), limit(low, None)])
  let snapshot =
    snapshot
    |> finish("a", reported([limit(low, None)]))
    |> finish("b", reported([limit(low, None), limit(near, None)]))
    |> finish("c", full)
    |> finish("d", reported([]))
  assert partition() == [1, 1, 1, 1, 0]
  let snapshot =
    readings.refresh(snapshot, initial, settings, readings.Tick, now + 60_000)
  assert partition() == [1, 1, 0, 1, 1]
  let snapshot = finish(snapshot, "b", readings.Crash)
  assert partition() == [1, 0, 0, 2, 1]
  let remaining = schedule.enumerated(initial, ["a", "d"], now + 70_000)
  let snapshot =
    readings.refresh(
      snapshot,
      remaining,
      settings,
      readings.Discovered(True),
      now + 70_000,
    )
  let snapshot = finish(snapshot, "c", full)
  assert partition() == [1, 0, 0, 1, 0]
  let snapshot =
    readings.refresh(
      snapshot,
      remaining,
      settings,
      readings.DiscoveryFailed,
      now + 80_000,
    )
  assert partition() == [0, 0, 0, 1, 1]
  assert gauge(metric.QuotaSnapshotTimestamp) == 1070
  let _ =
    readings.refresh(
      snapshot,
      remaining,
      schedule.Settings(..settings, enabled: False),
      readings.Tick,
      now + 90_000,
    )
  assert partition() == [0, 0, 0, 0, 0]
  assert gauge(metric.QuotaSnapshotTimestamp) == 0
  Nil
}
