//// Addresses of the daemon's webhook intake listener. The daemon owns the
//// listener and its port. The host passes the port to extensions as
//// `extension.Daemon.intake_port` and `extension.Preparation.intake_port`, a
//// function that reads the current port, so a stopped intake shows no url.

import albedo_wire_router as router
import gleam/int

/// The url a sender posts `hook`'s deliveries to on `port`.
pub fn delivery_url(port: Int, hook: String) -> String {
  origin(port) <> delivery_path(hook)
}

/// The scheme, host, and `port` of the intake listener, without a path.
pub fn origin(port: Int) -> String {
  "http://127.0.0.1:" <> int.to_string(port)
}

/// `delivery_url` on the bound `port`, or the bare path where none is bound.
pub fn address(port: Result(Int, Nil), hook: String) -> String {
  case port {
    Ok(port) -> delivery_url(port, hook)
    Error(Nil) -> delivery_path(hook)
  }
}

/// Build the intake path for an existing hook ID. This neither validates
/// nor URL-encodes the ID and does not register a hook.
pub fn delivery_path(hook: String) -> String {
  router.path(router.DeliverWebhook(hook))
}
