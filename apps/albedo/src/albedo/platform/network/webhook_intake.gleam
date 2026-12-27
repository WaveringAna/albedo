//// The port the daemon's webhook intake listener holds. The server records it
//// once the listener binds and forgets it when the listener gives up, and the
//// host passes `port` to extensions as `extension.Daemon.intake_port` and
//// `extension.Preparation.intake_port`, and through host and command contexts.

import albedo_process/pinned
import albedo_sdk/webhook_address
import gleam/option.{type Option, None, Some}

/// Record the bound intake port. Only the server calls this.
pub fn publish(port: Int) -> Nil {
  pinned.put(intake(), port_key, port)
}

/// Forget the intake port. After the intake stops, webhooks show no url until
/// the daemon restarts.
pub fn clear() -> Nil {
  pinned.erase(intake(), port_key)
}

/// The bound intake port, or `Error(Nil)` while none is bound, as before the
/// listener starts, after it stops, or in a unit test.
pub fn port() -> Result(Int, Nil) {
  pinned.get(intake(), port_key)
}

/// The address senders reach `path` at on the intake listener, or `None`
/// while none is bound. Transfer bindings receive it as `intake_url`.
pub fn url(path: String) -> Option(String) {
  case port() {
    Ok(port) -> Some(webhook_address.origin(port) <> path)
    Error(Nil) -> None
  }
}

const port_key = "port"

fn intake() -> pinned.Pinned(Int) {
  pinned.new("albedo/platform/network/webhook_intake")
}
