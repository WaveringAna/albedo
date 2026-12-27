//// Session state for commands that run outside the session actor. Each
//// session actor registers the closure that answers its `command.StateOp`s,
//// and `context` reaches it by session id.
////
//// The host hands extensions this access through their contexts: a lookup by
//// session id on `extension.Daemon`, and a context bound to the calling
//// session on `host.Context`. Core calls `context` directly.

import albedo/platform/network/webhook_intake

import albedo_process/registry.{type Registry}
import albedo_sdk/command
import gleam/erlang/atom

/// The command context for `session`. Its state calls serialize through the
/// session's actor, and answer "session unavailable" when that session has no
/// actor here.
pub fn context(session: String) -> command.Context {
  command.Context(fn(op) { call(session, op) }, session, webhook_intake.port)
}

type StateCall =
  fn(command.StateOp) -> Result(command.StateResult, command.StateError)

/// The table `albedo_commands`, from session id to the state closure its
/// actor registered.
fn closures() -> Registry(String, StateCall) {
  registry.new(atom.create("albedo_commands"))
}

/// Answer `session`'s state operations with `state_op` until `forget`.
pub fn register(session: String, state_op: StateCall) -> Nil {
  registry.register(closures(), session, state_op)
}

pub fn forget(session: String) -> Nil {
  registry.forget(closures(), session)
}

/// The registered closure's answer, or an error when the session is not here.
/// A crash may follow a timeout whose message still runs later, so it names
/// the outcome as unknown rather than failed.
fn call(
  session: String,
  op: command.StateOp,
) -> Result(command.StateResult, command.StateError) {
  registry.call_with(
    closures(),
    session,
    op,
    missing: Error(command.SessionUnavailable),
    crashed: Error(command.Other("session state call failed; outcome unknown")),
  )
}
