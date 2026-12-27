//// The quota poller's schedule under generated histories of ticks, account
//// discoveries, finished and crashed polls, and the poller switched off and
//// on (quota.md "Polling"). The defects: two polls of one account at once,
//// a second discovery while one runs, an account polled before it is due or
//// never polled once due, a removed account polled again after its last poll
//// finished, a backoff other than the documented one, and a sleep outside
//// its bounds. A small model of the documented rules runs beside it.

import albedo/platform/accounts/quota_schedule.{
  type Effect, Enumerate, Poll, Settings,
}
import albedo_property
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import gleam/string
import qcheck.{type Generator}

const settings = Settings(10, 2, True)

const off = Settings(10, 2, False)

const keys = ["a", "b", "c", "d"]

type Op {
  /// Time passes, then the poller ticks.
  Tick(advance_ms: Int)
  /// The running discovery answers with these accounts.
  Discovered(keys: List(String))
  /// The running discovery crashes.
  DiscoveryCrashed
  /// The `n`th poll in flight finishes, or crashes.
  Finished(n: Int, failed: Bool, busy: Bool)
  Crashed(n: Int)
  Switch(enabled: Bool)
}

type Model {
  Model(
    now: Int,
    enabled: Bool,
    listed: Set(String),
    /// Each account's next due time and failures, while it is scheduled.
    due: Dict(String, #(Int, Int)),
    /// Polls running, with the time each was attempted.
    flight: Dict(String, Int),
    /// Only listings started in the current enabled period are usable.
    generation: Int,
    discovery_started_in: Option(Int),
    last_enumerated: Int,
  )
}

pub fn the_schedule_polls_each_account_once_at_a_time_and_when_due_test_() -> albedo_property.Timed {
  use <- albedo_property.within(3600)
  use ops <- albedo_property.run(
    300,
    qcheck.generic_list(op(), qcheck.bounded_int(1, 40)),
  )
  replay(ops)
}

pub fn reenabled_account_waits_for_its_poll_then_backs_off_the_next_crash_test() -> Nil {
  replay([
    Tick(0),
    Discovered(["a"]),
    Tick(250),
    Switch(False),
    Tick(250),
    Switch(True),
    // The original poll is still running when discovery lists it again.
    Tick(10_000),
    Discovered(["a"]),
    Tick(250),
    // It finishes overdue. The next poll starts, crashes and backs off 20s.
    Finished(0, False, False),
    Tick(250),
    Crashed(0),
    Tick(19_999),
    Discovered(["a"]),
    Tick(1),
  ])
}

pub fn a_disabled_tick_invalidates_discovery_without_freeing_its_worker_test() -> Nil {
  replay([
    Tick(0),
    Switch(False),
    Tick(250),
    Switch(True),
    // Overdue, but the original discovery still owns the slot.
    Tick(10_000),
    Discovered(["a"]),
    // Rediscover without polling the stale target.
    Tick(250),
    Discovered(["b"]),
    Tick(250),
    // A reply can also be the first event to observe disablement.
    Tick(10_000),
    Switch(False),
    Discovered(["c"]),
    Switch(True),
    Tick(250),
  ])
}

fn replay(ops: List(Op)) -> Nil {
  let start = #(
    quota_schedule.new(),
    Model(1_000_000, True, set.new(), dict.new(), dict.new(), 0, None, 0),
  )
  let _ =
    list.fold(ops, start, fn(state, op) {
      let #(schedule, model) = state
      step(schedule, model, op)
    })
  Nil
}

fn step(
  schedule: quota_schedule.Schedule,
  model: Model,
  op: Op,
) -> #(quota_schedule.Schedule, Model) {
  let config = case model.enabled {
    True -> settings
    False -> off
  }
  case op {
    Tick(advance) -> tick_step(schedule, model, config, advance)
    Discovered(found) -> discovered_step(schedule, model, config, found)
    DiscoveryCrashed -> discovery_crashed_step(schedule, model)
    Finished(n, failed, busy) ->
      finish(schedule, model, config, n, failed, busy)
    Crashed(n) -> finish(schedule, model, config, n, True, False)
    Switch(enabled) -> #(schedule, Model(..model, enabled:))
  }
}

fn tick_step(
  schedule: quota_schedule.Schedule,
  model: Model,
  config: quota_schedule.Settings,
  advance: Int,
) -> #(quota_schedule.Schedule, Model) {
  let now = model.now + advance
  let model = Model(..model, now:)
  let #(schedule, effects) = quota_schedule.tick(schedule, config, now)
  let model = check_tick(model, effects)
  let delay = quota_schedule.delay(schedule, config, now)
  assert delay >= 250 && delay <= config.poll_seconds * 1000
  #(schedule, model)
}

