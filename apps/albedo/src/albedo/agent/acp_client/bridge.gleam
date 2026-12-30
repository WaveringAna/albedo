//// Where an agent's MCP calls meet the turn that serves them. An agent is
//// given one MCP address per conversation, when the conversation opens, so
//// each turn registers under the conversation's token and the address stays
//// good from turn to turn.

import albedo_model as types
import albedo_process/pinned
import albedo_process/registry.{type Registry}
import gleam/erlang/atom
import gleam/int
import gleam/result

/// A tool result as the agent reads it.
pub type Served {
  Served(text: String, images: List(types.Image))
}

pub type Answer {
  Answered(Served)
  /// No turn serves this token: it never did, or the turn is over.
  NoTurn
  Failed(reason: String)
}

fn turns() -> Registry(String, fn(String) -> Answer) {
  registry.new(atom.create("albedo_acp_client_bridge"))
}

/// Serves `token`'s python calls with `python`, which takes the call's
/// arguments as JSON text, until `retire`. It replaces an earlier turn's.
pub fn serve(token: String, python: fn(String) -> Answer) -> Nil {
  registry.register(turns(), token, python)
}

pub fn retire(token: String) -> Nil {
  registry.forget(turns(), token)
}

/// Runs a python call for the turn serving `token`, in the calling process.
pub fn python(token: String, arguments: String) -> Answer {
  registry.call_with(
    turns(),
    token,
    arguments,
    missing: NoTurn,
    crashed: Failed("the turn serving this call failed"),
  )
}

fn relays() -> Registry(String, fn(String) -> Result(String, Nil)) {
  registry.new(atom.create("albedo_acp_relay"))
}

pub fn forward(token: String, call: fn(String) -> Result(String, Nil)) -> Nil {
  registry.register(relays(), token, call)
}

pub fn disconnect(token: String) -> Nil {
  registry.forget(relays(), token)
}

pub fn callback(token: String, body: String) -> Result(String, Nil) {
  registry.call_with(
    relays(),
    token,
    body,
    missing: Error(Nil),
    crashed: Error(Nil),
  )
}

const port_key = "port"

fn listener() -> pinned.Pinned(Int) {
  pinned.new("albedo/agent/acp_client/bridge")
}

/// Records the port the agent listener bound. Only the server calls this.
pub fn publish(port: Int) -> Nil {
  pinned.put(listener(), port_key, port)
}

/// Forgets the port, after the listener gave up.
pub fn clear() -> Nil {
  pinned.erase(listener(), port_key)
}

/// The MCP address a conversation's agent is given, or `Error(Nil)` while no
/// listener is bound, as in a unit test.
pub fn address(token: String) -> Result(String, Nil) {
  use port <- result.map(pinned.get(listener(), port_key))
  "http://127.0.0.1:" <> int.to_string(port) <> "/mcp/" <> token
}
