//// Catch counts inflated by full lanes, partial probes or duplicate cleanup
//// operations. Only the admission owner exercises the real slot and credit
//// transitions; registry tests cannot distinguish a retry from a new reserve.

import albedo/observation/metrics_fixture
import albedo/runtime/admission
import albedo/runtime/ownership_support
import albedo/telemetry/metric
import albedo_property
import albedo_protect
import gleam/erlang/process
import gleam/erlang/reference
import gleam/int

pub fn only_winning_reservations_count_under_pressure_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use registry <- metrics_fixture.record()
  let inbox = process.new_subject()
  let pool = admission.start(inbox, fn(_, message) { message }, fn(_) { Nil })
  use <- albedo_protect.finally(after: fn() {
    process.kill(admission.owner(pool))
    ownership_support.await_down(admission.owner(pool))
  })
  let submit = fn(class) {
    admission.submit(pool, class, "held", fn(_) { Nil }, fn(_) { Nil })
  }
  let hold = fn(class, total) {
    int.range(0, total, Nil, fn(_, _) {
      let assert Ok(_) = submit(class)
      Nil
    })
  }
  hold(admission.Control, 64)
  let assert Error(admission.Overloaded) = submit(admission.Control)
  hold(admission.Preparation, 1)
  hold(admission.Observation, 2)
  hold(admission.Lifecycle, 3)

  admission.required(pool, "absent", admission.Reset, fn() { Nil })
  admission.required(pool, "held", admission.Reset, fn() { Nil })
  admission.required(pool, "held", admission.Reset, fn() { Nil })
  admission.required(pool, "held", admission.Forget, fn() { Nil })
  assert metrics_fixture.value(registry, metric.AdmissionControlReserved) == 64
  assert metrics_fixture.value(registry, metric.AdmissionPreparationReserved)
    == 1
  assert metrics_fixture.value(registry, metric.AdmissionObservationReserved)
    == 2
  assert metrics_fixture.value(registry, metric.AdmissionLifecycleReserved) == 3
  // One first-probe win per lane. Neither the refusal nor owned rows count.
  assert metrics_fixture.value(registry, metric.AdmissionContended) == 66
  assert metrics_fixture.value(registry, metric.AdmissionCleanupReserved) == 2
  assert metrics_fixture.value(registry, metric.AdmissionCleanupCoalesced) == 1

  let confirmed = reference.new()
  let unknown = reference.new()
  assert admission.reserve_generation(pool, "held", confirmed)
  assert admission.reserve_generation(pool, "held", confirmed)
  admission.release_generation(pool, confirmed)
  admission.release_generation(pool, confirmed)
  assert admission.reserve_generation(pool, "held", unknown)
  admission.unknown_generation(pool, unknown)
  assert admission.reserve_generation(pool, "held", unknown)
  admission.unknown_generation(pool, unknown)
  admission.release_generation(pool, unknown)
  assert metrics_fixture.value(registry, metric.AdmissionCreditTaken) == 2
  assert metrics_fixture.value(registry, metric.AdmissionCreditReleased) == 1
  assert metrics_fixture.value(registry, metric.AdmissionCreditUnknown) == 1

  // Distinct refusal counts expose swapped lanes as well as duplicate counts.
  let saturate = fn(class, held, refusals) {
    hold(class, 64 - held)
    int.range(0, refusals, Nil, fn(_, _) {
      let assert Error(admission.Overloaded) = submit(class)
      Nil
    })
  }
  saturate(admission.Preparation, 1, 2)
  saturate(admission.Observation, 2, 3)
  saturate(admission.Lifecycle, 3, 4)
  assert metrics_fixture.value(registry, metric.AdmissionControlFull) == 1
  assert metrics_fixture.value(registry, metric.AdmissionPreparationFull) == 2
  assert metrics_fixture.value(registry, metric.AdmissionObservationFull) == 3
  assert metrics_fixture.value(registry, metric.AdmissionLifecycleFull) == 4
  Nil
}