fn discovered_step(
  schedule: quota_schedule.Schedule,
  model: Model,
  config: quota_schedule.Settings,
  found: List(String),
) -> #(quota_schedule.Schedule, Model) {
  case model.discovery_started_in {
    None -> #(schedule, model)
    Some(started) -> {
      let found = list.unique(found)
      let #(schedule, accepted) =
        quota_schedule.discovery_returned(schedule, config, found, model.now)
      let current = model.enabled && started == model.generation
      assert accepted == current as "discovery must not restore stale targets"
      use <- bool.lazy_guard(!current, fn() {
        #(
          schedule,
          Model(
            ..model,
            due: dict.new(),
            listed: set.new(),
            discovery_started_in: None,
          ),
        )
      })
      let listed = set.from_list(found)
      // A new account is due at once; one gone and idle leaves the schedule.
      let due =
        list.fold(
          found,
          dict.filter(model.due, fn(key, _) {
            set.contains(listed, key) || dict.has_key(model.flight, key)
          }),
          fn(due, key) {
            case dict.has_key(due, key) {
              True -> due
              False -> dict.insert(due, key, #(model.now, 0))
            }
          },
        )
      #(schedule, Model(..model, listed:, due:, discovery_started_in: None))
    }
  }
}

fn discovery_crashed_step(
  schedule: quota_schedule.Schedule,
  model: Model,
) -> #(quota_schedule.Schedule, Model) {
  case model.discovery_started_in {
    None -> #(schedule, model)
    Some(_) -> #(
      quota_schedule.enumeration_ended(schedule),
      Model(..model, discovery_started_in: None),
    )
  }
}

/// What a tick must start, against the model, and the model after it.
fn check_tick(model: Model, effects: List(Effect)) -> Model {
  case model.enabled {
    False -> {
      assert effects == [] as "a poller switched off started work"
      Model(
        ..model,
        due: dict.new(),
        listed: set.new(),
        generation: model.generation + 1,
      )
    }
    True -> {
      let discovery =
        model.discovery_started_in == None
        && model.now - model.last_enumerated >= 10_000
      assert list.contains(effects, Enumerate) == discovery
        as "discovery started off its cadence, or twice at once"
      let polled =
        list.filter_map(effects, fn(effect) {
          case effect {
            Poll(key) -> Ok(key)
            Enumerate -> Error(Nil)
          }
        })
      let expected =
        dict.to_list(model.due)
        |> list.filter(fn(entry) {
          entry.1.0 <= model.now && !dict.has_key(model.flight, entry.0)
        })
        |> list.map(fn(entry) { entry.0 })
      assert list.sort(polled, string.compare)
        == list.sort(expected, string.compare)
        as "the accounts polled are not exactly those due and idle"
      let model = case discovery {
        True ->
          Model(
            ..model,
            discovery_started_in: Some(model.generation),
            last_enumerated: model.now,
          )
        False -> model
      }
      Model(
        ..model,
        flight: list.fold(polled, model.flight, fn(flight, key) {
          dict.insert(flight, key, model.now)
        }),
      )
    }
  }
}

fn finish(
  schedule: quota_schedule.Schedule,
  model: Model,
  config: quota_schedule.Settings,
  n: Int,
  failed: Bool,
  busy: Bool,
) -> #(quota_schedule.Schedule, Model) {
  let flying =
    dict.to_list(model.flight)
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  case list.drop(flying, n % int.max(1, list.length(flying))) {
    [] -> #(schedule, model)
    [#(key, attempted_at), ..] -> {
      let schedule =
        quota_schedule.polled(schedule, key, failed, busy, attempted_at, config)
      let flight = dict.delete(model.flight, key)
      let due = case set.contains(model.listed, key), dict.get(model.due, key) {
        True, Ok(#(_, failures)) -> {
          let failures = case failed {
            True -> failures + 1
            False -> 0
          }
          dict.insert(model.due, key, #(
            attempted_at + backoff(failures, busy) * 1000,
            failures,
          ))
        }
        _, _ -> dict.delete(model.due, key)
      }
      #(schedule, Model(..model, flight:, due:))
    }
  }
}

/// quota.md's cadence for `Settings(10, 2, _)`: the busy cadence while a
/// limit is close, the ordinary one otherwise, and after failures a wait
/// that doubles six times at most, never past an hour.
fn backoff(failures: Int, busy: Bool) -> Int {
  case failures, busy {
    0, True -> 2
    0, False -> 10
    _, _ -> int.min(3600, 10 * pow2(int.min(failures, 6)))
  }
}

fn pow2(n: Int) -> Int {
  case n {
    0 -> 1
    _ -> 2 * pow2(n - 1)
  }
}

fn op() -> Generator(Op) {
  qcheck.from_weighted_generators(#(5, qcheck.map(advance(), Tick)), [
    #(
      2,
      qcheck.map(
        qcheck.generic_list(key(), qcheck.bounded_int(0, 4)),
        Discovered,
      ),
    ),
    #(1, qcheck.return(DiscoveryCrashed)),
    #(
      3,
      qcheck.map3(
        qcheck.small_non_negative_int(),
        qcheck.bool(),
        qcheck.bool(),
        Finished,
      ),
    ),
    #(1, qcheck.map(qcheck.small_non_negative_int(), Crashed)),
    #(1, qcheck.map(qcheck.bool(), Switch)),
  ])
}

/// Steps around the cadences, so accounts fall due, stay early, and wait
/// through backoff.
fn advance() -> Generator(Int) {
  qcheck.from_generators(qcheck.return(0), [
    qcheck.return(1999),
    qcheck.return(2000),
    qcheck.return(10_000),
    qcheck.bounded_int(1, 50_000),
  ])
}

fn key() -> Generator(String) {
  let assert [first, ..rest] = keys
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}
