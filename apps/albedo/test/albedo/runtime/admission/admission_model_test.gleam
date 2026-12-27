//// Reference model for `runtime/admission` cleanup credit conservation,
//// unknown-credit fencing, ticket terminal outcomes, and anchored cleanup
//// reservations.
////
//// Defects: a cleanup credit leak or double release, releasing an unknown
//// generation restoring capacity, a duplicate reserve consuming a second
//// credit or failing at saturation, a ticket delivering more than one
//// terminal outcome, or a cleanup anchor leaking or freeing its slot before
//// dependent owned cleanups settle. Pure unit tests cannot cover these
//// interactions across the real ETS compare-and-swap table, `atomics` gates,
//// and `admission_owner` forwarding loop.

import albedo/runtime/admission
import albedo_property
import albedo_protect
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import gleam/string
import qcheck.{type Generator}

const credit_slots = 64

const near_capacity_prefix = 61

type FakeMessage {
  Submitted(admission.Ticket, FakeMessage)
  Cancelled(admission.Ticket)
  PrepareRequest
  CleanupRequest(session: Int, kind: admission.Cleanup)
}

type RuntimeEvent {
  RequestForwarded(admission.Ticket)
  CleanupForwarded(
    session: Int,
    kind: admission.Cleanup,
    ticket: admission.Ticket,
  )
  CancelReleased(admission.Ticket)
}

type TerminalOutcome {
  DeliveredOutcome
  CancelledOutcome
}

type Op {
  Reserve(slot: Int)
  DuplicateReserve(pick: Int)
  Release(slot: Int)
  ReleaseUnknown(pick: Int)
  MarkUnknown(slot: Int)
  Submit(session: Int)
  RequestCleanup(session: Int, kind: admission.Cleanup)
  Complete(pick: Int)
  Cancel(pick: Int)
  SettleCleanup(pick: Int)
}

type CleanupRecord {
  CleanupRecord(
    ticket_id: Int,
    session: Int,
    kind: admission.Cleanup,
    ticket: admission.Ticket,
  )
}

type Model {
  Model(
    gens: Dict(Int, Reference),
    normal_generations: Set(Int),
    unknown_generations: Set(Int),
    cleanup_refused: Int,
    next_ticket_id: Int,
    all_tickets: Dict(Int, admission.Ticket),
    live_tickets: Dict(Int, admission.Ticket),
    terminal_outcomes: Dict(Int, TerminalOutcome),
    latest_epoch: Dict(Int, Int),
    anchored_kinds: Dict(Int, Set(admission.Cleanup)),
    cleanup_anchors: Set(Int),
    active_cleanups: List(CleanupRecord),
    cancelled_count: Int,
    completed_count: Int,
    refused_count: Int,
  )
}

