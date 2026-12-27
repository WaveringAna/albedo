//// Controlled interleaving tests for competing `runtime/admission`,
//// `runtime/kernels`, and `runtime/reload` settlements.
////
//// Defects: double terminal delivery when complete/cancel race on gate cell 1,
//// failure callback delivery after requester death (`on_cancel(..., False)`),
//// premature release of an anchored preparation slot before owned cleanup
//// settles (gate cell 2), zero or duplicate caller outcomes when the runtime
//// dies during registration, an older cleanup success clearing a newer
//// `FailedStop` fence, or disagreement between candidate ownership and
//// previous-kernel reconciliation when a reload apply worker dies. Sequential
//// model tests cannot place these competing processes at the same gate.

import albedo/assembly/composition/extensions
import albedo/assembly/composition/selection
import albedo/kernel/driver
import albedo/kernel/driver/owner as driver_owner
import albedo/kernel/kernel_link_fixture
import albedo/kernel/link
import albedo/runtime
import albedo/runtime/admission
import albedo/runtime/boot/kernels
import albedo/runtime/ownership_support
import albedo/runtime/state as runtime_state
import albedo/session/session_fixture
import albedo/support/scratch
import albedo_process
import albedo_process/atomic
import albedo_property
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/store
import albedo_sdk/tool
import albedo_sdk/worker
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import qcheck.{type Generator}

type FakeMessage {
  Submitted(admission.Ticket, FakeMessage)
  Cancelled(admission.Ticket)
  PrepareReq
  CleanupReq
  CallReq(reply: Subject(Result(Nil, String)))
}

type FakeHarness {
  FakeHarness(
    pool: admission.Pool,
    runtime: Pid,
    forwarded: Subject(admission.Ticket),
    cleanups: Subject(admission.Ticket),
    cancels: Subject(admission.Ticket),
  )
}

fn start_fake_harness(auto_complete_calls: Bool) -> FakeHarness {
  let forwarded = process.new_subject()
  let cleanups = process.new_subject()
  let cancels = process.new_subject()
  let ready = process.new_subject()
  let runtime =
    process.spawn_unlinked(fn() {
      let inbox = process.new_subject()
      process.send(ready, inbox)
      fake_loop(inbox, forwarded, cleanups, cancels, auto_complete_calls)
    })
  let assert Ok(inbox) = process.receive(ready, 5000)
  let pool = admission.start(inbox, Submitted, Cancelled)
  FakeHarness(pool:, runtime:, forwarded:, cleanups:, cancels:)
}

fn fake_loop(
  inbox: Subject(FakeMessage),
  forwarded: Subject(admission.Ticket),
  cleanups: Subject(admission.Ticket),
  cancels: Subject(admission.Ticket),
  auto_complete_calls: Bool,
) -> Nil {
  case process.receive_forever(inbox) {
    Submitted(ticket, PrepareReq) ->
      case auto_complete_calls {
        True ->
          admission.complete(ticket, fn() { process.send(forwarded, ticket) })
        False -> process.send(forwarded, ticket)
      }
    Submitted(ticket, CleanupReq) -> process.send(cleanups, ticket)
    Submitted(ticket, CallReq(reply)) -> {
      process.send(reply, Ok(Nil))
      admission.release(ticket)
    }
    Cancelled(ticket) -> {
      admission.release(ticket)
      process.send(cancels, ticket)
    }
    _ -> Nil
  }
  fake_loop(inbox, forwarded, cleanups, cancels, auto_complete_calls)
}

fn stop_fake_harness(harness: FakeHarness) -> Nil {
  let owner = admission.owner(harness.pool)
  process.kill(harness.runtime)
  ownership_support.await_down(harness.runtime)
  ownership_support.await_down(owner)
}

fn spawn_gated(
  ready: Subject(Subject(Nil)),
  action: fn() -> Nil,
) -> #(Pid, Subject(Nil)) {
  let pid =
    process.spawn_unlinked(fn() {
      let release = process.new_subject()
      process.send(ready, release)
      let assert Ok(Nil) = process.receive(release, 10_000)
      action()
    })
  let assert Ok(release) = process.receive(ready, 10_000)
  #(pid, release)
}

