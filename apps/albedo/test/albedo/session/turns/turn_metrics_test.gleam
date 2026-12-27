//// Only the session actor joins a worker's outcome to the two async writes.
//// A failed opening must not create a turn; a failed settlement must not
//// turn a successful answer into a worker failure or suppress its duration.

import albedo/observation/metrics_fixture
import albedo/runtime
import albedo/runtime/admission
import albedo/runtime/ownership_support
import albedo/session
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo/telemetry/metric
import albedo_model as types
import albedo_property/poll
import albedo_protect
import gleam/erlang/process
import gleam/option.{None}

pub fn only_opened_turns_report_one_worker_outcome_even_if_persistence_fails_test() -> Nil {
  use registry <- metrics_fixture.record()
  let reached = process.new_subject()
  let harness =
    h.start(
      [
        h.Reply([], h.Hangs(reached)),
        h.Reply([], h.Fails(types.InvalidRequest("refused"))),
        h.text("answered"),
      ],
      [],
    )
  use <- albedo_protect.finally(after: fn() {
    h.stop(harness)
    ownership_support.await_down(admission.owner(harness.host.admission))
  })
  let ledger = runtime.ledger(harness.host)
  let _cancel = h.say(harness, "cancel")
  let assert Ok(Nil) = process.receive(reached, 20_000)
  assert metrics_fixture.value(registry, metric.TurnOpened) == 1
  assert metrics_fixture.samples(registry, metric.TurnOpening) == 1
  assert metrics_fixture.samples(registry, metric.TurnLifetime) == 0
  assert session.interrupt(harness.session)
  h.idle(harness, 20_000)
  assert metrics_fixture.value(registry, metric.TurnCancelled) == 1
  assert metrics_fixture.value(registry, metric.TurnFailed) == 0

  let _provider_failure = h.say(harness, "provider failure")
  h.idle(harness, 20_000)
  assert metrics_fixture.value(registry, metric.TurnFailed) == 1
  assert metrics_fixture.value(registry, metric.TurnFinishFailed) == 0

  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER fail_finish BEFORE UPDATE OF state ON input_turns BEGIN SELECT RAISE(ABORT, 'injected finish failure'); END",
      [],
    )
  let _answer_successfully = h.say(harness, "answer successfully")
  h.idle(harness, 20_000)
  assert metrics_fixture.value(registry, metric.TurnSucceeded) == 1
  assert metrics_fixture.value(registry, metric.TurnFinishFailed) == 1
  let assert Ok(_) = store_fixture.write(ledger, "DROP TRIGGER fail_finish", [])

  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER fail_open BEFORE INSERT ON input_turns BEGIN SELECT RAISE(ABORT, 'injected opening failure'); END",
      [],
    )
  let _never_starts = h.say(harness, "never starts")
  assert poll.eventually(20_000, 10, fn() {
    h.session_summary(harness).status.blocking_reason != None
  })
  assert metrics_fixture.value(registry, metric.TurnOpenFailed) == 1
  assert metrics_fixture.value(registry, metric.TurnOpened) == 3
  assert metrics_fixture.value(registry, metric.TurnFailed) == 1
  assert metrics_fixture.samples(registry, metric.TurnOpening) == 4
  assert metrics_fixture.samples(registry, metric.TurnSettlement) == 3
  assert metrics_fixture.samples(registry, metric.TurnLifetime) == 3
}
