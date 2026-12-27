//// How one MCP connection finds the protocol its server speaks (2026-07-28
//// basic/versioning, "Backward Compatibility"): a `server/discover` probe
//// first, and `initialize` for a server that does not answer it as a
//// 2026-07-28 server would. `albedo_ext_mcp/client` owns the connection, so it
//// sends the requests, runs their timers and carries out the `Step`s these
//// return.

import albedo_ext_mcp/client/client_protocol.{type Era, Legacy, Modern} as protocol
import albedo_ext_mcp/protocol/http
import albedo_ext_mcp/protocol/jsonrpc.{type Rejection}
import albedo_sdk/mcp_check.{type Kind}
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/option.{type Option, None, Some}

/// What the client does next to open the connection.
pub type Step {
  /// Send `server/discover` as `version`, and record its id with `probing`.
  Probe(version: String)
  /// Send `initialize`, and record its id with `initializing`.
  Initialize
  /// Wait `remaining` more monotonic ms for the answer to request `id`.
  Wait(id: Int, remaining: Int)
  /// Stop waiting for the answer to request `id`.
  Forget(id: Int)
  /// Speak `era` from now on, and send `notifications/initialized`.
  Announce(era: Era)
  /// The connection is open at `era`; `opened` is the result that opened it.
  Ready(era: Era, opened: Dynamic)
}

/// A negotiation that has not found its protocol yet.
pub opaque type Negotiation {
  Negotiation(
    /// The `server/discover` probe, while it waits.
    probe: Option(Int),
    /// Whether the probe was sent again after the server refused its version.
    reprobed: Bool,
    handshake: Handshake,
    /// Over HTTP, the era and result `initialize` returned while
    /// `notifications/initialized` waits to be accepted, so no request can
    /// overtake it.
    announcing: Option(#(Era, Dynamic)),
    /// When the start gives up, in monotonic ms, taken before the transport
    /// opened.
    deadline: Int,
  )
}

/// Where the `initialize` request is.
type Handshake {
  Unsent
  Sent(id: Int)
  /// The server refused it while the stdio probe was still open.
  Declined(reason: String, kind: Kind)
}

/// The negotiation after an event and the steps it calls for, in order, or
/// why the connection cannot open.
pub type Moved =
  Result(#(Negotiation, List(Step)), #(String, Kind))

/// A negotiation that gives up at `deadline`, in monotonic ms, and the probe
/// that starts it.
pub fn new(deadline: Int) -> #(Negotiation, List(Step)) {
  #(Negotiation(None, False, Unsent, None, deadline), [
    Probe(protocol.newest_modern_version),
  ])
}

/// The probe went out as request `id`.
pub fn probing(negotiation: Negotiation, id: Int) -> Negotiation {
  Negotiation(..negotiation, probe: Some(id))
}

/// `initialize` went out as request `id`.
pub fn initializing(negotiation: Negotiation, id: Int) -> Negotiation {
  Negotiation(..negotiation, handshake: Sent(id))
}

/// Whether request `id` is the probe still waiting for its answer.
pub fn is_probe(negotiation: Negotiation, id: Int) -> Bool {
  negotiation.probe == Some(id)
}

/// Whether `initialize` waits for its answer, the only one that may assign an
/// HTTP session.
pub fn awaits_initialize(negotiation: Negotiation) -> Bool {
  case negotiation.handshake {
    Sent(_) -> True
    Unsent | Declined(..) -> False
  }
}