type Harness {
  Harness(
    pool: admission.Pool,
    runtime: Pid,
    events: Subject(RuntimeEvent),
    outcomes: Subject(#(Int, TerminalOutcome)),
  )
}

fn empty_model() -> Model {
  Model(
    gens: dict.new(),
    normal_generations: set.new(),
    unknown_generations: set.new(),
    cleanup_refused: 0,
    next_ticket_id: 0,
    all_tickets: dict.new(),
    live_tickets: dict.new(),
    terminal_outcomes: dict.new(),
    latest_epoch: dict.new(),
    anchored_kinds: dict.new(),
    cleanup_anchors: set.new(),
    active_cleanups: [],
    cancelled_count: 0,
    completed_count: 0,
    refused_count: 0,
  )
}

fn start_harness() -> Harness {
  let events = process.new_subject()
  let outcomes = process.new_subject()
  let ready = process.new_subject()
  let runtime =
    process.spawn_unlinked(fn() {
      let inbox = process.new_subject()
      process.send(ready, inbox)
      fake_runtime_loop(inbox, events)
    })
  let assert Ok(inbox) = process.receive(ready, 5000)
  let pool = admission.start(inbox, Submitted, Cancelled)
  Harness(pool:, runtime:, events:, outcomes:)
}

fn fake_runtime_loop(
  inbox: Subject(FakeMessage),
  events: Subject(RuntimeEvent),
) -> Nil {
  case process.receive_forever(inbox) {
    Submitted(ticket, PrepareRequest) ->
      process.send(events, RequestForwarded(ticket))
    Submitted(ticket, CleanupRequest(session:, kind:)) ->
      process.send(events, CleanupForwarded(session:, kind:, ticket:))
    Cancelled(ticket) -> {
      admission.release(ticket)
      process.send(events, CancelReleased(ticket))
    }
    _ -> Nil
  }
  fake_runtime_loop(inbox, events)
}

fn stop_harness(harness: Harness) -> Nil {
  let owner = admission.owner(harness.pool)
  process.kill(harness.runtime)
  await_down(harness.runtime)
  await_down(owner)
}

fn await_down(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(10_000)
    as "fixture process did not exit on teardown"
  Nil
}

fn cleanup_kind_gen() -> Generator(admission.Cleanup) {
  use flag <- qcheck.map(qcheck.bool())
  case flag {
    True -> admission.Reset
    False -> admission.Forget
  }
}

fn ops_generator() -> Generator(#(Bool, List(Op))) {
  let slot = qcheck.bounded_int(0, 7)
  let session = qcheck.bounded_int(0, 2)
  let pick = qcheck.bounded_int(0, 31)
  let choices = [
    #(4, qcheck.map(slot, Reserve)),
    #(2, qcheck.map(pick, DuplicateReserve)),
    #(3, qcheck.map(slot, Release)),
    #(2, qcheck.map(pick, ReleaseUnknown)),
    #(2, qcheck.map(slot, MarkUnknown)),
    #(4, qcheck.map(session, Submit)),
    #(
      3,
      qcheck.map2(session, cleanup_kind_gen(), fn(s, k) { RequestCleanup(s, k) }),
    ),
    #(3, qcheck.map(pick, Complete)),
    #(3, qcheck.map(pick, Cancel)),
    #(3, qcheck.map(pick, SettleCleanup)),
  ]
  qcheck.tuple2(qcheck.bool(), albedo_property.sequence(choices, 4, 24))
}

fn gen_ref(model: Model, slot: Int) -> #(Model, Reference) {
  case dict.get(model.gens, slot) {
    Ok(ref) -> #(model, ref)
    Error(Nil) -> {
      let ref = reference.new()
      #(Model(..model, gens: dict.insert(model.gens, slot, ref)), ref)
    }
  }
}

fn pick_at(items: List(a), pick: Int) -> Option(a) {
  case items {
    [] -> None
    _ -> {
      let index = pick % list.length(items)
      list.drop(items, index) |> list.first |> option.from_result
    }
  }
}

fn apply_op(harness: Harness, model: Model, op: Op) -> Model {
  case op {
    Reserve(slot) -> step_reserve(harness, model, slot)
    DuplicateReserve(pick) -> step_duplicate_reserve(harness, model, pick)
    Release(slot) -> step_release(harness, model, slot)
    ReleaseUnknown(pick) -> step_release_unknown(harness, model, pick)
    MarkUnknown(slot) -> step_mark_unknown(harness, model, slot)
    Submit(session) -> step_submit(harness, model, session)
    RequestCleanup(session, kind) ->
      step_request_cleanup(harness, model, session, kind)
    Complete(pick) -> step_complete(harness, model, pick)
    Cancel(pick) -> step_cancel(harness, model, pick)
    SettleCleanup(pick) -> step_settle_cleanup(model, pick)
  }
}

fn step_reserve(harness: Harness, model: Model, slot: Int) -> Model {
  let #(model, ref) = gen_ref(model, slot)
  let already_held =
    set.contains(model.normal_generations, slot)
    || set.contains(model.unknown_generations, slot)
  let held_total =
    set.size(model.normal_generations) + set.size(model.unknown_generations)
  let reserved =
    admission.reserve_generation(
      harness.pool,
      "gen-" <> int.to_string(slot),
      ref,
    )
  case already_held {
    True -> {
      assert reserved as "duplicate reserve of held generation must succeed"
      model
    }
    False if held_total < credit_slots -> {
      assert reserved as "reserve below capacity must succeed"
      Model(
        ..model,
        normal_generations: set.insert(model.normal_generations, slot),
      )
    }
    False -> {
      assert !reserved as "reserve at credit saturation must be refused"
      Model(..model, cleanup_refused: model.cleanup_refused + 1)
    }
  }
}

fn step_duplicate_reserve(harness: Harness, model: Model, pick: Int) -> Model {
  let held =
    list.append(
      set.to_list(model.normal_generations),
      set.to_list(model.unknown_generations),
    )
  case pick_at(held, pick) {
    Some(slot) -> step_reserve(harness, model, slot)
    None -> step_reserve(harness, model, pick % 8)
  }
}

