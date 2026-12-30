//// The service tier an agent picks for a session it starts
//// (`agents.self.spawn` and `agents.start`; robot-docs/agent-sessions.md).
////
//// The contract: a tier can cost more, so a started session has one only when
//// its starter names it, and never its starter's own. One the model does not
//// offer is refused, naming those it does, before any session exists.
////
//// Defects: a tier dropped on the way to the saved session; the parent's tier
//// inherited; a refused tier that leaves a session behind; a refusal that does
//// not say what to ask for instead. The real registry creates the sessions on
//// the in-process harness's provider, through the coordinator the agents
//// extension calls.

import albedo/records/history/conversation
import albedo/runtime
import albedo/runtime/services/session_control as coordinator
import albedo/session/registry
import albedo/support/fresh_vm
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_process
import albedo_property
import albedo_protect
import albedo_sdk/oauth_flows
import albedo_sdk/session_control as control
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import sqlight

fn harness() -> #(h.Harness, process.Pid) {
  let harness =
    h.start_with_catalog(
      [],
      [],
      h.Catalog([#("first", [types.Low]), #(h.tierless, [types.Low])], None),
    )
  let assert Ok(_) =
    store_fixture.write(
      runtime.ledger(harness.host),
      "UPDATE sessions SET tier='slow' WHERE id=?",
      [sqlight.text(harness.id)],
    )
  let assert Ok(oauth) = oauth_flows.start()
  let config =
    registry.Config(
      home: harness.home,
      token: "",
      idle_ms: 600_000,
      unload_ms: 600_000,
      budget_kb: Some(256 * 1024),
      state_expiry_seconds: 0,
      image_retention_seconds: 0,
      tick_ms: 600_000,
      oauth:,
      halt: fn() { Nil },
    )
  let assert Ok(registry) =
    registry.start(config, harness.host, process.new_name("agents_tier_test"))
  #(harness, registry.pid)
}

fn spawn(
  harness: h.Harness,
  name: String,
  model: String,
  tier: Option(String),
) -> Result(String, String) {
  control.spawn(
    coordinator.call,
    control.Child(
      parent: harness.id,
      name:,
      task: "work",
      model:,
      effort: None,
      tier:,
      cwd: "",
      verifier: "",
      visit: None,
      cyber_access: None,
      prompts: None,
      assistant_name: None,
    ),
  )
  |> result_id(fn(member) { member.session })
}

fn start(
  harness: h.Harness,
  name: String,
  model: String,
  tier: Option(String),
) -> Result(String, String) {
  control.start(
    coordinator.call,
    control.Peer(
      caller: harness.id,
      task: "work",
      name:,
      model:,
      cwd: "",
      role: "",
      effort: None,
      tier:,
      prompts: None,
      assistant_name: None,
    ),
  )
  |> result_id(fn(info) { info.id })
}

fn result_id(
  outcome: Result(a, String),
  id: fn(a) -> String,
) -> Result(String, String) {
  case outcome {
    Ok(value) -> Ok(id(value))
    Error(reason) -> Error(reason)
  }
}

fn sessions(harness: h.Harness) -> List(conversation.Info) {
  let assert Ok(saved) = conversation.list(runtime.ledger(harness.host))
  saved
}

fn tier_of(harness: h.Harness, id: String) -> Option(String) {
  let assert Ok(info) = list.find(sessions(harness), fn(info) { info.id == id })
  info.tier
}

pub fn a_started_session_has_only_the_tier_it_was_given_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  // The registry publishes VM-wide control and mail callbacks that outlive it.
  fresh_vm.run("'albedo@session@agents@agents_tier_test':isolated()", [])
}

pub fn isolated() -> Nil {
  let #(harness, registry) = harness()
  use <- albedo_protect.finally(after: fn() {
    albedo_process.unlink_and_kill(registry)
    h.stop(harness)
  })
  list.each([spawn, start], fn(begin) {
    let name = "agent" <> string.inspect(list.length(sessions(harness)))
    let assert Ok(id) = begin(harness, name, "scripted/first", Some("fast"))
    assert tier_of(harness, id) == Some("fast")
    let assert Ok(Nil) = control.close(coordinator.call, id)
    let assert Ok(id) = begin(harness, name <> "-plain", "scripted/first", None)
    assert tier_of(harness, id) == None
    let assert Ok(Nil) = control.close(coordinator.call, id)
    let count = list.length(sessions(harness))
    let assert Error(unknown) =
      begin(harness, name <> "-warp", "scripted/first", Some("warp"))
    assert string.contains(unknown, "warp")
      && string.contains(unknown, "fast, slow")
    let assert Error(untiered) =
      begin(harness, name <> "-one", h.tierless, Some("fast"))
    assert string.contains(untiered, "this model has one tier")
    assert list.length(sessions(harness)) == count
  })
  assert control.model_tiers(coordinator.call, harness.id, [
      "scripted/first",
      "scripted/" <> h.tierless,
    ])
    == Ok([#("scripted/first", ["fast", "slow"])])
}
