//// Only the coordinator sees both a rejected model choice and a failed
//// plan commit. Neither should be counted as a created agent.

import albedo/observation/metrics_fixture
import albedo/runtime
import albedo/runtime/services/session_control as coordinator
import albedo/session/registry
import albedo/support/fresh_vm
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo/telemetry/delivery
import albedo/telemetry/followup
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_model as types
import albedo_process
import albedo_property
import albedo_protect
import albedo_sdk/oauth_flows
import albedo_sdk/session_control as control
import gleam/erlang/process
import gleam/option.{None, Some}

pub fn counts_each_agent_creation_reply_once_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  // The registry publishes VM-wide control and mail callbacks that outlive it.
  fresh_vm.run("'albedo@session@agents@agent_metrics_test':isolated()", [])
}

pub fn isolated() -> Nil {
  use samples <- metrics_fixture.record()
  let harness =
    h.start_with_catalog([], [], h.Catalog([#("first", [types.Low])], None))
  use <- albedo_protect.finally(after: fn() { h.stop(harness) })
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
  let child =
    control.Child(
      parent: harness.id,
      name: "helper",
      task: "work",
      model: "scripted/first",
      effort: None,
      tier: None,
      cwd: "",
      verifier: "",
      visit: None,
      cyber_access: None,
      prompts: None,
      assistant_name: None,
    )
  let assert Error("agents are unavailable") =
    control.spawn(coordinator.call, child)
  assert metrics_fixture.value(samples, metric.ChildRejected) == 1
  assert metrics_fixture.samples(samples, metric.AgentCreation) == 1

  let assert Ok(actor) =
    registry.start(config, harness.host, process.new_name("agent_metrics_test"))
  use <- albedo_protect.finally(after: fn() {
    albedo_process.unlink_and_kill(actor.pid)
  })

  let assert Error(_) =
    control.spawn(
      coordinator.call,
      control.Child(..child, model: "scripted/missing"),
    )
  assert metrics_fixture.value(samples, metric.ChildRejected) == 2
  assert metrics_fixture.samples(samples, metric.AgentCreation) == 2

  let assert Ok(member) = control.spawn(coordinator.call, child)
  // Reusing the name passes model selection but fails the family link at commit.
  let assert Error(_) = control.spawn(coordinator.call, child)
  let assert Ok(Nil) = control.close(coordinator.call, member.session)
  assert metrics_fixture.value(samples, metric.ChildCreated) == 1
  assert metrics_fixture.value(samples, metric.ChildRejected) == 3
  assert metrics_fixture.samples(samples, metric.AgentCreation) == 4

  let peer =
    control.Peer(
      caller: harness.id,
      task: "work",
      name: "peer",
      model: "scripted/first",
      cwd: "",
      role: "",
      effort: None,
      tier: None,
      prompts: None,
      assistant_name: None,
    )
  let assert Error(_) =
    control.start(
      coordinator.call,
      control.Peer(..peer, model: "scripted/missing"),
    )
  assert metrics_fixture.value(samples, metric.PeerRejected) == 1
  let assert Ok(info) = control.start(coordinator.call, peer)
  let assert Ok(Nil) = control.close(coordinator.call, info.id)
  assert metrics_fixture.value(samples, metric.PeerCreated) == 1
  assert metrics_fixture.samples(samples, metric.AgentCreation) == 6

  // Both replies have the same diagnostic. Only a crashed handler left
  // the outcome unknown. This VM owns the test coordinator until exit.
  let assert Some(tables) = metrics.delivery()
  let assert Ok(_) =
    store_fixture.write(
      runtime.ledger(harness.host),
      "CREATE TRIGGER reject_task BEFORE INSERT ON mail BEGIN SELECT RAISE(ABORT, 'no letters'); END",
      [],
    )
  let after_commit =
    delivery.begin(tables, harness.id, delivery.Write(followup.Agents))
  let assert Error(_) =
    control.spawn(coordinator.call, control.Child(..child, name: "stranded"))
  let assert Some(_) = after_commit(False)
  let assert Some(_) =
    delivery.begin(tables, harness.id, delivery.Read(followup.Agents))(True)
  assert metrics_fixture.value(samples, metric.AgentsAfterCommit) == 1

  let create = fn() {
    let answer =
      delivery.begin(tables, harness.id, delivery.Write(followup.Agents))
    let assert Error("agents are unavailable; outcome unknown") =
      control.spawn(coordinator.call, child)
    let assert Some(_) = answer(False)
    let assert Some(_) =
      delivery.begin(tables, harness.id, delivery.Read(followup.Agents))(True)
    Nil
  }
  coordinator.register(fn(_) {
    Error("agents are unavailable; outcome unknown")
  })
  create()
  coordinator.register(fn(_) { panic as "failed coordinator" })
  create()
  let value = metrics_fixture.value(samples, _)
  assert value(metric.AgentsError) == 1
  assert value(metric.AgentsUnknown) == 1
  assert value(metric.DeliveryNext(followup.Agents, metric.Check, False)) == 2
}
