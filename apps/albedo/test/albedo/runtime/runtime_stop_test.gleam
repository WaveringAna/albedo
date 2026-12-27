//// How a runtime stop ends against its caller's deadline. The daemon's
//// shutdown drain passes its own deadline down, so the storage close must
//// give up first and the runtime must still answer, or the drain halts the
//// VM while the writer is alive. A later stop with an earlier deadline
//// tightens the running shutdown's. The installed extensions stay while the
//// runtime runs and go when it ends, answered or not. Kernel and extension
//// teardown that ends after the deadline still closes the store. All need a
//// runtime or its store writer, which no package test has.

import albedo/runtime
import albedo/runtime/boot
import albedo/runtime/services/core_store
import albedo/runtime/state as runtime_state
import albedo/session/registry
import albedo/session/registry/drain
import albedo/support/store_fixture
import albedo/support/writer_step
import albedo_clock
import albedo_property
import albedo_protect
import albedo_sdk/store
import gleam/erlang/process
import qcheck

/// Storage held by a run that has not finished: the stop's close cannot be
/// confirmed. Whatever the deadline, the runtime gives up on storage first
/// and answers that it stopped, which releases its installed extensions,
/// while the storage is still held.
pub fn a_stop_gives_up_on_storage_before_its_callers_deadline_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let budget = qcheck.from_generators(qcheck.return(700), [qcheck.return(1200)])
  use budget <- albedo_property.run(4, budget)
  let assert Ok(host) = runtime.start(":memory:")
  let gate = hold_writer(runtime.ledger(host))
  let stopped =
    albedo_protect.rescue(fn() {
      runtime.stop_by(host, albedo_clock.monotonic_ms() + budget)
    })
  let answered = albedo_protect.rescue(fn() { runtime.installed(host) })
  process.send(gate, Nil)
  // The close was not confirmed, so the stop fails.
  let assert Error(_) = stopped
  // The runtime answered within the deadline: a stop that timed out would
  // have kept the installed extensions.
  let assert Error(_) = answered
  Nil
}

/// A stop whose caller gave up after the runtime accepted it: the runtime
/// keeps its installed extensions while it is still running, and releases
/// them once it stops, though nobody hears its answer. The runtime is
/// suspended while its shutdown reports, so the caller's wait runs out
/// first.
pub fn an_abandoned_stop_releases_the_extensions_when_the_runtime_ends_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let assert Ok(host) = runtime.start(":memory:")
  let assert Ok(actor) = process.subject_owner(host.subject)
  let gate = hold_writer(runtime.ledger(host))
  let caller = process.new_subject()
  process.spawn(fn() {
    process.send(
      caller,
      albedo_protect.rescue(fn() {
        runtime.stop_by(host, albedo_clock.monotonic_ms() + 1500)
      }),
    )
  })
  // The runtime accepts the stop and its shutdown waits on storage.
  writer_step.await_message(runtime.ledger(host), 10_000)
  let _ = suspend(actor)
  let assert Ok(Error(_)) = process.receive(caller, 10_000)
  assert albedo_protect.rescue(fn() { runtime.installed(host) }) |> is_ok
  let watched = process.monitor(actor)
  let _ = resume(actor)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(watched, fn(down) { down })
    |> process.selector_receive(10_000)
  process.send(gate, Nil)
  let assert Error(_) = albedo_protect.rescue(fn() { runtime.installed(host) })
  Nil
}

/// A stop that joins a running shutdown with an earlier deadline is
/// answered by its own deadline, not the first stop's.
pub fn a_later_stop_tightens_the_shutdown_deadline_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let assert Ok(host) = runtime.start(":memory:")
  let gate = hold_writer(runtime.ledger(host))
  let first = process.new_subject()
  process.spawn(fn() {
    process.send(
      first,
      albedo_protect.rescue(fn() {
        runtime.stop_by(host, albedo_clock.monotonic_ms() + 20_000)
      }),
    )
  })
  writer_step.await_message(runtime.ledger(host), 10_000)
  let stopped =
    albedo_protect.rescue(fn() {
      runtime.stop_by(host, albedo_clock.monotonic_ms() + 1000)
    })
  // Answered: only a runtime that stopped has released its extensions.
  let answered = albedo_protect.rescue(fn() { runtime.installed(host) })
  process.send(gate, Nil)
  let assert Error(_) = stopped
  let assert Error(_) = answered
  let assert Ok(Error(_)) = process.receive(first, 10_000)
  Nil
}

/// The daemon's drain stops the runtime last, through the registry's step,
/// with the drain's own deadline. With storage held, the drain must hear the
/// step fail before that deadline rather than give up on it at the deadline.
pub fn the_drain_hears_the_runtime_stop_end_before_its_deadline_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let budget =
    qcheck.from_generators(qcheck.return(1000), [qcheck.return(1500)])
  use budget <- albedo_property.run(3, budget)
  let assert Ok(host) = runtime.start(":memory:")
  let gate = hold_writer(runtime.ledger(host))
  let began = albedo_clock.monotonic_ms()
  let halted = process.new_subject()
  drain.within(
    budget,
    fn(_line) { process.send(halted, albedo_clock.monotonic_ms()) },
    fn(step, ends) {
      step("stopping the runtime", fn() { registry.stop_runtime(host, ends) })
    },
  )
  process.send(gate, Nil)
  let assert Ok(at) = process.receive(halted, 0)
  assert at < began + budget
}

fn is_ok(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> True
    Error(_) -> False
  }
}

@external(erlang, "erlang", "suspend_process")
fn suspend(pid: process.Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume(pid: process.Pid) -> Bool

/// Queues a run on the store's writer that waits until the returned subject
/// hears from the test.
fn hold_writer(ledger: store.Store) -> process.Subject(Nil) {
  let started = process.new_subject()
  process.spawn(fn() {
    store.queue_alone(ledger, fn(_db) {
      let gate = process.new_subject()
      process.send(started, gate)
      process.receive_forever(gate)
    })
  })
  let assert Ok(gate) = process.receive(started, 10_000)
  gate
}

/// Kernel and extension teardown that outlives the stop deadline: the stop
/// answers by the deadline without closing storage under it, and once the
/// teardown ends, after nobody waits for it, the store still closes. A
/// teardown that ends in time is followed by the close as before.
pub fn a_teardown_past_the_deadline_still_closes_the_store_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use late <- albedo_property.run(4, qcheck.bool())
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let writer = process.monitor(store.owner(ledger))
  let gates = process.new_subject()
  let started = albedo_clock.monotonic_ms()
  let deadline = runtime_state.stop_deadline(started + 300)
  let answer =
    boot.teardown_then_close(ledger, deadline, fn() {
      case late {
        True -> {
          let gate = process.new_subject()
          process.send(gates, gate)
          process.receive_forever(gate)
        }
        False -> Nil
      }
    })
  assert albedo_clock.monotonic_ms() - started < 1000
  case late {
    True -> {
      let assert Error(_) = answer
      // Storage stays open while the teardown may still write to it.
      assert process.receive(process.new_subject(), 200) == Error(Nil)
      assert process.selector_receive(
          process.new_selector()
            |> process.select_specific_monitor(writer, fn(_) { Nil }),
          0,
        )
        == Error(Nil)
      let assert Ok(gate) = process.receive(gates, 0)
      process.send(gate, Nil)
    }
    False -> {
      assert answer == Ok(Nil)
    }
  }
  assert process.selector_receive(
      process.new_selector()
        |> process.select_specific_monitor(writer, fn(down) { down.reason }),
      10_000,
    )
    == Ok(process.Normal)
  assert store.close(ledger) == Ok(Nil)
}
