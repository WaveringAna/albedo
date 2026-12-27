//// Detect missed and double-counted queue transitions. Only the live bus
//// commits subscriber batches and latches overflow before a reader drains.

import albedo/observation/metrics_fixture
import albedo/platform/bus/bus_queues
import albedo/telemetry/metric
import gleam/erlang/atom
import gleam/erlang/process
import gleam/list

pub fn counts_invalidation_per_batch_and_overflow_per_subscriber_test() -> Nil {
  use registry <- metrics_fixture.record()
  let bus =
    bus_queues.private(
      atom.create("albedo_metrics_subscribers"),
      atom.create("albedo_metrics_queues"),
    )
  let slow =
    bus_queues.subscribe_filtered(bus, process.self(), fn() { Nil }, ["s"])
  let fast =
    bus_queues.subscribe_filtered(bus, process.self(), fn() { Nil }, [])

  bus_queues.publish_invalidate(bus, "first", [])
  assert metrics_fixture.value(registry, metric.BusInvalidated) == 2
  bus_queues.publish_invalidate(bus, "second", [])
  assert bus_queues.drain(slow) == Ok(#(["first", "second"], True))
  assert bus_queues.drain(fast) == Ok(#(["first", "second"], True))

  // Exactly one queue fills. The next invalidation cannot mark it dirty.
  list.repeat("activity", 256)
  |> list.each(bus_queues.publish_activity(bus, "s", _))
  assert metrics_fixture.value(registry, metric.BusOverflow) == 0
  assert metrics_fixture.value(registry, metric.BusInvalidated) == 2
  bus_queues.publish_invalidate(bus, "third", [])
  assert metrics_fixture.value(registry, metric.BusOverflow) == 1
  assert bus_queues.drain(slow) == Error(Nil)
  bus_queues.publish_invalidate(bus, "fourth", [])
  assert bus_queues.drain(slow) == Error(Nil)
  assert bus_queues.drain(fast) == Ok(#(["third", "fourth"], True))
  bus_queues.unsubscribe(slow)
  bus_queues.unsubscribe(fast)
  assert metrics_fixture.value(registry, metric.BusOverflow) == 1
  assert metrics_fixture.value(registry, metric.BusInvalidated) == 3
}
