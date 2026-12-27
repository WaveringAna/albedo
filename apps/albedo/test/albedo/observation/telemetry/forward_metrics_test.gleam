//// A handoff or a retry is not a successful acknowledgment. Only a real
//// outbox can reject the ACK write or ignore a repeated bounce mark.

import albedo/observation/metrics_fixture
import albedo/records/transfer/forwarding
import albedo/records/transfer/transfer_pair
import albedo/telemetry/metric
import albedo_protect
import albedo_sdk/letter
import albedo_sdk/store
import albedo_sqlite
import albedo_wire/transfers as wire
import gleam/option.{None, Some}

pub fn retries_and_failed_writes_do_not_count_as_acknowledged_test() -> Nil {
  let here = transfer_pair.start()
  use <- albedo_protect.finally(after: fn() { transfer_pair.stop(here) })
  transfer_pair.session(here, "local", "/w", [])
  let db = here.ledger
  // A correspondent on a collecting daemon needs no outbound relay.
  let assert [wire.ForwardedAck(_, None, False)] =
    forwarding.admit(db, "peer", "host", [
      wire.ForwardedLetter(
        "first",
        "local",
        "remote",
        "remote",
        "message",
        "hello",
      ),
    ])
  use registry <- metrics_fixture.record()
  let assert Ok(reply) =
    forwarding.send(db, "local", "remote", "hi", letter.Message)
  assert metrics_fixture.value(registry, metric.ForwardHandoff) == 1
  let assert Ok([waiting]) = forwarding.collect(db, "peer", "host", [], 0)
  assert waiting.id == reply.id
  let retry = wire.ForwardedAck(reply.id, Some("full"), True)
  assert forwarding.collect(db, "peer", "host", [retry], 0) == Ok([waiting])
  assert metrics_fixture.value(registry, metric.ForwardRetry) == 1

  let accepted = wire.ForwardedAck(reply.id, None, False)
  let assert Ok(_) =
    store.query(db, albedo_sqlite.exec(
      "CREATE TRIGGER reject_ack BEFORE UPDATE OF delivered_at ON mail_outbox
     BEGIN SELECT RAISE(ABORT, 'failed acknowledgement'); END",
      on: _,
    ))
  assert forwarding.collect(db, "peer", "host", [accepted], 0) == Ok([waiting])
  assert metrics_fixture.value(registry, metric.ForwardAcknowledged) == 0
  let assert Ok(_) =
    store.query(db, albedo_sqlite.exec("DROP TRIGGER reject_ack", on: _))
  assert forwarding.collect(db, "peer", "host", [accepted], 0) == Ok([])
  assert metrics_fixture.value(registry, metric.ForwardAcknowledged) == 1

  // A replay succeeds without changing another row.
  assert forwarding.collect(db, "peer", "host", [accepted], 0) == Ok([])
  assert metrics_fixture.value(registry, metric.ForwardAcknowledged) == 2

  let assert Ok(next) =
    forwarding.send(db, "local", "remote", "again", letter.Message)
  let refused = wire.ForwardedAck(next.id, Some("gone"), False)
  assert forwarding.collect(db, "peer", "host", [refused, refused], 0) == Ok([])
  assert metrics_fixture.value(registry, metric.ForwardBounced) == 1
  assert metrics_fixture.samples(registry, metric.ForwardCollect) == 0
  assert metrics_fixture.samples(registry, metric.ForwardPush) == 0
}
