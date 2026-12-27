//// Poll observable state when the test has no event to wait for. The first
//// probe runs immediately. A deadline bounds the wait between probes, not
//// a blocking probe itself. Give blocking operations their own timeout.

import albedo_clock
import albedo_protect
import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/result

pub type Clock {
  Clock(now_ms: fn() -> Int, advance_ms: fn(Int) -> Nil)
}

/// The caller owns the clock and its callbacks for the duration of `run`.
/// Only `advance_ms` changes the time. Each read replaces the current tick
/// in the caller's mailbox before returning.
pub fn with_manual_clock(start_ms: Int, run: fn(Clock) -> a) -> a {
  let tick = process.new_subject()
  process.send(tick, start_ms)
  use <- albedo_protect.finally(after: fn() { process.receive(tick, 0) })
  let read = fn() {
    let current = process.receive(tick, 0)
    assert result.is_ok(current) as "manual clock used outside its owner"
    result.unwrap(current, start_ms)
  }
  let now = fn() {
    let current = read()
    process.send(tick, current)
    current
  }
  run(Clock(now, fn(ms) { process.send(tick, read() + ms) }))
}

fn realtime() -> Clock {
  // Domain timers may run faster in tests. Polling intervals and deadlines
  // measure elapsed time even when a test scales those timers.
  Clock(albedo_clock.monotonic_ms, fn(ms) {
    albedo_clock.sleep(ms * albedo_clock.scale())
  })
}

pub type Limit {
  Deadline(at_ms: Int)
  Attempts(count: Int)
}

/// Return the first matching observation or the last one at the limit.
/// A slow probe consumes part of a deadline, but only one attempt.
pub fn observe(
  clock: Clock,
  limit: Limit,
  interval_ms: Int,
  probe: fn() -> a,
  check: fn(a) -> Bool,
) -> a {
  let value = probe()
  use <- bool.guard(when: check(value), return: value)
  let interval = int.max(1, interval_ms)
  case limit {
    Deadline(at) -> {
      let left = at - clock.now_ms()
      use <- bool.guard(when: left <= 0, return: value)
      clock.advance_ms(int.min(interval, left))
      observe(clock, limit, interval, probe, check)
    }
    Attempts(left) -> {
      use <- bool.guard(when: left <= 1, return: value)
      clock.advance_ms(interval)
      observe(clock, Attempts(left - 1), interval, probe, check)
    }
  }
}

/// An absolute monotonic deadline shared by several observations.
pub fn deadline(timeout_ms: Int) -> Int {
  albedo_clock.monotonic_ms() + timeout_ms
}

pub fn settle_attempts(
  attempts: Int,
  interval_ms: Int,
  probe: fn() -> a,
  check: fn(a) -> Bool,
) -> a {
  observe(realtime(), Attempts(attempts), interval_ms, probe, check)
}

pub fn settle_by(
  deadline_ms: Int,
  interval_ms: Int,
  probe: fn() -> a,
  check: fn(a) -> Bool,
) -> a {
  observe(realtime(), Deadline(deadline_ms), interval_ms, probe, check)
}

pub fn settle(
  timeout_ms: Int,
  interval_ms: Int,
  probe: fn() -> a,
  check: fn(a) -> Bool,
) -> a {
  settle_by(deadline(timeout_ms), interval_ms, probe, check)
}

pub fn until_deadline(
  deadline_ms: Int,
  interval_ms: Int,
  probe: fn() -> Result(a, Nil),
) -> Result(a, Nil) {
  settle_by(deadline_ms, interval_ms, probe, result.is_ok)
}

pub fn until(
  timeout_ms: Int,
  interval_ms: Int,
  probe: fn() -> Result(a, Nil),
) -> Result(a, Nil) {
  until_deadline(deadline(timeout_ms), interval_ms, probe)
}

pub fn eventually_by(
  deadline_ms: Int,
  interval_ms: Int,
  check: fn() -> Bool,
) -> Bool {
  settle_by(deadline_ms, interval_ms, check, fn(ready) { ready })
}

pub fn eventually(
  timeout_ms: Int,
  interval_ms: Int,
  check: fn() -> Bool,
) -> Bool {
  eventually_by(deadline(timeout_ms), interval_ms, check)
}
