//// Detect duplicate transition counts, refused reservations mistaken for work,
//// stale queue pressure, and service timers lost on worker death. Only the
//// admission owner and scheduler know which rows and workers still count.

import albedo/assembly/composition/extensions
import albedo/kernel as python
import albedo/observation/metrics_fixture
import albedo/runtime
import albedo/runtime/admission
import albedo/runtime/admission/owner
import albedo/runtime/ownership_support
import albedo/session/session_fixture
import albedo/support/scratch
import albedo/telemetry/metric
import albedo_property
import albedo_protect
import gleam/dynamic
import gleam/erlang/process
import gleam/erlang/reference
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

pub fn pressure_dates_only_public_waiters_and_clears_on_idle_test() -> Nil {
  use registry <- metrics_fixture.record()
  let gauge = metrics_fixture.gauge(registry, _)
  let now = -10_000_000
  let slot = fn(phase, age_us, owned) {
    owner.SlotInfo(
      ticket: Nil,
      requester: process.self(),
      phase:,
      bytes: 0,
      id: None,
      generation: dynamic.nil(),
      since: now - age_us,
      relay: None,
      order: 0,
      owned:,
      worker: None,
      worker_monitor: None,
    )
  }
  use #(seconds, forwarded_first) <- albedo_property.run(
    12,
    qcheck.tuple2(qcheck.bounded_int(1, 120), qcheck.bool()),
  )
  let oldest = seconds * 1_000_000 + 999_999
  let #(queued, forwarded) = case forwarded_first {
    True -> #(1, oldest)
    False -> #(oldest, 1)
  }
  let rows = [
    slot(owner.Queued, queued, False),
    slot(owner.Running, oldest * 2, False),
    slot(owner.Retained, oldest * 2, False),
    slot(owner.Forwarded, forwarded, False),
    slot(owner.Queued, oldest * 2, True),
    slot(owner.Forwarded, oldest * 2, True),
  ]
  let next = owner.sample(rows, Some(now), None)
  assert owner.sample([], None, next) == None
  assert owner.sample([], Some(now + 999_999), next) == next
  assert gauge(metric.AdmissionOccupied) == 4
  assert gauge(metric.AdmissionWaiting) == 2
  assert gauge(metric.AdmissionOldestSeconds) == seconds
  assert owner.sample([], Some(now + 1_000_000), next) != next
  assert gauge(metric.AdmissionOccupied) == 0
  assert gauge(metric.AdmissionWaiting) == 0
  assert gauge(metric.AdmissionOldestSeconds) == 0
  assert gauge(metric.AdmissionTimestamp) > 0
  Nil
}

pub fn saturation_and_duplicate_settlement_count_only_winners_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use registry <- metrics_fixture.record()
  let inbox = process.new_subject()
  let pool = admission.start(inbox, fn(_, message) { message }, fn(_) { Nil })
  use <- albedo_protect.finally(after: fn() {
    process.kill(admission.owner(pool))
    ownership_support.await_down(admission.owner(pool))
  })
  let submit = fn(id) {
    admission.submit(pool, admission.Observation, id, fn(_) { Nil }, fn(_) {
      Nil
    })
  }
  let assert Error(admission.PayloadTooLarge) =
    submit(string.repeat("x", 262_145))
  let assert Ok(first) = submit("first")
  let assert Ok(Nil) = process.receive(inbox, 10_000)
  admission.running_ticket(first)
  admission.running_ticket(first)
  assert metrics_fixture.samples(registry, metric.AdmissionWait) == 1

  let rest =
    int.range(1, 64, [], fn(tickets, _) {
      let assert Ok(ticket) = submit("held")
      [ticket, ..tickets]
    })
  admission.cancel(first)
  admission.cancel(first)
  let assert Error(admission.Overloaded) = submit("still-full")
  assert metrics_fixture.value(registry, metric.AdmissionReleased) == 0
  admission.release(first)
  admission.release(first)
  let assert Ok(reused) = submit("reused")
  list.each([reused, ..rest], fn(ticket) {
    admission.complete(ticket, fn() { Nil })
    admission.cancel(ticket)
  })
  int.range(0, 64, Nil, fn(_, _) {
    assert admission.reserve_generation(pool, "credit", reference.new())
    Nil
  })
  assert !admission.reserve_generation(pool, "full", reference.new())
  assert metrics_fixture.value(registry, metric.AdmissionCleanupFull) == 1
  assert metrics_fixture.value(registry, metric.AdmissionObservationFull) == 1
  assert metrics_fixture.value(registry, metric.AdmissionOversize) == 1
  assert metrics_fixture.value(registry, metric.AdmissionCancelled) == 1
  assert metrics_fixture.value(registry, metric.AdmissionReleased) == 65
  assert metrics_fixture.value(registry, metric.WorkerStarted) == 0
  Nil
}

pub fn both_reported_errors_and_worker_deaths_end_service_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use registry <- metrics_fixture.record()
  let workspace = scratch.directory("runtime-pressure-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(workspace) })
  let assert Ok(host) =
    runtime.start_with_options(
      ":memory:",
      extensions.Config([], []),
      runtime.Options(
        ..runtime.default_options(),
        spares: 0,
        open_kernel: fn(_, id, _, _) {
          case id {
            "lost" -> process.kill(process.self())
            _ -> Nil
          }
          Error(python.Unavailable("no kernel"))
        },
      ),
    )
  {
    use <- albedo_protect.finally(after: fn() {
      runtime.stop(host)
      ownership_support.await_down(admission.owner(host.admission))
    })
    session_fixture.initialise(host)
    let assert Error(_) = runtime.open_session(host, "reported", workspace)
    let assert Error(_) = runtime.open_session(host, "lost", workspace)
    assert metrics_fixture.gauge(registry, metric.AdmissionTimestamp) > 0
    Nil
  }
  assert metrics_fixture.gauge(registry, metric.AdmissionTimestamp) == 0
  let started = metrics_fixture.value(registry, metric.WorkerStarted)
  assert started > 1
  assert metrics_fixture.value(registry, metric.WorkerExited) == 1
  assert metrics_fixture.value(registry, metric.WorkerFinished) == started - 1
  assert metrics_fixture.samples(registry, metric.WorkerService) == started
  Nil
}
