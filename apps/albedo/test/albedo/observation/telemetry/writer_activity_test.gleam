//// A global SDK observer must ignore other stores, yet keep the main writer
//// active through delivery. Only real writers can exercise both interleaving
//// and death without a matching completion signal.

import albedo/observation/metrics_fixture
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo/support/writer_step
import albedo/telemetry/metrics
import albedo_clock
import albedo_protect
import albedo_sdk/store
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/string

pub fn only_the_tracked_writer_ages_until_completion_or_death_test() -> Nil {
  let assert Ok(other) = store_fixture.start(":memory:", core_store.tables())
  use <- albedo_protect.finally(after: fn() {
    assert store.close(other) == Ok(Nil)
  })
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let owner = store.owner(ledger)
  use <- albedo_protect.finally(after: fn() {
    // The test kills the in-memory writer. Close it on earlier failures.
    let _closed = store.close(ledger)
    Nil
  })
  use registry <- metrics_fixture.record_writer(owner)
  held(other, fn() {
    assert age(registry, alive: 1, active: 0) == 0.0
  })

  let before = albedo_clock.monotonic_us()
  held(ledger, fn() {
    let entered = albedo_clock.monotonic_us()
    let first = age(registry, alive: 1, active: 1)
    assert first >=. 0.0
    // Another writer's completion must not clear this group's start.
    store.query(other, fn(_) { Nil })
    drained(other)
    let still_held = albedo_clock.monotonic_us()
    let next = age(registry, alive: 1, active: 1)
    assert next >. first
    assert next >=. int.to_float(still_held - entered) /. 1_000_000.0
    assert next
      <=. int.to_float(albedo_clock.monotonic_us() - before) /. 1_000_000.0
  })
  assert age(registry, alive: 1, active: 0) == 0.0

  let delivering = process.new_subject()
  store.query_then(ledger, fn(_) { Nil }, fn(_) {
    let release = process.new_subject()
    process.send(delivering, release)
    let _ = process.receive(release, 30_000)
    Nil
  })
  let assert Ok(release) = process.receive(delivering, 10_000)
  use <- albedo_protect.finally(after: fn() { process.send(release, Nil) })
  assert age(registry, alive: 1, active: 1) >=. 0.0
  let down = process.monitor(owner)
  process.unlink(owner)
  process.kill(owner)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(down, fn(_) { Nil })
    |> process.selector_receive(10_000)
  assert age(registry, alive: 0, active: 0) == 0.0
}

fn held(ledger: store.Store, run: fn() -> Nil) -> Nil {
  let gate = writer_step.start(ledger)
  use <- albedo_protect.finally(after: fn() {
    let _ = writer_step.release(gate)
    drained(ledger)
  })
  run()
}

// A query reply can arrive before delivery finishes. Registration answers
// only after the group returns, without starting another writer group.
fn drained(ledger: store.Store) -> Nil {
  assert store.stop_before_close(ledger, fn() { Nil }) == Ok(Nil)
}

fn age(
  registry: metrics.Registry,
  alive alive: Int,
  active active: Int,
) -> Float {
  let assert Ok(text) = metrics.collect(registry)
  assert gauge(text, "albedo_store_writer_alive") == int.to_string(alive)
  assert gauge(text, "albedo_store_writer_active") == int.to_string(active)
  case gauge(text, "albedo_store_writer_active_age_seconds") {
    "0" -> 0.0
    value -> {
      let assert Ok(seconds) = float.parse(value)
      seconds
    }
  }
}

fn gauge(text: String, name: String) -> String {
  assert string.contains(text, "# TYPE " <> name <> " gauge\n")
  let assert Ok(#(_, tail)) = string.split_once(text, "\n" <> name <> " ")
  let assert Ok(#(value, _)) = string.split_once(tail, "\n")
  value
}