/// Request `id` ran out of time. A server that left the probe unanswered is
/// sent `initialize` too, and the probe stays open for a slow answer.
pub fn expired(negotiation: Negotiation, id: Int) -> Moved {
  case negotiation.handshake, is_probe(negotiation, id) {
    Unsent, True | Declined(..), True -> handshake(negotiation)
    _, _ ->
      Error(#("the MCP server did not initialize in time", mcp_check.TimedOut))
  }
}

/// The probe's POST ended without a modern answer.
pub fn unanswered(negotiation: Negotiation) -> Moved {
  handshake(Negotiation(..negotiation, probe: None))
}

/// The answer to request `id`, heard at `now` in monotonic ms; `over_http`
/// says how the server is reached. An answer to neither the probe nor
/// `initialize` changes nothing.
pub fn answered(
  negotiation: Negotiation,
  id: Int,
  outcome: Result(Dynamic, Rejection),
  over_http: Bool,
  now: Int,
) -> Moved {
  case is_probe(negotiation, id), negotiation.handshake {
    True, _ -> discovered(Negotiation(..negotiation, probe: None), outcome)
    False, Sent(handshake) if handshake == id ->
      initialized(negotiation, outcome, over_http, now)
    False, _ -> Ok(#(negotiation, []))
  }
}

/// The POST of `notifications/initialized` ended. The connection is open once
/// the server took it.
pub fn announced(negotiation: Negotiation, outcome: http.Outcome) -> Moved {
  case negotiation.announcing, outcome {
    Some(#(era, opened)), http.Finished ->
      Ok(#(negotiation, [Ready(era, opened)]))
    Some(_), http.TimedOut ->
      Error(#("the MCP server timed out", mcp_check.TimedOut))
    Some(_), http.Failed(reason) -> Error(#(reason, mcp_check.Unreachable))
    Some(_), http.Unreadable(reason) -> Error(#(reason, mcp_check.Malformed))
    Some(_), http.Refused(status) ->
      Error(#(
        "the MCP server refused notifications/initialized with HTTP "
          <> int.to_string(status),
        mcp_check.Refused,
      ))
    _, _ -> Ok(#(negotiation, []))
  }
}

fn discovered(
  negotiation: Negotiation,
  outcome: Result(Dynamic, Rejection),
) -> Moved {
  case protocol.evaluate_discover(outcome) {
    protocol.ReadyModern(version, opened) -> {
      let ready = Ready(Modern(version), opened)
      case negotiation.handshake {
        Sent(id) -> Ok(#(negotiation, [Forget(id), ready]))
        Unsent | Declined(..) -> Ok(#(negotiation, [ready]))
      }
    }
    protocol.RetryModern(version) -> reprobe(negotiation, version)
    protocol.FallbackHandshake -> handshake(negotiation)
    protocol.DiscoverFailed(reason) -> Error(#(reason, mcp_check.Refused))
    protocol.Incompatible(reason) -> Error(#(reason, mcp_check.Incompatible))
  }
}

/// Probes again at `version`, once: a server that refuses a version it lists
/// a second time fails the start rather than being probed until it gives in.
fn reprobe(negotiation: Negotiation, version: String) -> Moved {
  use <- bool.lazy_guard(negotiation.reprobed, fn() {
    Error(#(
      "the MCP server refused protocol "
        <> version
        <> " though it lists it as supported",
      mcp_check.Incompatible,
    ))
  })
  Ok(#(Negotiation(..negotiation, reprobed: True), [Probe(version)]))
}

/// Sends `initialize`, unless it already went out.
fn handshake(negotiation: Negotiation) -> Moved {
  case negotiation.handshake {
    Unsent -> Ok(#(negotiation, [Initialize]))
    Sent(_) -> Ok(#(negotiation, []))
    Declined(reason, kind) -> Error(#(reason, kind))
  }
}

fn initialized(
  negotiation: Negotiation,
  outcome: Result(Dynamic, Rejection),
  over_http: Bool,
  now: Int,
) -> Moved {
  case protocol.evaluate_initialize(outcome), negotiation.probe {
    // A stdio probe still open may yet be answered by a modern server, until
    // the start's deadline; then the start fails with this refusal.
    Error(#(reason, kind)), Some(probe) -> {
      let declined =
        Negotiation(..negotiation, handshake: Declined(reason, kind))
      let left = int.max(0, negotiation.deadline - now)
      Ok(#(declined, [Wait(probe, left)]))
    }
    Error(failure), None -> Error(failure)
    Ok(#(version, opened)), probe -> {
      let era = Legacy(version)
      let #(negotiation, steps) = accepted(negotiation, era, opened, over_http)
      case probe {
        Some(probe) -> Ok(#(negotiation, [Forget(probe), ..steps]))
        None -> Ok(#(negotiation, steps))
      }
    }
  }
}

/// `initialize` opened the connection at `era`. A byte channel keeps its
/// messages in order, so the connection is ready before the announcement goes
/// out; over HTTP it waits for the server to take it.
fn accepted(
  negotiation: Negotiation,
  era: Era,
  opened: Dynamic,
  over_http: Bool,
) -> #(Negotiation, List(Step)) {
  let settled = Negotiation(..negotiation, probe: None, handshake: Unsent)
  case over_http {
    True -> #(Negotiation(..settled, announcing: Some(#(era, opened))), [
      Announce(era),
    ])
    False -> #(settled, [Ready(era, opened), Announce(era)])
  }
}
