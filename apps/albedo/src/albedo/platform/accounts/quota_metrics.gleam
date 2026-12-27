//// The quota actor owns one compact observation per currently listed key.
//// Scrapes read only aggregate metrics, never keys or reports. Failures invalidate
//// prior readings; age and reset expiry do not imply any particular new balance.

import albedo/platform/accounts/quota_schedule.{type Schedule, type Settings}
import albedo/telemetry/metric.{type Gauge}
import albedo/telemetry/metrics
import albedo_sdk/usage_feed.{type Report}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Attempt {
  Attempt(key: String, dispatched_at: Int, started: Option(Int))
}

pub type Outcome {
  Reported(worst: Option(Float), reset: Option(Int), soon: Bool)
  ReportError
  DriverError
  Crash
}

/// The worker sends no account details, error text or limit names to the actor.
pub fn report(report: Report, now: Int) -> Outcome {
  use <- bool.guard(report.error != None, ReportError)
  use <- bool.guard(!metrics.enabled(), Reported(None, None, False))
  let #(worst, reset, soon) =
    list.fold(report.limits, #(None, None, False), fn(acc, limit) {
      let #(worst, reset, soon) = acc
      let soon = soon || resets_soon(limit.resets_at, now)
      case limit.used_percent, worst {
        None, _ -> #(worst, reset, soon)
        Some(used), _ if used <. 0.0 -> #(worst, reset, soon)
        Some(used), Some(high) if used <. high -> #(worst, reset, soon)
        Some(used), Some(high) if used == high -> #(
          worst,
          latest_reset(reset, limit.resets_at),
          soon,
        )
        _, _ -> #(limit.used_percent, limit.resets_at, soon)
      }
    })
  Reported(worst, reset, soon)
}

fn resets_soon(reset: Option(Int), now: Int) -> Bool {
  case reset {
    Some(at) -> at > now && at - now <= 15 * 60 * 1000
    None -> False
  }
}

// Keep the latest reset when equally depleted limits overlap.
fn latest_reset(a: Option(Int), b: Option(Int)) -> Option(Int) {
  case a, b {
    Some(first), Some(second) -> Some(int.max(first, second))
    Some(_), None -> a
    None, _ -> b
  }
}

pub opaque type Snapshot {
  Snapshot(
    accounts: Dict(String, Entry),
    totals: Dict(Gauge, Int),
    sweep_at: Int,
  )
}

type Entry {
  Entry(listed_at: Int, band: Gauge, expires_at: Option(Int))
}

fn empty(sweep_at: Int) -> Snapshot {
  Snapshot(dict.new(), dict.new(), sweep_at)
}

/// A supervised restart must not leave the previous poller's gauges behind.
pub fn new() -> Snapshot {
  clear(0)
}

fn clear(state: Int) -> Snapshot {
  metrics.set(metric.QuotaSnapshotTimestamp, 0)
  metrics.set(metric.QuotaDiscoveryState, state)
  publish(empty(0))
}

fn total(totals: Dict(Gauge, Int), band: Gauge) -> Int {
  dict.get(totals, band) |> result.unwrap(0)
}

fn publish(snapshot: Snapshot) -> Snapshot {
  list.each(
    [
      metric.QuotaAccountsAvailable,
      metric.QuotaAccountsNear,
      metric.QuotaAccountsExhausted,
      metric.QuotaAccountsUnknown,
      metric.QuotaAccountsStale,
    ],
    fn(band) { metrics.set(band, total(snapshot.totals, band)) },
  )
  snapshot
}

fn replace(snapshot: Snapshot, key: String, entry: Entry) -> Snapshot {
  let totals = case dict.get(snapshot.accounts, key) {
    Ok(old) ->
      dict.insert(
        snapshot.totals,
        old.band,
        total(snapshot.totals, old.band) - 1,
      )
    Error(_) -> snapshot.totals
  }
  Snapshot(
    ..snapshot,
    accounts: dict.insert(snapshot.accounts, key, entry),
    totals: dict.insert(totals, entry.band, total(totals, entry.band) + 1),
  )
}

pub type Update {
  Tick
  Discovered(partial: Bool)
  DiscoveryFailed
}

/// Count actual replies and monitored deaths even when polling was disabled
/// in flight. A tick cannot establish that an earlier discovery succeeded.
fn count_discovery(update: Update) -> Nil {
  case update {
    Tick -> Nil
    Discovered(False) -> metrics.count(metric.QuotaDiscoveryReturned)
    Discovered(True) -> metrics.count(metric.QuotaDiscoveryPartial)
    DiscoveryFailed -> metrics.count(metric.QuotaDiscoveryCrashed)
  }
}