fn drain_messages(subject: Subject(a), acc: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(value) -> drain_messages(subject, [value, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}

fn stat(pool: admission.Pool, key: String) -> Int {
  let assert Ok(value) = dict.get(admission.stats(pool), key)
  value
}

// ---- 1. Complete / cancel / duplicate complete ----

type SettlementActor {
  CompleteA
  CancelActor
  CompleteB
}

type SettlementSchedule {
  Ordered(List(SettlementActor))
  SimultaneousThree
}

type SettlementOutcome {
  CompleteAOutcome
  CancelOutcome
  CompleteBOutcome
}

fn settlement_schedule_gen() -> Generator(SettlementSchedule) {
  use pick <- qcheck.map(qcheck.bounded_int(0, 7))
  case pick {
    0 -> Ordered([CompleteA, CancelActor, CompleteB])
    1 -> Ordered([CompleteA, CompleteB, CancelActor])
    2 -> Ordered([CancelActor, CompleteA, CompleteB])
    3 -> Ordered([CancelActor, CompleteB, CompleteA])
    4 -> Ordered([CompleteB, CompleteA, CancelActor])
    5 -> Ordered([CompleteB, CancelActor, CompleteA])
    _ -> SimultaneousThree
  }
}

fn spawn_settlement_actor(
  actor: SettlementActor,
  ticket: admission.Ticket,
  outcomes: Subject(SettlementOutcome),
) -> #(SettlementActor, Pid, Subject(Nil)) {
  let ready = process.new_subject()
  let #(pid, release) =
    spawn_gated(ready, fn() {
      case actor {
        CompleteA ->
          admission.complete(ticket, fn() {
            process.send(outcomes, CompleteAOutcome)
          })
        CancelActor -> admission.cancel(ticket)
        CompleteB ->
          admission.complete(ticket, fn() {
            process.send(outcomes, CompleteBOutcome)
          })
      }
    })
  #(actor, pid, release)
}

fn release_actor(
  spawned: List(#(SettlementActor, Pid, Subject(Nil))),
  target: SettlementActor,
) -> Nil {
  let assert Ok(#(_, pid, release)) =
    list.find(spawned, fn(entry) { entry.0 == target })
  process.send(release, Nil)
  ownership_support.await_down(pid)
}

pub fn complete_cancel_duplicate_complete_delivers_once_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use schedule <- albedo_property.run(24, settlement_schedule_gen())
  let harness = start_fake_harness(False)
  let outcomes = process.new_subject()
  use <- albedo_protect.finally(after: fn() { stop_fake_harness(harness) })
  let assert Ok(ticket) =
    admission.submit(
      harness.pool,
      admission.Preparation,
      "race-cell1",
      fn(_) { PrepareReq },
      fn(_) { process.send(outcomes, CancelOutcome) },
    )
  let assert Ok(forwarded) = process.receive(harness.forwarded, 10_000)
  assert forwarded == ticket
  let spawned =
    list.map([CompleteA, CancelActor, CompleteB], fn(actor) {
      spawn_settlement_actor(actor, ticket, outcomes)
    })
  use <- albedo_protect.finally(after: fn() {
    list.each(spawned, fn(entry) {
      process.kill(entry.1)
      ownership_support.await_down(entry.1)
    })
  })
  case schedule {
    Ordered(order) -> list.each(order, release_actor(spawned, _))
    SimultaneousThree -> {
      list.each(spawned, fn(entry) { process.send(entry.2, Nil) })
      list.each(spawned, fn(entry) { ownership_support.await_down(entry.1) })
    }
  }
  ownership_support.await_reserved(harness.pool, 0)
  let delivered = drain_messages(outcomes, [])
  assert list.length(delivered) == 1
    as "competing settlements must deliver exactly one outcome"
  case schedule {
    Ordered([CompleteA, ..]) -> {
      assert delivered == [CompleteAOutcome]
    }
    Ordered([CancelActor, ..]) -> {
      assert delivered == [CancelOutcome]
    }
    Ordered([CompleteB, ..]) -> {
      assert delivered == [CompleteBOutcome]
    }
    _ -> Nil
  }
  assert stat(harness.pool, "public_reserved") == 0
  assert !admission.live(ticket)
}

// ---- 2. Requester death vs completion ----

type DeathSchedule {
  KillFirst
  CompleteFirst
  SimultaneousDeath
}

type DeathOutcome {
  CompleteDelivered
  FailureDelivered
}

fn death_schedule_gen() -> Generator(DeathSchedule) {
  use pick <- qcheck.map(qcheck.bounded_int(0, 2))
  case pick {
    0 -> KillFirst
    1 -> CompleteFirst
    _ -> SimultaneousDeath
  }
}

pub fn requester_death_vs_completion_delivers_at_most_once_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use schedule <- albedo_property.run(24, death_schedule_gen())
  let harness = start_fake_harness(False)
  let outcomes = process.new_subject()
  use <- albedo_protect.finally(after: fn() { stop_fake_harness(harness) })
  let submitted = process.new_subject()
  let requester =
    process.spawn_unlinked(fn() {
      let hold = process.new_subject()
      let assert Ok(ticket) =
        admission.submit(
          harness.pool,
          admission.Preparation,
          "dead-req",
          fn(_) { PrepareReq },
          fn(_) { process.send(outcomes, FailureDelivered) },
        )
      process.send(submitted, ticket)
      process.receive_forever(hold)
    })
  use <- albedo_protect.finally(after: fn() {
    process.kill(requester)
    ownership_support.await_down(requester)
  })
  let assert Ok(ticket) = process.receive(submitted, 10_000)
  let assert Ok(forwarded) = process.receive(harness.forwarded, 10_000)
  assert forwarded == ticket
  let ready = process.new_subject()
  let #(killer, release_killer) =
    spawn_gated(ready, fn() {
      process.kill(requester)
      ownership_support.await_down(requester)
    })
  let #(completer, release_completer) =
    spawn_gated(ready, fn() {
      admission.complete(ticket, fn() {
        process.send(outcomes, CompleteDelivered)
      })
    })
  use <- albedo_protect.finally(after: fn() {
    process.kill(killer)
    process.kill(completer)
    ownership_support.await_down(killer)
    ownership_support.await_down(completer)
  })
  case schedule {
    KillFirst -> {
      process.send(release_killer, Nil)
      ownership_support.await_down(killer)
      let assert Ok(released) = process.receive(harness.cancels, 10_000)
      assert released == ticket
      process.send(release_completer, Nil)
      ownership_support.await_down(completer)
      assert drain_messages(outcomes, []) == []
        as "dead requester must suppress failure and block late completion"
    }
    CompleteFirst -> {
      process.send(release_completer, Nil)
      ownership_support.await_down(completer)
      process.send(release_killer, Nil)
      ownership_support.await_down(killer)
      ownership_support.await_reserved(harness.pool, 0)
      assert drain_messages(outcomes, []) == [CompleteDelivered]
    }
    SimultaneousDeath -> {
      process.send(release_killer, Nil)
      process.send(release_completer, Nil)
      ownership_support.await_down(killer)
      ownership_support.await_down(completer)
      ownership_support.await_reserved(harness.pool, 0)
      let delivered = drain_messages(outcomes, [])
      assert delivered == [] || delivered == [CompleteDelivered]
        as "requester death must never deliver failure or duplicate callbacks"
    }
  }
  assert stat(harness.pool, "public_reserved") == 0
}

// ---- 3. Cleanup required vs producer release ----

type AnchorSchedule {
  RequiredFirst
  ReleaseFirst
  SimultaneousAnchor
}

fn anchor_schedule_gen() -> Generator(#(AnchorSchedule, Bool)) {
  let schedule = {
    use pick <- qcheck.map(qcheck.bounded_int(0, 2))
    case pick {
      0 -> RequiredFirst
      1 -> ReleaseFirst
      _ -> SimultaneousAnchor
    }
  }
  qcheck.tuple2(schedule, qcheck.bool())
}

pub fn cleanup_required_vs_producer_release_preserves_anchor_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use #(schedule, use_cancel) <- albedo_property.run(24, anchor_schedule_gen())
  let harness = start_fake_harness(False)
  use <- albedo_protect.finally(after: fn() { stop_fake_harness(harness) })
  let assert Ok(ticket) =
    admission.submit(
      harness.pool,
      admission.Preparation,
      "anchor-race",
      fn(_) { PrepareReq },
      fn(_) { Nil },
    )
  let assert Ok(forwarded) = process.receive(harness.forwarded, 10_000)
  assert forwarded == ticket
  let ready = process.new_subject()
  let #(requirer, release_requirer) =
    spawn_gated(ready, fn() {
      admission.required(harness.pool, "anchor-race", admission.Reset, fn() {
        CleanupReq
      })
    })
  let #(producer, release_producer) =
    spawn_gated(ready, fn() {
      case use_cancel {
        True -> admission.cancel(ticket)
        False -> admission.complete(ticket, fn() { Nil })
      }
    })
  use <- albedo_protect.finally(after: fn() {
    process.kill(requirer)
    process.kill(producer)
    ownership_support.await_down(requirer)
    ownership_support.await_down(producer)
  })
  let await_producer_released = fn() {
    ownership_support.await_down(producer)
    case use_cancel {
      True -> {
        let assert Ok(released) = process.receive(harness.cancels, 10_000)
        assert released == ticket
      }
      False -> Nil
    }
  }
  case schedule {
    RequiredFirst -> {
      process.send(release_requirer, Nil)
      ownership_support.await_down(requirer)
      let assert Ok(cleanup) = process.receive(harness.cleanups, 10_000)
      assert stat(harness.pool, "owned_reserved") == 1
      assert stat(harness.pool, "cleanup_anchors") == 0
      process.send(release_producer, Nil)
      await_producer_released()
      ownership_support.await_cleanup_anchors(harness.pool, 1)
      assert stat(harness.pool, "public_reserved") == 1
      assert stat(harness.pool, "owned_reserved") == 1
      assert !admission.retained(ticket)
      admission.complete(cleanup, fn() { Nil })
      assert stat(harness.pool, "reserved") == 0
      assert stat(harness.pool, "cleanup_anchors") == 0
      assert stat(harness.pool, "public_reserved") == 0
      assert stat(harness.pool, "owned_reserved") == 0
    }
    ReleaseFirst -> {
      process.send(release_producer, Nil)
      await_producer_released()
      assert stat(harness.pool, "reserved") == 0
      process.send(release_requirer, Nil)
      ownership_support.await_down(requirer)
      assert stat(harness.pool, "reserved") == 0
      assert stat(harness.pool, "owned_reserved") == 0
      assert stat(harness.pool, "cleanup_anchors") == 0
    }
    SimultaneousAnchor -> {
      process.send(release_requirer, Nil)
      process.send(release_producer, Nil)
      ownership_support.await_down(requirer)
      await_producer_released()
      let owned = stat(harness.pool, "owned_reserved")
      let anchors = stat(harness.pool, "cleanup_anchors")
      let public_reserved = stat(harness.pool, "public_reserved")
      assert owned == anchors && public_reserved == anchors
        as "anchor and owned cleanup must agree after simultaneous release"
      case owned {
        1 -> {
          assert !admission.retained(ticket)
          let assert Ok(cleanup) = process.receive(harness.cleanups, 10_000)
          admission.complete(cleanup, fn() { Nil })
          assert stat(harness.pool, "reserved") == 0
        }
        0 -> {
          assert stat(harness.pool, "reserved") == 0
        }
        _ -> panic as "unexpected owned count"
      }
    }
  }
}

