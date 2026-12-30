//// The ssh probe cache (robot-docs/workspaces.md): a ready answer is reused,
//// a failure too for a few seconds, except that `reach`, which a relay to
//// another daemon uses, probes again rather than answer a cached failure.
//// Callers asking while a probe runs join it. A defect re-probes a ready
//// host on every call, keeps refusing a host that came back, or starts a
//// probe per caller. A fake prober stands in for `albedo_ssh.py` and counts
//// the probes, which the end-to-end tests could not see.

import albedo/workspace/ssh
import albedo_property
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/otp/actor
import gleam/result
import qcheck.{type Generator}

type Op {
  /// The host starts answering, or stops.
  SetUp(target: String, up: Bool)
  Ready(target: String)
  Reach(target: String)
}

type Hosts {
  Get(target: String, reply: Subject(Bool))
  Set(target: String, up: Bool)
  Count(reply: Subject(Int))
}

/// What the cache holds for each host: whether the cached answer was ready.
type Model {
  Model(up: Dict(String, Bool), cached: Dict(String, Bool), probes: Int)
}

pub fn answers_and_probes_follow_the_cache_model_test() -> Nil {
  use ops <- albedo_property.run(
    200,
    qcheck.generic_list(op(), qcheck.bounded_int(1, 20)),
  )
  let hosts = start_hosts()
  let cache = ssh.start_cache(prober(hosts))
  let _ =
    list.fold(ops, Model(dict.new(), dict.new(), 0), fn(model, op) {
      let model = step(cache, hosts, model, op)
      assert process.call(hosts, 1000, Count) == model.probes
      model
    })
  Nil
}

fn step(
  cache: ssh.Cache,
  hosts: Subject(Hosts),
  model: Model,
  op: Op,
) -> Model {
  case op {
    SetUp(target:, up:) -> {
      process.send(hosts, Set(target, up))
      Model(..model, up: dict.insert(model.up, target, up))
    }
    Ready(target:) -> {
      let #(model, ready) = case dict.get(model.cached, target) {
        Ok(ready) -> #(model, ready)
        Error(Nil) -> probed(model, target)
      }
      assert result.is_ok(ssh.ready_in(cache, target, 5000)) == ready
      model
    }
    Reach(target:) -> {
      let #(model, ready) = case dict.get(model.cached, target) {
        Ok(True) -> #(model, True)
        _ -> probed(model, target)
      }
      assert result.is_ok(ssh.reach_in(cache, target, 5000)) == ready
      model
    }
  }
}

/// A probe now: the host as it is, cached, and counted.
fn probed(model: Model, target: String) -> #(Model, Bool) {
  let up = dict.get(model.up, target) |> result.unwrap(False)
  #(
    Model(
      ..model,
      cached: dict.insert(model.cached, target, up),
      probes: model.probes + 1,
    ),
    up,
  )
}

/// Two callers asking about a host whose probe is still running share it.
pub fn callers_join_a_running_probe_test() -> Nil {
  // Each probe hands the test a subject and waits for it to be released.
  let started = process.new_subject()
  let cache =
    ssh.start_cache(fn(target, _step) {
      let release = process.new_subject()
      process.send(started, #(target, release))
      let _ = process.receive(release, 5000)
      ready_answer()
    })
  let done = process.new_subject()
  list.each([1, 2], fn(_) {
    process.spawn(fn() {
      process.send(done, ssh.reach_in(cache, "box", 5000) |> result.is_ok)
    })
  })
  let assert Ok(#("box", release)) = process.receive(started, 5000)
  // Both callers are waiting; a second probe would announce itself here.
  assert process.receive(started, 100) == Error(Nil)
  process.send(release, Nil)
  assert process.receive(done, 5000) == Ok(True)
  assert process.receive(done, 5000) == Ok(True)
  assert process.receive(started, 100) == Error(Nil)
}

fn prober(hosts: Subject(Hosts)) -> ssh.Prober {
  fn(target, _step) {
    case process.call(hosts, 1000, Get(target, _)) {
      True -> ready_answer()
      False ->
        "{\"state\":\"unreachable\",\"detail\":\"ssh: connect to host "
        <> target
        <> ": Connection refused\"}"
    }
  }
}

fn ready_answer() -> String {
  "{\"state\":\"ready\",\"host\":\"box\",\"os\":\"linux\",\"arch\":\"x86_64\",\"home\":\"/home/u\",\"cpus\":2,\"argv\":[\"ssh\",\"box\"],\"bridge\":\"b\",\"signal\":\"s\",\"remove\":\"r\",\"gather\":\"g\",\"relay\":\"albedo relay\",\"promote\":\"p\"}"
}

/// The hosts' state the fake prober reads, and how many probes ran.
fn start_hosts() -> Subject(Hosts) {
  let assert Ok(actor.Started(data:, ..)) =
    actor.new(#(dict.new(), 0))
    |> actor.on_message(fn(state: #(Dict(String, Bool), Int), message) {
      let #(up, count) = state
      case message {
        Get(target, reply) -> {
          process.send(reply, dict.get(up, target) |> result.unwrap(False))
          actor.continue(#(up, count + 1))
        }
        Set(target, value) ->
          actor.continue(#(dict.insert(up, target, value), count))
        Count(reply) -> {
          process.send(reply, count)
          actor.continue(state)
        }
      }
    })
    |> actor.start
  data
}

fn op() -> Generator(Op) {
  let target = qcheck.from_generators(qcheck.return("a"), [qcheck.return("b")])
  qcheck.from_weighted_generators(
    #(2, qcheck.map2(target, qcheck.bool(), SetUp)),
    [
      #(3, qcheck.map(target, Ready)),
      #(3, qcheck.map(target, Reach)),
    ],
  )
}
