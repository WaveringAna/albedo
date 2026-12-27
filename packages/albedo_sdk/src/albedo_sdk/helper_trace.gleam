//// Process-local observation of the first helper_port call in one host route.
//// Only bounded numeric facts cross from the reader to the host observer.

import albedo_clock
import albedo_json/fields
import albedo_process/atomic
import albedo_process/local
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Span {
  Span(before_us: Int, wait_us: Int, outcome: Outcome, work: Option(Work))
}

pub type Outcome {
  Answered
  Refused
  TimedOut
  Unavailable
}

pub type Late {
  LateSuccess
  LateError
  Evicted
}

pub type Work {
  Work(elapsed_us: Int, requests: Int, rate_limits: Int, backoff_us: Int)
}

type Observer =
  fn(Late, Int, Option(Work)) -> Nil

type Route {
  Ready(since: Int, late: Observer)
  Done(Span)
}

fn route() -> local.Key(Nil, Route) {
  local.key("albedo_sdk/helper_trace", Nil)
}

/// Start a host route. `late` runs inline on the reader or caller after a
/// timeout. Capture only a small static key, never request state, and do
/// only bounded nonblocking work. The duration is from helper call start.
pub fn begin(late: fn(Late, Int, Option(Work)) -> Nil) -> Nil {
  local.put(route(), Ready(albedo_clock.monotonic_us(), late))
}

/// Clear the route even if it ended without calling the helper.
pub fn finish() -> Option(Span) {
  case local.take(route()) {
    Some(Done(span)) -> Some(span)
    _ -> None
  }
}

@internal
pub opaque type Wait {
  Wait(started: Int, before_us: Int, late: Observer, facts: atomic.Atomic)
}

@internal
pub fn start() -> Option(Wait) {
  case local.get(route()) {
    Some(Ready(since, late)) -> {
      let started = albedo_clock.monotonic_us()
      Some(Wait(started, started - since, late, atomic.new(6)))
    }
    _ -> None
  }
}

// The caller timing out and the reader settling the request both try to
// change slot 1 from pending. The second arrival reports the late event.
// This also covers a reply read *before* Cancel but not received by the
// caller. Slots 2..6 are written only by the reader, before publication.
const pending = 0

const timed_out_state = -1

const success = 1

const refusal = 2

const abandoned = 3

@internal
pub fn reply(wait: Wait, ok: Bool, frame: Dynamic) -> Nil {
  let state = case ok {
    True -> success
    False -> refusal
  }
  publish(wait, state, option.from_result(work_v1(frame)))
}

@internal
pub fn evict(wait: Wait) -> Nil {
  publish(wait, abandoned, None)
}

fn publish(wait: Wait, state: Int, work: Option(Work)) -> Nil {
  let facts = wait.facts
  atomic.put(facts, 2, albedo_clock.monotonic_us() - wait.started)
  case work {
    None -> atomic.put(facts, 3, -1)
    Some(work) -> {
      atomic.put(facts, 3, work.elapsed_us)
      atomic.put(facts, 4, work.requests)
      atomic.put(facts, 5, work.rate_limits)
      atomic.put(facts, 6, work.backoff_us)
    }
  }
  case atomic.compare_exchange(facts, 1, pending, state) {
    True -> Nil
    False -> report_late(wait, state)
  }
}

@internal
pub fn timed_out(wait: Wait) -> Nil {
  record(wait, TimedOut, None)
  case atomic.compare_exchange(wait.facts, 1, pending, timed_out_state) {
    True -> Nil
    False -> report_late(wait, atomic.get(wait.facts, 1))
  }
}

fn report_late(wait: Wait, state: Int) -> Nil {
  let event = case state {
    n if n == success -> LateSuccess
    n if n == refusal -> LateError
    _ -> Evicted
  }
  let _reported =
    albedo_protect.rescue(fn() {
      wait.late(event, atomic.get(wait.facts, 2), read_work(wait.facts))
    })
  Nil
}

@internal
pub fn received(wait: Wait, delivered: Bool) -> Nil {
  case delivered, atomic.get(wait.facts, 1) {
    True, n if n == success -> record(wait, Answered, read_work(wait.facts))
    True, n if n == refusal -> record(wait, Refused, read_work(wait.facts))
    _, _ -> record(wait, Unavailable, None)
  }
}

fn record(wait: Wait, outcome: Outcome, work: Option(Work)) -> Nil {
  let elapsed = albedo_clock.monotonic_us() - wait.started
  local.put(route(), Done(Span(wait.before_us, elapsed, outcome, work)))
}

fn read_work(facts: atomic.Atomic) -> Option(Work) {
  case atomic.get(facts, 3) {
    -1 -> None
    elapsed ->
      Some(Work(
        elapsed,
        atomic.get(facts, 4),
        atomic.get(facts, 5),
        atomic.get(facts, 6),
      ))
  }
}

fn work_v1(frame: Dynamic) -> Result(Work, Nil) {
  use data <- result.try(fields.object(frame, "work_v1"))
  use <- fields.require(map_size(data) == 4)
  use elapsed <- result.try(count(data, "elapsed_us"))
  use requests <- result.try(count(data, "requests"))
  use limits <- result.try(count(data, "rate_limits"))
  use backoff <- result.try(count(data, "backoff_us"))
  Ok(Work(elapsed, requests, limits, backoff))
}

// fields.object established the map shape. Don't walk unknown fields.
@external(erlang, "erlang", "map_size")
fn map_size(object: Dynamic) -> Int

fn count(data: Dynamic, key: String) -> Result(Int, Nil) {
  use n <- result.try(fields.int(data, key))
  use <- fields.require(n >= 0 && n <= 9_007_199_254_740_991)
  Ok(n)
}
