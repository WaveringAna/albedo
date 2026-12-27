//// Asks the pairing helper's own URL parser about a relay before the daemon
//// saves it. `pairing.relay_origin` checks the daemon's policy, but only the
//// helper's parser knows every host it refuses, such as a malformed
//// internationalized name. A saved relay the helper refuses would stop
//// pairing until someone changed it.
////
//// A web address goes through the same parser, which follows the WHATWG URL
//// standard and checks each `xn--` label as IDNA, as Firefox does. A link
//// that one supported browser refuses must not replace a working invitation.
////
//// Each check runs the helper as a child process through
//// `albedo_ports/subprocess`, which ends it on every path: the helper exits on
//// its own with its answer, or it is killed at an absolute deadline, however
//// much or little it writes. Its output is cut at a small cap, since a usable
//// answer is one relay. The checking process waits for the answer, so a check
//// never outlives its request by more than the deadline.
////
//// `nearest` runs the same way. The pairing actor runs it in a process of its
//// own for the first invitation, and a relay reset runs it in the request
//// before it calls the actor, so the actor never waits for the network.

import albedo/http/iroh/pairing
import albedo_env
import albedo_env/log
import albedo_ports
import albedo_ports/subprocess
import albedo_protect
import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// The status `albedo-iroh relay` exits with when its parser refuses the
/// relay. Any other failure exits with another status.
const refused_status = 65

/// How long a check may take, from launch to exit. The helper answers from
/// its parser alone, in milliseconds. An invitation's deadline includes it
/// (`iroh.invitation_ms`).
pub const check_ms = 5000

/// How long measuring the candidate relays may take, from launch to exit. The
/// helper is killed at this limit, so it bounds the measurement whatever the
/// helper's own timers are: `albedo-iroh nearest` must measure, close its
/// endpoint, and exit within it (`native/iroh/src/nearest.rs`). The first
/// invitation's deadline includes it (`iroh.invitation_ms`), so raising it
/// lengthens that deadline and the CLI's wait.
pub const nearest_ms = 8000

/// The most output a check keeps. A relay the daemon accepts is at most 512
/// bytes, so a longer answer is not one.
const output_cap = 1024

pub type Problem {
  /// The helper's parser refuses the relay.
  Refused
  /// The helper is not installed, or could not answer.
  Unavailable
}

/// The pairing helper: `ALBEDO_IROH_BIN`, or `albedo-iroh` on the path.
pub fn executable() -> Result(String, Nil) {
  let binary = case albedo_env.get("ALBEDO_IROH_BIN") {
    "" -> "albedo-iroh"
    path -> path
  }
  albedo_ports.find_executable(binary)
}

/// `relay` as the helper writes it, when the helper accepts it and the
/// result is still an origin `pairing.relay_origin` accepts unchanged.
pub fn check(relay: String) -> Result(String, Problem) {
  case executable() {
    Error(Nil) -> Error(Unavailable)
    Ok(binary) -> check_with(binary, relay, check_ms)
  }
}

/// `check` with the helper at `binary` and a deadline of `deadline_ms`.
pub fn check_with(
  binary: String,
  relay: String,
  deadline_ms: Int,
) -> Result(String, Problem) {
  case probe(binary, ["relay", relay], deadline_ms) {
    Ok(#(0, output)) -> canonical(output)
    Ok(#(status, _)) if status == refused_status -> Error(Refused)
    _ -> Error(Unavailable)
  }
}

/// The candidate relay this computer reaches fastest, as the helper measures
/// it, when the helper answers with one of `pairing.candidate_relays`. The
/// result is written to the daemon's log. It is only a measurement: the
/// pairing actor may still keep another relay, and logs the choice it saves.
pub fn nearest() -> Result(String, Problem) {
  let outcome = case executable() {
    Error(Nil) -> Error(Unavailable)
    Ok(binary) -> nearest_with(binary, pairing.candidate_relays, nearest_ms)
  }
  log.warning(case outcome {
    Ok(relay) -> "pairing: measured the public relays; the closest is " <> relay
    Error(_) -> "pairing: could not measure the public relays"
  })
  outcome
}

/// `nearest` with the helper at `binary`, the candidates `candidates`, and a
/// deadline of `deadline_ms`.
pub fn nearest_with(
  binary: String,
  candidates: List(String),
  deadline_ms: Int,
) -> Result(String, Problem) {
  case probe(binary, ["nearest", ..candidates], deadline_ms) {
    Ok(#(0, output)) ->
      case canonical(output) {
        Ok(relay) ->
          case list.contains(candidates, relay) {
            True -> Ok(relay)
            False -> Error(Unavailable)
          }
        Error(_) -> Error(Unavailable)
      }
    Ok(#(status, _)) if status == refused_status -> Error(Refused)
    _ -> Error(Unavailable)
  }
}

/// Whether the helper's parser accepts `accepted`, a web address that
/// `pairing.web_address` already returned.
pub fn check_web(accepted: String) -> Result(Nil, Problem) {
  case executable() {
    Error(Nil) -> Error(Unavailable)
    Ok(binary) ->
      case probe(binary, ["web", accepted], check_ms) {
        Ok(#(0, _)) -> Ok(Nil)
        Ok(#(status, _)) if status == refused_status -> Error(Refused)
        _ -> Error(Unavailable)
      }
  }
}

/// The helper's exit status and output, or `Error` when it could not start
/// or was killed at the deadline.
fn probe(
  binary: String,
  args: List(String),
  deadline_ms: Int,
) -> Result(#(Int, String), Nil) {
  let run =
    albedo_protect.rescue(fn() {
      subprocess.run(binary, args, None, [], deadline_ms, Some(output_cap))
    })
  case run {
    Ok(subprocess.Exited(status, output)) -> Ok(#(status, output))
    Ok(subprocess.TimedOut) | Error(_) -> Error(Nil)
  }
}

/// The helper's answer, which `subprocess` passes on as unchecked bytes.
fn canonical(output: String) -> Result(String, Problem) {
  let bytes = bit_array.from_string(output)
  case bit_array.byte_size(bytes) < output_cap, bit_array.to_string(bytes) {
    True, Ok(text) -> {
      let relay = string.trim_end(text)
      case pairing.relay_origin(relay) {
        Ok(origin) if origin == relay -> Ok(relay)
        _ -> Error(Refused)
      }
    }
    _, _ -> Error(Unavailable)
  }
}
