//// How a negotiation ends when an HTTP server does not take
//// `notifications/initialized`, which the connection waits for before it is
//// open.

import albedo_ext_mcp/client/client_protocol
import albedo_ext_mcp/client/negotiation.{type Negotiation}
import albedo_ext_mcp/protocol/http
import albedo_sdk/mcp_check
import gleam/dynamic

const legacy_version = "2025-11-25"

/// A negotiation over HTTP whose server ignored the probe and accepted
/// `initialize`, waiting for its announcement to be taken.
fn announcing() -> Negotiation {
  let #(opening, _) = negotiation.new(1000)
  let assert Ok(#(opening, [negotiation.Initialize])) =
    negotiation.probing(opening, 0) |> negotiation.unanswered
  let opened =
    dynamic.properties([
      #(dynamic.string("protocolVersion"), dynamic.string(legacy_version)),
    ])
  let assert Ok(#(opening, [negotiation.Announce(era)])) =
    negotiation.initializing(opening, 1)
    |> negotiation.answered(1, Ok(opened), True, 0)
  assert era == client_protocol.Legacy(legacy_version)
  opening
}

pub fn a_refused_announcement_fails_the_start_as_refused_test() -> Nil {
  let assert Error(#(_, mcp_check.Refused)) =
    negotiation.announced(announcing(), http.Refused(400))
  Nil
}

pub fn an_announcement_never_answered_fails_the_start_as_timed_out_test() -> Nil {
  let assert Error(#(_, mcp_check.TimedOut)) =
    negotiation.announced(announcing(), http.TimedOut)
  Nil
}
