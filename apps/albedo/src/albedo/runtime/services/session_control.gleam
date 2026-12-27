//// The daemon's end of `sdk/session_control`: the coordinator the session
//// registry installs as it starts, and the `Control` the host binds into
//// `host.Context.control` and `extension.Daemon.control`. Daemon modules that
//// cannot import the registry, such as a session's commands, call it here.
////
//// Calls come from kernel host routes and HTTP request processes, outside
//// every actor, so the handler lives in a shared table rather than in a
//// process the caller would have to find.

import albedo_process/registry.{type Registry}
import albedo_sdk/session_control.{type Op, type Reply}
import gleam/erlang/atom

/// The table `albedo_agents`, holding the one coordinator handler under
/// `Handler`.
fn handlers() -> Registry(Key, fn(Op) -> Result(Reply, String)) {
  registry.new(atom.create("albedo_agents"))
}

type Key {
  Handler
}

/// Ask the installed coordinator. With no handler installed, or when the
/// handler crashes, this returns an error instead of crashing the caller.
pub fn call(op: Op) -> Result(Reply, String) {
  registry.call_with(
    handlers(),
    Handler,
    op,
    missing: Error("agents are unavailable"),
    crashed: Error("agents are unavailable; outcome unknown"),
  )
}

/// Install the coordinator's handler. The session registry calls this once as
/// it starts.
pub fn register(handler: fn(Op) -> Result(Reply, String)) -> Nil {
  registry.register(handlers(), Handler, handler)
}