fn step_release(harness: Harness, model: Model, slot: Int) -> Model {
  let #(model, ref) = gen_ref(model, slot)
  admission.release_generation(harness.pool, ref)
  case set.contains(model.normal_generations, slot) {
    True ->
      Model(
        ..model,
        normal_generations: set.delete(model.normal_generations, slot),
      )
    False -> model
  }
}

fn step_release_unknown(harness: Harness, model: Model, pick: Int) -> Model {
  case pick_at(set.to_list(model.unknown_generations), pick) {
    Some(slot) -> step_release(harness, model, slot)
    None -> step_release(harness, model, pick % 8)
  }
}

fn step_mark_unknown(harness: Harness, model: Model, slot: Int) -> Model {
  let #(model, ref) = gen_ref(model, slot)
  admission.unknown_generation(harness.pool, ref)
  case set.contains(model.normal_generations, slot) {
    True ->
      Model(
        ..model,
        normal_generations: set.delete(model.normal_generations, slot),
        unknown_generations: set.insert(model.unknown_generations, slot),
      )
    False -> model
  }
}

fn step_submit(harness: Harness, model: Model, session: Int) -> Model {
  let ticket_id = model.next_ticket_id
  let public_count =
    dict.size(model.live_tickets) + set.size(model.cleanup_anchors)
  let outcome =
    admission.submit(
      harness.pool,
      admission.Preparation,
      "session-" <> int.to_string(session),
      fn(_) { PrepareRequest },
      fn(_) { process.send(harness.outcomes, #(ticket_id, CancelledOutcome)) },
    )
  case public_count < credit_slots {
    False -> {
      assert outcome == Error(admission.Overloaded)
      Model(..model, refused_count: model.refused_count + 1)
    }
    True -> {
      let assert Ok(ticket) = outcome
      let assert Ok(RequestForwarded(forwarded)) =
        process.receive(harness.events, 10_000)
        as "submitted request was not forwarded"
      assert forwarded == ticket
      Model(
        ..model,
        next_ticket_id: ticket_id + 1,
        all_tickets: dict.insert(model.all_tickets, ticket_id, ticket),
        live_tickets: dict.insert(model.live_tickets, ticket_id, ticket),
        latest_epoch: dict.insert(model.latest_epoch, session, ticket_id),
      )
    }
  }
}

fn ticket_has_anchor_ref(model: Model, ticket_id: Int) -> Bool {
  dict.has_key(model.live_tickets, ticket_id)
  || set.contains(model.cleanup_anchors, ticket_id)
}

fn step_request_cleanup(
  harness: Harness,
  model: Model,
  session: Int,
  kind: admission.Cleanup,
) -> Model {
  admission.required(
    harness.pool,
    "session-" <> int.to_string(session),
    kind,
    fn() { CleanupRequest(session:, kind:) },
  )
  case dict.get(model.latest_epoch, session) {
    Error(Nil) -> model
    Ok(ticket_id) ->
      case ticket_has_anchor_ref(model, ticket_id) {
        False -> model
        True -> {
          let kinds =
            dict.get(model.anchored_kinds, ticket_id)
            |> option.from_result
            |> option.unwrap(set.new())
          case set.contains(kinds, kind) {
            True -> model
            False -> {
              let assert Ok(CleanupForwarded(
                session: got_session,
                kind: got_kind,
                ticket: cleanup_ticket,
              )) = process.receive(harness.events, 10_000)
                as "anchored cleanup was not forwarded"
              assert got_session == session && got_kind == kind
              Model(
                ..model,
                anchored_kinds: dict.insert(
                  model.anchored_kinds,
                  ticket_id,
                  set.insert(kinds, kind),
                ),
                active_cleanups: list.append(model.active_cleanups, [
                  CleanupRecord(
                    ticket_id:,
                    session:,
                    kind:,
                    ticket: cleanup_ticket,
                  ),
                ]),
              )
            }
          }
        }
      }
  }
}

fn step_complete(harness: Harness, model: Model, pick: Int) -> Model {
  let ids = dict.keys(model.all_tickets)
  case pick_at(ids, pick) {
    None -> model
    Some(ticket_id) -> {
      let assert Ok(ticket) = dict.get(model.all_tickets, ticket_id)
      let was_live = dict.has_key(model.live_tickets, ticket_id)
      admission.complete(ticket, fn() {
        process.send(harness.outcomes, #(ticket_id, DeliveredOutcome))
      })
      case was_live {
        False -> {
          assert process.receive(harness.outcomes, 0) == Error(Nil)
            as "duplicate complete must not deliver a second terminal outcome"
          model
        }
        True -> {
          assert process.receive(harness.outcomes, 1000)
            == Ok(#(ticket_id, DeliveredOutcome))
            as "complete must deliver exactly one outcome"
          assert process.receive(harness.outcomes, 0) == Error(Nil)
          settle_producer_slot(model, ticket_id, DeliveredOutcome, False)
        }
      }
    }
  }
}

fn step_cancel(harness: Harness, model: Model, pick: Int) -> Model {
  let ids = dict.keys(model.all_tickets)
  case pick_at(ids, pick) {
    None -> model
    Some(ticket_id) -> {
      let assert Ok(ticket) = dict.get(model.all_tickets, ticket_id)
      let was_live = dict.has_key(model.live_tickets, ticket_id)
      admission.cancel(ticket)
      case was_live {
        False -> {
          assert process.receive(harness.outcomes, 0) == Error(Nil)
            as "cancel on terminal ticket must not deliver a second outcome"
          model
        }
        True -> {
          assert process.receive(harness.outcomes, 1000)
            == Ok(#(ticket_id, CancelledOutcome))
            as "cancel must deliver exactly one failure outcome"
          assert process.receive(harness.outcomes, 0) == Error(Nil)
          let assert Ok(CancelReleased(released)) =
            process.receive(harness.events, 10_000)
            as "cancel notification was not delivered to runtime"
          assert released == ticket
          settle_producer_slot(model, ticket_id, CancelledOutcome, True)
        }
      }
    }
  }
}

fn settle_producer_slot(
  model: Model,
  ticket_id: Int,
  outcome: TerminalOutcome,
  cancelled: Bool,
) -> Model {
  let has_cleanups =
    dict.get(model.anchored_kinds, ticket_id)
    |> option.from_result
    |> option.map(fn(kinds) { !set.is_empty(kinds) })
    |> option.unwrap(False)
  let #(cleanup_anchors, completed_count) = case has_cleanups {
    True -> #(
      set.insert(model.cleanup_anchors, ticket_id),
      model.completed_count,
    )
    False -> #(model.cleanup_anchors, model.completed_count + 1)
  }
  Model(
    ..model,
    live_tickets: dict.delete(model.live_tickets, ticket_id),
    terminal_outcomes: dict.insert(model.terminal_outcomes, ticket_id, outcome),
    cleanup_anchors:,
    cancelled_count: model.cancelled_count
      + case cancelled {
        True -> 1
        False -> 0
      },
    completed_count:,
  )
}

fn step_settle_cleanup(model: Model, pick: Int) -> Model {
  case pick_at(model.active_cleanups, pick) {
    None -> model
    Some(record) -> {
      admission.complete(record.ticket, fn() { Nil })
      let remaining_cleanups =
        list.filter(model.active_cleanups, fn(item) {
          item.ticket != record.ticket
        })
      let remaining_kinds =
        dict.get(model.anchored_kinds, record.ticket_id)
        |> option.from_result
        |> option.unwrap(set.new())
        |> set.delete(record.kind)
      let anchored_kinds = case set.is_empty(remaining_kinds) {
        True -> dict.delete(model.anchored_kinds, record.ticket_id)
        False ->
          dict.insert(model.anchored_kinds, record.ticket_id, remaining_kinds)
      }
      let was_retained = set.contains(model.cleanup_anchors, record.ticket_id)
      let #(cleanup_anchors, anchor_freed) = case
        was_retained && set.is_empty(remaining_kinds)
      {
        True -> #(set.delete(model.cleanup_anchors, record.ticket_id), 1)
        False -> #(model.cleanup_anchors, 0)
      }
      Model(
        ..model,
        anchored_kinds:,
        cleanup_anchors:,
        active_cleanups: remaining_cleanups,
        completed_count: model.completed_count + 1 + anchor_freed,
      )
    }
  }
}

fn stat(stats: Dict(String, Int), key: String) -> Int {
  let assert Ok(value) = dict.get(stats, key)
  value
}

fn assert_conserved(harness: Harness, model: Model, context: String) -> Nil {
  let stats = admission.stats(harness.pool)
  let confirmed_held = set.size(model.normal_generations)
  let unknown = set.size(model.unknown_generations)
  let free = credit_slots - confirmed_held - unknown
  let credits = stat(stats, "cleanup_credits")
  let unconfirmed = stat(stats, "unconfirmed_credits")
  assert free >= 0 as { "negative free credits: " <> context }
  assert free + confirmed_held + unknown == credit_slots
    as { "credit conservation violated: " <> context }
  assert credits == confirmed_held + unknown
    as { "cleanup_credits mismatch: " <> context }
  assert unconfirmed == unknown
    as { "unconfirmed_credits mismatch: " <> context }
  assert 0 <= unconfirmed && unconfirmed <= credits && credits <= credit_slots
    as { "credit bounds violated: " <> context }
  assert stat(stats, "cleanup_refused") == model.cleanup_refused
    as { "cleanup_refused mismatch: " <> context }
  let expected_anchors = set.size(model.cleanup_anchors)
  let expected_live = dict.size(model.live_tickets)
  let expected_owned = list.length(model.active_cleanups)
  assert stat(stats, "cleanup_anchors") == expected_anchors
    as { "cleanup_anchors mismatch: " <> context }
  assert stat(stats, "public_reserved") == expected_live + expected_anchors
    as { "public_reserved mismatch: " <> context }
  assert stat(stats, "owned_reserved") == expected_owned
    as { "owned_reserved mismatch: " <> context }
  assert stat(stats, "reserved")
    == expected_live + expected_anchors + expected_owned
    as { "reserved mismatch: " <> context }
  assert stat(stats, "cancelled") == model.cancelled_count
    as { "cancelled mismatch: " <> context }
  assert stat(stats, "completed") == model.completed_count
    as { "completed mismatch: " <> context }
  assert stat(stats, "refused") == model.refused_count
    as { "refused mismatch: " <> context }
  dict.each(model.live_tickets, fn(_, ticket) {
    assert admission.live(ticket)
      as { "live ticket reported not live: " <> context }
  })
  dict.each(model.terminal_outcomes, fn(id, _) {
    let assert Ok(ticket) = dict.get(model.all_tickets, id)
    assert !admission.live(ticket)
      as { "terminal ticket still reported live: " <> context }
  })
  set.each(model.cleanup_anchors, fn(id) {
    let assert Ok(ticket) = dict.get(model.all_tickets, id)
    assert !admission.retained(ticket)
      as { "cleanup anchor must not report as retained producer: " <> context }
  })
}

fn apply_near_capacity_prefix(harness: Harness, model: Model) -> Model {
  int.range(100, 100 + near_capacity_prefix, model, fn(acc, slot) {
    step_reserve(harness, acc, slot)
  })
}

fn probe_free_capacity(pool: admission.Pool, reserved: List(Reference)) -> Int {
  let gen = reference.new()
  case admission.reserve_generation(pool, "probe", gen) {
    True -> probe_free_capacity(pool, [gen, ..reserved])
    False -> {
      let count = list.length(reserved)
      list.each(reserved, admission.release_generation(pool, _))
      count
    }
  }
}

fn drain_and_verify_refill(harness: Harness, model: Model) -> Nil {
  // Settle remaining live tickets and cleanups.
  let model =
    dict.keys(model.live_tickets)
    |> list.fold(model, fn(acc, ticket_id) {
      let assert Ok(ticket) = dict.get(acc.all_tickets, ticket_id)
      admission.complete(ticket, fn() {
        process.send(harness.outcomes, #(ticket_id, DeliveredOutcome))
      })
      assert process.receive(harness.outcomes, 1000)
        == Ok(#(ticket_id, DeliveredOutcome))
      settle_producer_slot(acc, ticket_id, DeliveredOutcome, False)
    })
  let model =
    list.fold(model.active_cleanups, model, fn(acc, record) {
      admission.complete(record.ticket, fn() { Nil })
      let remaining_kinds =
        dict.get(acc.anchored_kinds, record.ticket_id)
        |> option.from_result
        |> option.unwrap(set.new())
        |> set.delete(record.kind)
      let anchored_kinds = case set.is_empty(remaining_kinds) {
        True -> dict.delete(acc.anchored_kinds, record.ticket_id)
        False ->
          dict.insert(acc.anchored_kinds, record.ticket_id, remaining_kinds)
      }
      let was_retained = set.contains(acc.cleanup_anchors, record.ticket_id)
      let #(cleanup_anchors, anchor_freed) = case
        was_retained && set.is_empty(remaining_kinds)
      {
        True -> #(set.delete(acc.cleanup_anchors, record.ticket_id), 1)
        False -> #(acc.cleanup_anchors, 0)
      }
      Model(
        ..acc,
        anchored_kinds:,
        cleanup_anchors:,
        active_cleanups: list.filter(acc.active_cleanups, fn(item) {
          item.ticket != record.ticket
        }),
        completed_count: acc.completed_count + 1 + anchor_freed,
      )
    })
  assert_conserved(harness, model, "after draining tickets and cleanups")
  // Release all confirmed normal generations and verify releasing unknown
  // generations never restores their fenced credits.
  let model =
    set.to_list(model.normal_generations)
    |> list.fold(model, fn(acc, slot) { step_release(harness, acc, slot) })
  let model =
    set.to_list(model.unknown_generations)
    |> list.fold(model, fn(acc, slot) { step_release(harness, acc, slot) })
  assert_conserved(harness, model, "after releasing all normal generations")
  let unknown = set.size(model.unknown_generations)
  let refillable = probe_free_capacity(harness.pool, [])
  assert refillable == credit_slots - unknown
    as "refill capacity did not match 64 - unknown"
  let model = Model(..model, cleanup_refused: model.cleanup_refused + 1)
  assert_conserved(harness, model, "after refill probe")
}

pub fn cleanup_credit_conservation_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use #(near_capacity, ops) <- albedo_property.run(40, ops_generator())
  let harness = start_harness()
  use <- albedo_protect.finally(after: fn() { stop_harness(harness) })
  let model = case near_capacity {
    True -> apply_near_capacity_prefix(harness, empty_model())
    False -> empty_model()
  }
  assert_conserved(harness, model, "initial state")
  let final_model =
    list.fold(ops, model, fn(acc, op) {
      let next = apply_op(harness, acc, op)
      assert_conserved(harness, next, string.inspect(op))
      next
    })
  drain_and_verify_refill(harness, final_model)
}

pub fn cleanup_credit_saturation_and_teardown_refill_test() -> Nil {
  let harness = start_harness()
  let gens =
    int.range(0, credit_slots, [], fn(acc, _) { [reference.new(), ..acc] })
  let #(unknown_gens, confirmed_gens) = list.split(gens, 10)
  let stopped = {
    use <- albedo_protect.finally(after: fn() { stop_harness(harness) })
    list.each(gens, fn(gen) {
      assert admission.reserve_generation(harness.pool, "sat", gen)
    })
    // Saturation refuses a fresh generation and counts the refusal.
    let overflow = reference.new()
    assert !admission.reserve_generation(harness.pool, "sat", overflow)
    // Duplicate reserves remain idempotent even at saturation.
    let assert [first_confirmed, ..] = confirmed_gens
    assert admission.reserve_generation(harness.pool, "sat", first_confirmed)
    // Mark 10 credits unknown and verify duplicate reserve stays idempotent.
    list.each(unknown_gens, admission.unknown_generation(harness.pool, _))
    let assert [first_unknown, ..] = unknown_gens
    assert admission.reserve_generation(harness.pool, "sat", first_unknown)
    // Releasing unknown generations does NOT restore capacity.
    list.each(unknown_gens, admission.release_generation(harness.pool, _))
    assert !admission.reserve_generation(harness.pool, "sat", reference.new())
    let stats = admission.stats(harness.pool)
    assert stat(stats, "cleanup_credits") == credit_slots
    assert stat(stats, "unconfirmed_credits") == 10
    assert stat(stats, "cleanup_refused") == 2
    // Releasing the 54 confirmed generations restores exactly 54 credits.
    list.each(confirmed_gens, admission.release_generation(harness.pool, _))
    assert probe_free_capacity(harness.pool, []) == credit_slots - 10
    True
  }
  assert stopped
  // A fresh pool after runtime teardown starts with all 64 credits free.
  let fresh = start_harness()
  use <- albedo_protect.finally(after: fn() { stop_harness(fresh) })
  assert probe_free_capacity(fresh.pool, []) == credit_slots
  let stats = admission.stats(fresh.pool)
  assert stat(stats, "cleanup_credits") == 0
  assert stat(stats, "unconfirmed_credits") == 0
}