// ---- 4. Runtime death vs registration ----

type RuntimeDeathSchedule {
  KillBeforeCallers
  SimultaneousRuntimeDeath
  SuspendThenKill
}

fn runtime_death_schedule_gen() -> Generator(RuntimeDeathSchedule) {
  use pick <- qcheck.map(qcheck.bounded_int(0, 2))
  case pick {
    0 -> KillBeforeCallers
    1 -> SimultaneousRuntimeDeath
    _ -> SuspendThenKill
  }
}

fn spawn_submit_caller(
  pool: admission.Pool,
  owner: Pid,
  id: Int,
  ready: Subject(Subject(Nil)),
  reports: Subject(#(Int, Int)),
) -> #(Pid, Subject(Nil)) {
  spawn_gated(ready, fn() {
    let outcomes = process.new_subject()
    let submitted =
      admission.submit(
        pool,
        admission.Preparation,
        "death-" <> int.to_string(id),
        fn(_) { PrepareReq },
        fn(_) { process.send(outcomes, Error("failed")) },
      )
    case submitted {
      Error(_) -> process.send(outcomes, Error("refused"))
      Ok(_) -> Nil
    }
    // Wait for owner teardown or completion to collect every wrapper outcome.
    let owner_watch = process.monitor(owner)
    let first =
      process.new_selector()
      |> process.select_map(outcomes, Ok)
      |> process.select_specific_monitor(owner_watch, fn(_) { Error(Nil) })
      |> process.selector_receive(10_000)
    let count = case first {
      Ok(Ok(_)) -> {
        ownership_support.await_down(owner)
        1 + list.length(drain_messages(outcomes, []))
      }
      Ok(Error(Nil)) -> {
        // Owner exited; wait for any in-flight callback from finish_owner.
        let arrived = case process.receive(outcomes, 5000) {
          Ok(_) -> 1
          Error(Nil) -> 0
        }
        arrived + list.length(drain_messages(outcomes, []))
      }
      Error(Nil) -> 0
    }
    process.send(reports, #(id, count))
  })
}

fn spawn_call_caller(
  pool: admission.Pool,
  owner: Pid,
  id: Int,
  ready: Subject(Subject(Nil)),
  reports: Subject(#(Int, Int)),
) -> #(Pid, Subject(Nil)) {
  spawn_gated(ready, fn() {
    let _answer =
      admission.call(
        pool,
        admission.Observation,
        "call-" <> int.to_string(id),
        CallReq,
        5000,
        Error,
      )
    ownership_support.await_down(owner)
    process.send(reports, #(id, 1))
  })
}

pub fn runtime_death_during_registration_gives_each_caller_one_outcome_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use schedule <- albedo_property.run(18, runtime_death_schedule_gen())
  let harness = start_fake_harness(False)
  let owner = admission.owner(harness.pool)
  use <- albedo_protect.finally(after: fn() { stop_fake_harness(harness) })
  let ready = process.new_subject()
  let reports = process.new_subject()
  let callers =
    int.range(0, 8, [], fn(acc, id) {
      let spawned = case id % 2 == 0 {
        True -> spawn_submit_caller(harness.pool, owner, id, ready, reports)
        False -> spawn_call_caller(harness.pool, owner, id, ready, reports)
      }
      [spawned, ..acc]
    })
  let #(killer, release_killer) =
    spawn_gated(ready, fn() {
      process.kill(harness.runtime)
      ownership_support.await_down(harness.runtime)
    })
  use <- albedo_protect.finally(after: fn() {
    process.kill(killer)
    ownership_support.await_down(killer)
    list.each(callers, fn(entry) {
      process.kill(entry.0)
      ownership_support.await_down(entry.0)
    })
  })
  case schedule {
    KillBeforeCallers -> {
      process.send(release_killer, Nil)
      ownership_support.await_down(killer)
      ownership_support.await_down(owner)
      list.each(callers, fn(entry) { process.send(entry.1, Nil) })
    }
    SimultaneousRuntimeDeath -> {
      list.each(callers, fn(entry) { process.send(entry.1, Nil) })
      process.send(release_killer, Nil)
    }
    SuspendThenKill -> {
      ownership_support.suspend(harness.runtime)
      list.each(callers, fn(entry) { process.send(entry.1, Nil) })
      process.send(release_killer, Nil)
    }
  }
  ownership_support.await_down(killer)
  ownership_support.await_down(owner)
  list.each(callers, fn(entry) { ownership_support.await_down(entry.0) })
  list.each(callers, fn(_) {
    let assert Ok(#(_id, count)) = process.receive(reports, 10_000)
    assert count == 1 as "every live caller must receive exactly one outcome"
  })
  assert process.receive(reports, 0) == Error(Nil)
}

// ---- 5. Old cleanup success vs newer failed stop ----

type StopFenceSchedule {
  NewFailsBeforeOldSucceeds
  OldSucceedsBeforeNewFails
  SimultaneousStops
}

fn stop_fence_gen() -> Generator(#(StopFenceSchedule, Bool)) {
  let schedule = {
    use pick <- qcheck.map(qcheck.bounded_int(0, 2))
    case pick {
      0 -> NewFailsBeforeOldSucceeds
      1 -> OldSucceedsBeforeNewFails
      _ -> SimultaneousStops
    }
  }
  qcheck.tuple2(schedule, qcheck.bool())
}

fn start_empty_runtime() -> runtime.Runtime {
  let reply = process.new_subject()
  process.spawn_unlinked(fn() {
    let assert Ok(host) =
      runtime.start_with_options(
        ":memory:",
        extensions.Config([], []),
        runtime.Options(..runtime.default_options(), spares: 0),
      )
    session_fixture.initialise(host)
    let assert Ok(_) = store.query(runtime.ledger(host), link.apply)
    process.send(reply, host)
  })
  let assert Ok(host) = process.receive(reply, 10_000)
  host
}

pub fn old_cleanup_success_keeps_newer_failed_stop_fenced_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let host = start_empty_runtime()
  let assert Ok(runtime_pid) = process.subject_owner(host.subject)
  let owner = admission.owner(host.admission)
  use <- albedo_protect.finally(after: fn() {
    process.kill(runtime_pid)
    ownership_support.await_down(runtime_pid)
    ownership_support.await_down(owner)
  })
  let base_state = ownership_support.runtime_state(runtime_pid)
  use #(schedule, old_is_reset) <- albedo_property.run(18, stop_fence_gen())
  let id =
    "fence-"
    <> int.to_string(albedo_process.unique_monotonic_positive_integer())
  let credit_a = reference.new()
  let credit_b = reference.new()
  let reset_a_reply = process.new_subject()
  let permit_b = atomic.new_unsigned(1)
  let attempts_b = process.new_subject()
  let cleanup_b = fn() {
    process.send(attempts_b, Nil)
    case atomic.get(permit_b, 1) {
      1 -> Ok(Nil)
      _ -> Error("newer cleanup has not confirmed termination")
    }
  }
  let state = case old_is_reset {
    True ->
      kernels.begin_stop(
        base_state,
        id,
        runtime_state.ResetKernel(reset_a_reply),
      )
    False -> {
      assert admission.reserve_generation(host.admission, id, credit_a)
      kernels.retire_generation(base_state, id, credit_a, fn() { Ok(Nil) })
    }
  }
  assert admission.reserve_generation(host.admission, id, credit_b)
  let state = kernels.retire_generation(state, id, credit_b, cleanup_b)
  let assert [
    runtime_state.StopKernel(_, gen_a, run_a),
    runtime_state.StopKernel(_, gen_b, run_b),
  ] = state.waiting
  let state = runtime_state.State(..state, waiting: [])
  let ready = process.new_subject()
  let results = process.new_subject()
  let #(worker_a, release_a) =
    spawn_gated(ready, fn() { process.send(results, #(gen_a, run_a())) })
  let #(worker_b, release_b) =
    spawn_gated(ready, fn() { process.send(results, #(gen_b, run_b())) })
  use <- albedo_protect.finally(after: fn() {
    process.kill(worker_a)
    process.kill(worker_b)
    ownership_support.await_down(worker_a)
    ownership_support.await_down(worker_b)
    admission.release_generation(host.admission, credit_a)
    admission.release_generation(host.admission, credit_b)
  })
  let state = case schedule {
    NewFailsBeforeOldSucceeds -> {
      process.send(release_b, Nil)
      let assert Ok(#(g1, r1)) = process.receive(results, 10_000)
      assert g1 == gen_b
      let state = kernels.stopped(state, id, g1, r1)
      process.send(release_a, Nil)
      let assert Ok(#(g2, r2)) = process.receive(results, 10_000)
      assert g2 == gen_a
      kernels.stopped(state, id, g2, r2)
    }
    OldSucceedsBeforeNewFails -> {
      process.send(release_a, Nil)
      let assert Ok(#(g1, r1)) = process.receive(results, 10_000)
      assert g1 == gen_a
      let state = kernels.stopped(state, id, g1, r1)
      process.send(release_b, Nil)
      let assert Ok(#(g2, r2)) = process.receive(results, 10_000)
      assert g2 == gen_b
      kernels.stopped(state, id, g2, r2)
    }
    SimultaneousStops -> {
      process.send(release_a, Nil)
      process.send(release_b, Nil)
      let assert Ok(#(g1, r1)) = process.receive(results, 10_000)
      let assert Ok(#(g2, r2)) = process.receive(results, 10_000)
      state
      |> kernels.stopped(id, g1, r1)
      |> kernels.stopped(id, g2, r2)
    }
  }
  ownership_support.await_down(worker_a)
  ownership_support.await_down(worker_b)
  case old_is_reset {
    True -> {
      let assert Ok(Nil) = process.receive(reset_a_reply, 5000)
      Nil
    }
    False -> Nil
  }
  // Regardless of arrival order, newer failure B remains fenced and holds credit_b.
  assert runtime_state.stop_failure(state, id) |> option.is_some
    as "older cleanup success must not clear newer failed stop fence"
  assert stat(host.admission, "cleanup_credits") == 1
    as "newer failed stop credit must remain held"
  // Explicit reconciling stop enqueued after failure B clears both fence and credit.
  let retry_reply = process.new_subject()
  let state =
    kernels.begin_stop(state, id, runtime_state.ResetKernel(retry_reply))
  let assert [runtime_state.StopKernel(_, retry_gen, retry_run)] = state.waiting
  atomic.put(permit_b, 1, 1)
  let assert Ok(Nil) = retry_run()
  let state =
    kernels.stopped(
      runtime_state.State(..state, waiting: []),
      id,
      retry_gen,
      Ok(Nil),
    )
  assert runtime_state.stop_failure(state, id) == None
  assert stat(host.admission, "cleanup_credits") == 0
  let assert Ok(Nil) = process.receive(retry_reply, 5000)
  let assert Ok(Nil) = process.receive(attempts_b, 5000)
  let assert Ok(Nil) = process.receive(attempts_b, 5000)
  assert process.receive(attempts_b, 0) == Error(Nil)
}

// ---- 6. Reload worker death vs settlement ----

type ReloadSchedule {
  KillBeforeRebind
  SettleBeforeKill
  SimultaneousReloadRace
}

type ReloadNote {
  OwnedStarted(label: String, resource: Pid)
}

fn reload_schedule_gen() -> Generator(ReloadSchedule) {
  use pick <- qcheck.map(qcheck.bounded_int(0, 2))
  case pick {
    0 -> KillBeforeRebind
    1 -> SettleBeforeKill
    _ -> SimultaneousReloadRace
  }
}

fn owned_ext(label: String, notes: Subject(ReloadNote)) -> extension.Extension {
  extension.Extension(
    label,
    "owned extension for reload interleaving",
    [],
    [
      extension.OwnedManagedPlugin(fn(preparation) {
        use started <- result.map(
          worker.start(preparation.owner, serve_worker, 5000)
          |> result.replace_error("owned worker did not start"),
        )
        let assert Ok(resource) = process.subject_owner(started.inbox)
        process.send(notes, OwnedStarted(label, resource))
        Some(extension.owned(
          extension.Managed(..extension.empty(), tools: [
            tool.text(
              label,
              "answers",
              False,
              [],
              [],
              decode.success(Nil),
              "usage",
              fn(_, _) { Ok("ok") },
            ),
          ]),
          started.adopt,
          started.close,
        ))
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn serve_worker(running: worker.Running(Nil)) -> Nil {
  case worker.receive(running) {
    Ok(_) -> serve_worker(running)
    Error(Nil) -> Nil
  }
}

fn fake_kernel_opener(booted: Subject(Pid)) -> runtime_state.KernelOpener {
  fn(owner, id, cached, _spare) {
    let kernel =
      process.spawn_unlinked(fn() {
        driver_owner.serve(driver.detached(
          process.self(),
          link.Link(..kernel_link_fixture.new(), persist: fn(_, _, _, _) {
            Ok(Nil)
          }),
          fn(_, _) { "{}" },
          "reload-fake",
        ))
      })
    // Wait for the owner to enter its loop before the tests suspend it.
    let _ = driver.job_count(kernel)
    process.send(booted, kernel)
    Ok(kernels.session_over(
      owner,
      id,
      cached,
      kernel,
      runtime_state.Fresh([], None, False, None),
    ))
  }
}

pub fn reload_worker_death_and_settlement_agree_on_ownership_test_() -> albedo_property.Timed {
  use <- albedo_property.within(180)
  let workspace = scratch.directory("runtime-reload-race-")
  let notes = process.new_subject()
  let booted = process.new_subject()
  let assert Ok(host) =
    runtime.start_with_options(
      ":memory:",
      extensions.Config(
        [owned_ext("owned-a", notes), owned_ext("owned-b", notes)],
        ["owned-a"],
      ),
      runtime.Options(
        ..runtime.default_options(),
        open_kernel: fake_kernel_opener(booted),
        spares: 0,
      ),
    )
  session_fixture.initialise(host)
  let assert Ok(runtime_pid) = process.subject_owner(host.subject)
  let owner = admission.owner(host.admission)
  use <- albedo_protect.finally(after: fn() {
    let _ = albedo_protect.rescue(fn() { runtime.stop(host) })
    process.kill(runtime_pid)
    ownership_support.await_down(runtime_pid)
    ownership_support.await_down(owner)
    scratch.cleanup(workspace)
  })
  use schedule <- albedo_property.run(12, reload_schedule_gen())
  run_reload_interleaving(host, workspace, notes, booted, schedule)
}

fn run_reload_interleaving(
  host: runtime.Runtime,
  workspace: String,
  notes: Subject(ReloadNote),
  booted: Subject(Pid),
  schedule: ReloadSchedule,
) -> Nil {
  let id =
    "reload-race-"
    <> int.to_string(albedo_process.unique_monotonic_positive_integer())
  session_fixture.create(host, id, workspace)
  let assert Ok(session) = runtime.open_session(host, id, workspace)
  let assert Ok(OwnedStarted("owned-a", loaded_resource)) =
    process.receive(notes, 10_000)
  let assert Ok(kernel) = process.receive(booted, 10_000)
  assert kernel == ownership_support.kernel_pid(session)
  // Erlang requires the process that suspended a pid to be the one that
  // resumes it, so one gated actor owns both suspend and resume.
  let suspended = process.new_subject()
  let resumer =
    process.spawn_unlinked(fn() {
      let release = process.new_subject()
      ownership_support.suspend(kernel)
      process.send(suspended, release)
      let assert Ok(Nil) = process.receive(release, 15_000)
      ownership_support.resume(kernel)
    })
  let assert Ok(release_resumer) = process.receive(suspended, 10_000)
  let reply = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      process.send(
        reply,
        runtime.apply_change(
          host,
          id,
          workspace,
          selection.SetSession("owned-b", True),
        ),
      )
    })
  let assert Ok(OwnedStarted("owned-a", candidate_a)) =
    process.receive(notes, 10_000)
  let assert Ok(OwnedStarted("owned-b", candidate_b)) =
    process.receive(notes, 10_000)
  let apply_worker = ownership_support.rebind_caller(kernel)
  let ready = process.new_subject()
  let #(killer, release_killer) =
    spawn_gated(ready, fn() { process.kill(apply_worker) })
  use <- albedo_protect.finally(after: fn() {
    process.kill(resumer)
    process.kill(killer)
    process.kill(caller)
    ownership_support.await_down(resumer)
    ownership_support.await_down(killer)
    ownership_support.await_down(caller)
    runtime.forget_session(host, id)
    ownership_support.await_down(loaded_resource)
    ownership_support.await_down(candidate_a)
    ownership_support.await_down(candidate_b)
    ownership_support.await_down(kernel)
  })
  let application = case schedule {
    KillBeforeRebind -> {
      process.send(release_killer, Nil)
      ownership_support.await_down(killer)
      ownership_support.await_down(apply_worker)
      let assert Ok(runtime_state.ApplyFailed(None, _) as outcome) =
        process.receive(reply, 15_000)
      ownership_support.await_cleanup_credits(host.admission, 1)
      process.send(release_resumer, Nil)
      ownership_support.await_down(resumer)
      outcome
    }
    SettleBeforeKill -> {
      process.send(release_resumer, Nil)
      ownership_support.await_down(resumer)
      let assert Ok(runtime_state.Applied(Some(_), _, _, _) as outcome) =
        process.receive(reply, 15_000)
      process.send(release_killer, Nil)
      ownership_support.await_down(killer)
      outcome
    }
    SimultaneousReloadRace -> {
      process.send(release_resumer, Nil)
      process.send(release_killer, Nil)
      ownership_support.await_down(resumer)
      ownership_support.await_down(killer)
      let assert Ok(outcome) = process.receive(reply, 15_000)
      outcome
    }
  }
  ownership_support.await_down(apply_worker)
  ownership_support.await_down(caller)
  ownership_support.await_down(loaded_resource)
  ownership_support.await_cleanup_credits(host.admission, 0)
  assert process.is_alive(candidate_a)
  assert process.is_alive(candidate_b)
  let assert Ok(loaded) = runtime.observe_loaded(host, id, waiting: 5000)
  case application {
    runtime_state.Applied(Some(rebound), _, _, _) -> {
      assert process.is_alive(kernel)
      assert ownership_support.kernel_pid(rebound) == kernel
      assert option.is_some(loaded.kernel)
    }
    runtime_state.ApplyFailed(None, _) -> {
      ownership_support.await_down(kernel)
      assert loaded.kernel == None
    }
    _ -> panic as "reload outcome disagreed with candidate and kernel ownership"
  }
  let assert Ok(prepared) = runtime.prepare_session(host, id, workspace)
  let tool_names = list.map(runtime.tools(prepared), fn(item) { item.name })
  assert tool_names == ["python", "owned-a", "owned-b"]
  assert process.receive(notes, 0) == Error(Nil)
}