fn publish_discovery(update: Update, now: Int) -> Nil {
  case update {
    Tick -> Nil
    DiscoveryFailed -> metrics.set(metric.QuotaDiscoveryState, 4)
    Discovered(partial) -> {
      // The timestamp still dates the last list, including a partial one.
      metrics.set(metric.QuotaSnapshotTimestamp, now / 1000)
      metrics.set(metric.QuotaDiscoveryState, case partial {
        False -> 2
        True -> 3
      })
    }
  }
}

/// Discovery is the only membership boundary. Reuse existing ticks for expiry,
/// sweeping at most once a minute between discoveries, even with stuck polls.
pub fn refresh(
  snapshot: Snapshot,
  schedule: Schedule,
  settings: Settings,
  update: Update,
  now: Int,
) -> Snapshot {
  use <- bool.guard(!metrics.enabled(), snapshot)
  count_discovery(update)
  // Before the first sweep (including after re-enabling), the schedule may
  // already contain accounts from before the metrics listener was installed.
  case settings.enabled, update, snapshot.sweep_at {
    True, Tick, 0 -> metrics.set(metric.QuotaDiscoveryState, 0)
    _, _, _ -> Nil
  }
  case settings.enabled, update {
    False, _ -> clear(1)
    True, Tick if snapshot.sweep_at > now -> snapshot
    True, Tick if snapshot.sweep_at == 0 && schedule.last_enumerated == 0 ->
      snapshot
    True, _ -> {
      let next =
        dict.fold(schedule.slots, empty(now + 60_000), fn(next, key, slot) {
          use <- bool.guard(!slot.listed, next)
          replace(next, key, refresh_entry(snapshot, key, update, now))
        })
      let next = publish(next)
      publish_discovery(update, now)
      next
    }
  }
}

fn refresh_entry(
  snapshot: Snapshot,
  key: String,
  update: Update,
  now: Int,
) -> Entry {
  case dict.get(snapshot.accounts, key) {
    Error(_) -> Entry(now, metric.QuotaAccountsUnknown, None)
    Ok(Entry(listed_at, _, Some(at)))
      if at <= now || update == DiscoveryFailed
    -> Entry(listed_at, metric.QuotaAccountsStale, None)
    Ok(entry) -> entry
  }
}

/// One outcome per dispatched poll, including a monitored worker that dies
/// before replying. A removed account still counts but cannot rejoin the snapshot.
pub fn finished(
  snapshot: Snapshot,
  attempt: Attempt,
  outcome: Outcome,
  schedule: Schedule,
  settings: Settings,
  now: Int,
) -> Snapshot {
  count_poll(attempt, outcome)
  // The poll may have started before metrics were installed. Its outcome is
  // then unobserved, but the actor's current disabled setting still applies.
  use <- bool.lazy_guard(!settings.enabled, fn() { clear(1) })
  use <- bool.guard(attempt.started == None, snapshot)
  case
    dict.get(snapshot.accounts, attempt.key),
    dict.get(schedule.slots, attempt.key)
  {
    Ok(old), Ok(slot) if slot.listed && old.listed_at <= attempt.dispatched_at -> {
      let entry =
        poll_entry(
          old.listed_at,
          outcome,
          attempt.dispatched_at,
          slot.next_due,
          now,
        )
      replace(snapshot, attempt.key, entry) |> publish
    }
    _, _ -> snapshot
  }
}

fn count_poll(attempt: Attempt, outcome: Outcome) -> Nil {
  use <- bool.guard(attempt.started == None, Nil)
  metrics.elapsed(metric.QuotaPoll, attempt.started)
  case outcome {
    DriverError -> metrics.count(metric.QuotaPollDriverError)
    ReportError -> metrics.count(metric.QuotaPollReportError)
    Crash -> metrics.count(metric.QuotaPollCrash)
    Reported(_, _, soon) -> {
      metrics.count(metric.QuotaPollSuccess)
      case soon {
        True -> metrics.count(metric.QuotaResetSoon)
        False -> Nil
      }
    }
  }
}

fn poll_entry(
  listed_at: Int,
  outcome: Outcome,
  dispatched_at: Int,
  next_due: Int,
  now: Int,
) -> Entry {
  case outcome {
    Reported(Some(used), reset, _) -> {
      // Give an in-flight refresh one more cadence before expiring its
      // predecessor. A provider reset invalidates it sooner.
      let overdue = next_due + { next_due - dispatched_at }
      let at = int.min(overdue, option.unwrap(reset, overdue))
      case at <= now {
        True -> Entry(listed_at, metric.QuotaAccountsStale, None)
        False -> Entry(listed_at, band(used), Some(at))
      }
    }
    _ -> Entry(listed_at, metric.QuotaAccountsUnknown, None)
  }
}

fn band(used: Float) -> Gauge {
  case used {
    used if used >=. 100.0 -> metric.QuotaAccountsExhausted
    used if used >=. 80.0 -> metric.QuotaAccountsNear
    _ -> metric.QuotaAccountsAvailable
  }
}
