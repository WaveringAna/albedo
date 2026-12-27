//// Pairing addresses: the daemon's side of the contract.
////
//// `test/contract/pairing_addresses_test.py` asks which generated web
//// addresses and relays the daemon accepts, then checks that the CLI builds
//// an invitation link from every accepted web address, that browsers open
//// that link, and that the pairing helper reads every accepted relay in the
//// same spelling (robot-docs/testing.md#cross-language-contracts).
////
//// `web_address` is the daemon's policy alone. `web_address_checked` is
//// what the daemon accepts: the policy, then the pairing helper's parser,
//// which the peer finds through `ALBEDO_IROH_BIN`. `default` gives the
//// daemon's built-in web address (`web_url`) or relay (`relay`), and
//// `candidate_relays` the relays it measures to choose one, so the test
//// checks the values the daemon ships instead of copies of them.

import albedo/contract/peer
import albedo/http/iroh/iroh_relay
import albedo/http/iroh/pairing
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/result

pub const contract = "pairing_addresses"

pub fn ops() -> List(peer.Op) {
  [
    peer.Op(contract:, op: "web_address", run: answer(_, pairing.web_address)),
    peer.Op(
      contract:,
      op: "web_address_checked",
      run: answer(_, fn(value) {
        use accepted <- result.try(pairing.web_address(value))
        iroh_relay.check_web(accepted)
        |> result.replace(accepted)
        |> result.replace_error(Nil)
      }),
    ),
    peer.Op(contract:, op: "relay_origin", run: answer(_, pairing.relay_origin)),
    peer.Op(
      contract:,
      op: "default",
      run: answer(_, fn(name) {
        case name {
          "web_url" -> Ok(pairing.default_web_url)
          "relay" -> Ok(pairing.default_relay)
          _ -> Error(Nil)
        }
      }),
    ),
    peer.Op(contract:, op: "candidate_relays", run: fn(cases) {
      use _ <- list.map(cases)
      json.array(pairing.candidate_relays, json.string)
    }),
  ]
}

/// The accepted spelling of each case's `value`, or null when refused.
fn answer(
  cases: List(Dynamic),
  check: fn(String) -> Result(String, Nil),
) -> List(Json) {
  use case_ <- list.map(cases)
  case decode.run(case_, decode.at(["value"], decode.string)) {
    Ok(value) ->
      case check(value) {
        Ok(accepted) -> json.string(accepted)
        Error(Nil) -> json.null()
      }
    Error(_) -> json.null()
  }
}
