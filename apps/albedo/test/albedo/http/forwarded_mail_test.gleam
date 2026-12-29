//// Mixed-version transfers can receive acknowledgements without retry.
//// Default only the missing field. Losing a true retry bounces a letter
//// that a peer asked to receive again.

import albedo/records/transfer/forwarding
import albedo/records/transfer/transfer_pair
import albedo_property
import albedo_wire/transfers as wire
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import qcheck

pub fn direct_mail_needs_an_authenticated_return_address_test() -> Nil {
  let here = transfer_pair.start()
  transfer_pair.session(here, "local", "/w", [])
  let id = string.repeat("a", 64)
  let forged =
    wire.ForwardedLetter(
      "bad",
      "local",
      id <> "~other",
      "other",
      "message",
      "hello",
    )
  let direct =
    wire.ForwardedLetter(
      "direct",
      id <> "~local",
      "other",
      "other",
      "message",
      "hello",
    )
  let batch = wire.AdmitForwardedMailRequest(id, "claimed", [forged, direct])
  let refused = forwarding.pushed(here.ledger, here.home, "", batch)
  let assert [
    wire.ForwardedAck("bad", Some(_), False),
    wire.ForwardedAck("direct", Some(_), False),
  ] = refused
  let assert [wire.ForwardedAck("bad", Some(_), False)] =
    forwarding.admit(here.ledger, id, "claimed", [forged])
  // With an authenticated sender but no controller, ask for redelivery.
  let assert [_, wire.ForwardedAck("direct", Some(_), True)] =
    forwarding.pushed(here.ledger, here.home, id, batch)
  transfer_pair.stop(here)
}

pub fn acknowledgements_preserve_retries_and_reject_malformed_envelopes_test() -> Nil {
  use retries <- albedo_property.run(
    60,
    qcheck.generic_list(
      qcheck.option_from(qcheck.bool()),
      qcheck.bounded_int(0, 8),
    ),
  )
  let indexed =
    list.index_map(retries, fn(value, index) { #(int.to_string(index), value) })
  let expected =
    list.map(indexed, fn(pair) {
      wire.ForwardedAck(pair.0, Some("busy"), option.unwrap(pair.1, False))
    })
  let acks =
    list.map(indexed, fn(pair) {
      let fields = [
        #("id", json.string(pair.0)),
        #("error", json.string("busy")),
      ]
      json.object(case pair.1 {
        None -> fields
        Some(retry) -> [#("retry", json.bool(retry)), ..fields]
      })
    })
  let decoder =
    forwarding.with_legacy_acks(wire.admit_forwarded_mail_response200_decoder())
  let response = fn(rows) {
    json.object([#("acks", json.preprocessed_array(rows))])
    |> json.to_string
    |> json.parse(decoder)
  }
  assert response(acks) == Ok(wire.AdmitForwardedMailResponse200(expected))
  let broken =
    json.object([
      #("id", json.string("x")),
      #("error", json.null()),
      #("retry", json.null()),
    ])
  assert result.is_error(response([broken, ..acks]))
  let request = fn(wait) {
    json.object([
      #("origin", json.string("peer")),
      #("host", json.string("host")),
      #("acks", json.preprocessed_array(acks)),
      #("wait_ms", json.int(wait)),
    ])
    |> json.to_string
    |> json.parse(
      forwarding.with_legacy_acks(wire.collect_forwarded_mail_request_decoder()),
    )
  }
  assert request(0)
    == Ok(wire.CollectForwardedMailRequest("peer", "host", expected, 0))
  assert result.is_error(request(-1))
}
