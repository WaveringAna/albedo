//// A classifier cannot distinguish pre-send refusals from returned transport
//// errors, or catch pressure counted on replacement of an existing follow.
//// Exercise the socket's limits and counters with only the Mist send injected.

import albedo/http/event_delivery
import albedo/observation/metrics_fixture
import albedo/telemetry/metric
import albedo_property
import albedo_protect
import gleam/dict
import gleam/int
import gleam/string
import qcheck

pub fn only_returned_sends_are_timed_and_only_success_counts_bytes_test() -> Nil {
  use registry <- metrics_fixture.record()
  let count = metrics_fixture.value(registry, _)
  let limit = string.repeat("é", 524_288)
  let assert Error(Nil) =
    event_delivery.send(limit <> "!", fn(_) {
      panic as "oversized frame reached the transport"
    })
  let assert Error(_) =
    albedo_protect.rescue(fn() {
      event_delivery.send("{}", fn(_) { panic as "send did not return" })
    })
  assert count(metric.EventSocketOversize) == 1
  assert metrics_fixture.samples(registry, metric.EventSocketSend) == 0

  let assert Error(Nil) = event_delivery.send("{}", fn(_) { Error("closed") })
  assert count(metric.EventSocketSendFailed) == 1
  assert count(metric.EventSocketBytes) == 0
  assert metrics_fixture.samples(registry, metric.EventSocketSend) == 1

  let assert Ok(Nil) =
    event_delivery.send(limit, fn(text) {
      assert text == limit
      Ok(Nil)
    })
  assert count(metric.EventSocketSent) == 1
  assert count(metric.EventSocketBytes) == 1_048_576
  assert metrics_fixture.samples(registry, metric.EventSocketSend) == 2
}

pub fn only_new_keys_count_as_pressure_on_a_full_socket_test() -> Nil {
  use registry <- metrics_fixture.record()
  let full =
    int.range(0, 64, dict.new(), fn(keys, i) {
      dict.insert(keys, int.to_string(i), Nil)
    })
  let refusals = fn() {
    metrics_fixture.value(registry, metric.EventSocketFollowLimit)
  }
  use i <- albedo_property.run(4, qcheck.bounded_int(0, 63))
  let before = refusals()
  let key = int.to_string(i)
  let assert Ok(Nil) = event_delivery.admit(full, key)
  let assert Ok(Nil) = event_delivery.admit(dict.delete(full, key), "new")
  assert refusals() == before
  let assert Error(failure) = event_delivery.admit(full, "new")
  assert failure.code == "follow_limit"
  assert refusals() == before + 1
}
