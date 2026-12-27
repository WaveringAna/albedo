//// The quota poller's schedule, without processes or a clock: which accounts
//// are due, which poll is in flight, when discovery runs next, and how long
//// the poller sleeps. The poller in `quota` runs the effects this answers and
//// reports back what happened, with the time, so every rule here is a pure
//// step a test can replay against a model.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type Settings {
  Settings(poll_seconds: Int, busy_poll_seconds: Int, enabled: Bool)
}

/// One polled account, keyed by `provider <> "/" <> label`.
pub type Slot {
  Slot(
    /// Wall-clock milliseconds for this account's next poll.
    next_due: Int,
    /// Consecutive failed polls, for backoff.
    failures: Int,
    /// A poll of this account is running now.
    polling: Bool,
    /// The latest discovery still lists this account.
    listed: Bool,
  )
}

pub type Discovery {
  Idle
  Enumerating
  /// Still running, but a disabled tick invalidated its listing.
  Discarding
}

pub type Schedule {
  Schedule(
    slots: Dict(String, Slot),
    discovery: Discovery,
    last_enumerated: Int,
  )
}

/// What the poller must start.
pub type Effect {
  /// List the accounts; answer with `discovery_returned`, or `enumeration_ended`.
  Enumerate
  /// Poll this account; answer with `polled`.
  Poll(key: String)
}

pub fn new() -> Schedule {
  Schedule(dict.new(), Idle, 0)
}

/// A tick at `now`: discovery when its cadence is due and none is running,
/// and a poll of every listed account that is due and not polling. Turning
/// polling off forgets listings and backoff, but cannot stop running polls.
pub fn tick(
  schedule: Schedule,
  settings: Settings,
  now: Int,
) -> #(Schedule, List(Effect)) {
  use <- bool.lazy_guard(!settings.enabled, fn() {
    #(disabled(schedule, now), [])
  })
  let #(schedule, discovery) = case
    schedule.discovery,
    now - schedule.last_enumerated >= settings.poll_seconds * 1000
  {
    Idle, True -> #(
      Schedule(..schedule, discovery: Enumerating, last_enumerated: now),
      [Enumerate],
    )
    _, _ -> #(schedule, [])
  }
  let due =
    dict.to_list(schedule.slots)
    |> list.filter(fn(entry) {
      { entry.1 }.next_due <= now && !{ entry.1 }.polling
    })
    |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  let slots =
    list.fold(due, schedule.slots, fn(slots, entry) {
      dict.insert(slots, entry.0, Slot(..entry.1, polling: True))
    })
  #(
    Schedule(..schedule, slots:),
    list.append(discovery, list.map(due, fn(entry) { Poll(entry.0) })),
  )
}

fn disabled(schedule: Schedule, now: Int) -> Schedule {
  // Rediscovery must not start a second poll before the first settles.
  let slots =
    dict.fold(schedule.slots, dict.new(), fn(slots, key, slot) {
      case slot.polling {
        True -> dict.insert(slots, key, Slot(now, 0, True, False))
        False -> slots
      }
    })
  let discovery = case schedule.discovery {
    Idle -> Idle
    Enumerating | Discarding -> Discarding
  }
  Schedule(..schedule, slots:, discovery:)
}

/// Only a discovery that stayed enabled can replace the watched targets.
/// If its reply is the first observation of disablement, forget listings and
/// backoff just as on a disabled tick, retaining only running reservations.
pub fn discovery_returned(
  schedule: Schedule,
  settings: Settings,
  keys: List(String),
  now: Int,
) -> #(Schedule, Bool) {
  case settings.enabled, schedule.discovery {
    False, _ -> #(enumeration_ended(disabled(schedule, now)), False)
    True, Discarding -> #(enumeration_ended(schedule), False)
    True, _ -> #(enumerated(schedule, keys, now), True)
  }
}

/// Apply an accepted listing. A new account is due at once; one that
/// is polling now finishes first even if it is gone, so its reading is kept.
pub fn enumerated(
  schedule: Schedule,
  keys: List(String),
  now: Int,
) -> Schedule {
  let fresh =
    list.fold(keys, dict.new(), fn(slots, key) {
      let slot = case dict.get(schedule.slots, key) {
        Ok(existing) -> Slot(..existing, listed: True)
        Error(_) -> Slot(now, 0, False, True)
      }
      dict.insert(slots, key, slot)
    })
  let slots =
    dict.fold(schedule.slots, fresh, fn(slots, key, slot) {
      case dict.has_key(slots, key), slot.polling {
        False, True -> dict.insert(slots, key, Slot(..slot, listed: False))
        _, _ -> slots
      }
    })
  Schedule(..schedule, slots:, discovery: Idle)
}

/// Discovery ended without a list, as when its process crashed.
pub fn enumeration_ended(schedule: Schedule) -> Schedule {
  Schedule(..schedule, discovery: Idle)
}

/// A poll of `key` attempted at `attempted_at` finished. An account
/// discovery no longer lists is dropped; any other is due again after
/// `wait_seconds`. A crashed poll is a failed one.
pub fn polled(
  schedule: Schedule,
  key: String,
  failed: Bool,
  busy: Bool,
  attempted_at: Int,
  settings: Settings,
) -> Schedule {
  case dict.get(schedule.slots, key) {
    Error(_) -> schedule
    Ok(slot) if !slot.listed ->
      Schedule(..schedule, slots: dict.delete(schedule.slots, key))
    Ok(slot) -> {
      let failures = case failed {
        True -> slot.failures + 1
        False -> 0
      }
      let wait = wait_seconds(settings, failures, busy)
      Schedule(
        ..schedule,
        slots: dict.insert(
          schedule.slots,
          key,
          Slot(
            ..slot,
            failures:,
            polling: False,
            next_due: attempted_at + wait * 1000,
          ),
        ),
      )
    }
  }
}

/// Milliseconds until the next tick: the soonest due account or discovery,
/// at least 250 and at most the ordinary cadence.
pub fn delay(schedule: Schedule, settings: Settings, now: Int) -> Int {
  case settings.enabled {
    False -> settings.poll_seconds * 1000
    True -> {
      let due = [
        schedule.last_enumerated + settings.poll_seconds * 1000,
        ..list.map(dict.values(schedule.slots), fn(slot) { slot.next_due })
      ]
      let soonest = minimum(due) |> option.unwrap(now)
      int.clamp(soonest - now, 250, settings.poll_seconds * 1000)
    }
  }
}

/// Seconds until an account's next poll: the busy cadence while any limit is
/// at or above 80 percent or resets within fifteen minutes, the ordinary
/// cadence otherwise, and after `failures` failed polls in a row a backoff
/// that doubles six times at most and never waits past an hour.
pub fn wait_seconds(settings: Settings, failures: Int, busy: Bool) -> Int {
  case failures, busy {
    0, True -> settings.busy_poll_seconds
    0, False -> settings.poll_seconds
    _, _ ->
      settings.poll_seconds * int.bitwise_shift_left(1, int.min(failures, 6))
      |> int.min(3600)
  }
}

fn minimum(values: List(Int)) -> Option(Int) {
  list.fold(values, None, fn(best, value) {
    case best {
      Some(current) -> Some(int.min(current, value))
      None -> Some(value)
    }
  })
}
