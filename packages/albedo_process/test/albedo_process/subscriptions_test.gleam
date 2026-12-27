//// Owner death and timeout/wake ordering cannot be forced reliably over
//// HTTP. These tests synchronize notifier processes rather than relying on
//// sleeps.

import albedo_clock
import albedo_process/subscriptions
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list

pub fn owner_death_test() -> Nil {
  let registered = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      process.send(
        registered,
        subscriptions.subscribe("artifacts-test", "death"),
      )
      process.sleep_forever()
    })
  let owner_monitor = process.monitor(owner)
  let assert Ok(subscription) = process.receive(registered, 10_000)
    as "the owner never subscribed"
  let notifier = subscriptions.notifier(subscription)
  let notifier_monitor = process.monitor(notifier)
  // is_process_alive delivers our earlier monitor signal before it returns.
  // Killing the owner can then only reach the notifier after the monitor.
  assert process.is_alive(notifier)
  process.kill(owner)
  assert down(owner_monitor) == Ok(process.Killed) as "the owner survived"
  assert down(notifier_monitor) == Ok(process.Normal)
    as "the notifier survived its owner"
  assert !subscriptions.registered(subscription)
}

pub fn multiple_waiters_and_namespace_test() -> Nil {
  let first = subscriptions.subscribe("artifacts-test", "shared")
  let second = subscriptions.subscribe("artifacts-test", "shared")
  let other = subscriptions.subscribe("other-test", "shared")
  use <- albedo_protect.finally(after: fn() {
    list.each([first, second, other], subscriptions.close)
  })
  subscriptions.publish("artifacts-test", "shared")
  list.each([first, second], fn(subscription) {
    assert process.receive(subscriptions.wakes(subscription), 10_000) == Ok(Nil)
      as "a subscriber missed its wake"
    assert !subscriptions.registered(subscription)
  })
  assert subscriptions.registered(other)
  assert process.receive(subscriptions.wakes(other), 0) == Error(Nil)
    as "a wake leaked across namespaces"
}

pub fn timeout_with_queued_wake_test() -> Nil {
  timeout_race(WakeFirst)
}

pub fn timeout_before_late_publish_test() -> Nil {
  timeout_race(CloseFirst)
}

type Order {
  /// A wake is queued at the notifier before the owner's wait times out.
  WakeFirst
  /// Publishers wake the notifier only after the owner sent its close.
  CloseFirst
}

/// The notifier's messages, the atoms `wake` and `close`.
type Signal {
  Wake
  Close
}

/// Resumes the notifier only after close is sent, forcing wait's timeout
/// branch while the notifier has a wake queued, or forcing a late publisher
/// after close.
fn timeout_race(order: Order) -> Nil {
  let subscription = subscriptions.subscribe("artifacts-test", "race")
  let notifier = subscriptions.notifier(subscription)
  let owner = process.self()
  let suspended = process.new_subject()
  let tracer =
    process.spawn_unlinked(fn() {
      suspend_process(notifier)
      process.send(suspended, Nil)
      let close_seen =
        await_trace(
          trace_send(owner, Close, notifier),
          albedo_clock.monotonic_ms() + 10_000,
        )
      case close_seen {
        True -> {
          case order {
            CloseFirst -> {
              subscriptions.publish("artifacts-test", "race")
              // Also force the message from a publisher that took the
              // table row before close but sent afterward.
              send(notifier, Wake)
              Nil
            }
            WakeFirst -> Nil
          }
          resume_process(notifier)
        }
        False -> {
          resume_process(notifier)
          panic as "the owner's close was not seen"
        }
      }
    })
  let tracer_monitor = process.monitor(tracer)
  let assert Ok(Nil) = process.receive(suspended, 10_000)
    as "the notifier was not suspended"
  let _ = trace(owner, True, [Send, Tracer(tracer)])
  use <- albedo_protect.finally(after: fn() {
    let _ = trace(owner, False, [Send])
    let _ = albedo_protect.rescue(fn() { resume_process(notifier) })
    subscriptions.close(subscription)
  })
  case order {
    WakeFirst -> subscriptions.publish("artifacts-test", "race")
    CloseFirst -> Nil
  }
  subscriptions.wait(subscription, 0)
  assert !process.is_alive(notifier)
  assert !subscriptions.registered(subscription)
  assert process.receive(subscriptions.wakes(subscription), 0) == Error(Nil)
    as "a stale wake reached the owner"
  subscriptions.close(subscription)
  assert down(tracer_monitor) == Ok(process.Normal) as "the tracer failed"
}

/// Whether the trace message `expected` arrives before `deadline`, passing
/// over the other traces.
fn await_trace(expected: Dynamic, deadline: Int) -> Bool {
  let next =
    process.new_selector()
    |> process.select_record(atom.create("trace"), 4, fn(message) {
      message == expected
    })
    |> process.selector_receive(int.max(
      0,
      deadline - albedo_clock.monotonic_ms(),
    ))
  case next {
    Ok(True) -> True
    Ok(False) -> await_trace(expected, deadline)
    Error(Nil) -> False
  }
}

/// How the monitored process ended, waiting up to 10 seconds.
fn down(monitor: process.Monitor) -> Result(process.ExitReason, Nil) {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) { down.reason })
  |> process.selector_receive(10_000)
}

/// The trace message for `from` sending `message` to `to`.
fn trace_send(from: Pid, message: Signal, to: Pid) -> Dynamic {
  as_dynamic(#(atom.create("trace"), from, atom.create("send"), message, to))
}

/// `erlang:trace` flags, as OTP spells them.
type TraceFlag {
  Send
  Tracer(Pid)
}

@external(erlang, "erlang", "trace")
fn trace(pid: Pid, enable: Bool, flags: List(TraceFlag)) -> Int

@external(erlang, "erlang", "suspend_process")
fn suspend_process(pid: Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume_process(pid: Pid) -> Bool

@external(erlang, "erlang", "send")
fn send(pid: Pid, message: Signal) -> Signal

@external(erlang, "gleam_stdlib", "identity")
fn as_dynamic(value: a) -> Dynamic
