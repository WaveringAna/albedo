//// Runtime-lifetime reservations made before producer payloads are copied.
////
//// Fixed rows reserve payload storage before forwarding to the runtime. There
//// is no producer payload mailbox here: an atomic replacement of a free ETS
//// row is the admission point. Producers, the runtime, and relays change rows
//// only by compare-and-swap (`select_replace` on the whole previous row), so
//// no lock or extra process hop sits on the admission path. The owner process
//// holds the table, watches requesters, and forwards queued rows. The runtime
//// and this owner die together.
////
//// Every ticket carries a terminal gate, an `atomics` array that survives ETS
//// teardown. Cell 1 records the one terminal outcome (1 delivered, 2 failed).
//// Cell 2 counts the producer and the cleanup intents anchored to it.

import albedo/runtime/admission/owner.{type Phase, type SlotInfo} as admission_owner
import albedo/runtime/admission/relay as admission_relay
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_clock
import albedo_env/log
import albedo_process
import albedo_process/atomic.{type Atomic}
import albedo_process/pinned
import albedo_protect
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set

/// Public requesters per class.
const slots = 64

/// A producer's captured arguments and failure callback must fit this.
const max_bytes = 262_144

pub opaque type Pool {
  Pool(wake: Subject(Nil), owner: Pid, table: Table)
}

pub opaque type Ticket {
  Ticket(pool: Pool, key: SlotKey, reference: Reference, gate: Gate)
}

pub type Class {
  Preparation
  Observation
  Lifecycle
  Control
}

pub type Refusal {
  Overloaded
  PayloadTooLarge
  OwnerStopped
  InvalidRequest
}

pub type Cleanup {
  Reset
  Forget
}

type Table

type Gate =
  Atomic

// Rows of the pool's ETS table, keyed by their second element. Each key type
// below is distinct, so rows of different kinds never collide.

type SlotKey {
  Lane(class: Class, index: Int)
  Owned(id: String, epoch: Epoch, kind: Cleanup)
  NoticeSlot
  RecoverySlot
}

type Epoch {
  Settled
  Admitted(reference: Reference)
}

type Payload {
  Build(build: fn(Ticket) -> Dynamic)
  Recover(run: fn() -> Nil)
  Cleared
}

type SlotRow {
  Free(key: SlotKey)
  Slot(
    key: SlotKey,
    gate: Gate,
    reference: Reference,
    requester: Pid,
    phase: Phase,
    delivered: Bool,
    failed: Option(fn(String) -> Nil),
    payload: Payload,
    bytes: Int,
    id: Option(String),
    generation: Dynamic,
    since: Int,
    relay: Option(Subject(Nil)),
    order: Int,
    owned: Bool,
    worker: Option(Pid),
    worker_monitor: Option(Monitor),
    anchor: Option(Ticket),
  )
}

type CounterRow {
  Count(name: Counter, value: Int)
}

type Counter {
  RefusedCount
  CancelledCount
  CompletedCount
  MaxPayload
  CleanupRefused
}

type FlagRow {
  Flag(name: FlagName, value: Bool)
}

type FlagName {
  Closing
  WakePending
}

type RuntimeRow {
  RuntimeRow(key: RuntimeKey, runtime: Pid)
}

type RuntimeKey {
  RuntimeKey
}

type EpochRow {
  EpochRow(key: EpochKey, order: Int, preparation: Ticket)
}

type EpochKey {
  EpochKey(id: String)
}

type ResourceRow {
  ResourceRow(key: ResourceKey)
}

type ResourceKey {
  ResourceKey(id: String)
}

type CreditRow {
  FreeCredit(key: CreditKey)
  Credit(key: CreditKey, id: String, generation: Dynamic)
  UnknownCredit(key: CreditKey, id: String, generation: Dynamic)
}

type CreditKey {
  CreditKey(index: Int)
}

/// A match-spec body term, `{const, Row}`.
type Const(row) {
  Const(row)
}

type TableOption {
  Public
  Set
  Keypos(Int)
  WriteConcurrency(Bool)
}

pub fn start(
  owner: Subject(a),
  envelope: fn(Ticket, a) -> a,
  cancel: fn(Ticket) -> a,
) -> Pool {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let table =
      ets_new(atom.create("albedo_runtime_admission"), [
        Public,
        Set,
        Keypos(2),
        WriteConcurrency(True),
      ])
    list.each([Preparation, Observation, Lifecycle, Control], fn(class) {
      int.range(1, slots + 1, Nil, fn(_, index) {
        insert(table, Free(Lane(class, index)))
        Nil
      })
    })
    int.range(1, slots + 1, Nil, fn(_, index) {
      insert(table, FreeCredit(CreditKey(index)))
      Nil
    })
    insert(table, Flag(Closing, False))
    insert(table, Count(CleanupRefused, 0))
    insert(table, Flag(WakePending, False))
    insert(table, Count(RefusedCount, 0))
    insert(table, Count(CancelledCount, 0))
    insert(table, Count(CompletedCount, 0))
    insert(table, Count(MaxPayload, 0))
    let wake = process.new_subject()
    let pool = Pool(wake:, owner: process.self(), table:)
    process.send(ready, pool)
    case process.subject_owner(owner) {
      Error(Nil) -> finish_owner(pool)
      Ok(runtime) -> {
        albedo_process.label(atom.create("albedo_runtime_admission"), runtime)
        let monitor = process.monitor(runtime)
        insert(table, RuntimeRow(RuntimeKey, runtime))
        let subject: Subject(Dynamic) = coerce(owner)
        let envelope: fn(Ticket, Dynamic) -> Dynamic = coerce(envelope)
        let cancel: fn(Ticket) -> Dynamic = coerce(cancel)
        admission_owner.loop(
          admission_owner.Owner(
            runtime: monitor,
            watches: dict.new(),
            next_sample_us: None,
            selector: process.new_selector()
              |> process.select_map(wake, fn(_) { admission_owner.Woken })
              |> process.select_monitors(admission_owner.Down),
            list_rows: fn() { rows(pool) },
            clear_wake: fn() {
              insert(table, Flag(WakePending, False))
              Nil
            },
            on_finish: fn() { finish_owner(pool) },
            on_cancel: fn(ticket, reason, deliver) {
              cancelled(ticket, reason, deliver, subject, cancel)
            },
            on_background_down: fn(watch) { background_down(pool, watch) },
            on_background: start_background_if_ready,
            on_forward: fn(ticket) { forward(ticket, subject, envelope) },
            on_notify_cancel: fn(ticket) {
              notify_cancel(ticket, subject, cancel)
            },
          ),
        )
      }
    }
  })
  process.receive_forever(ready)
}

/// The owner forwards `message` only after reserving bounded storage.
pub fn submit(
  pool: Pool,
  class: Class,
  id: String,
  message: fn(Ticket) -> a,
  failed: fn(String) -> Nil,
) -> Result(Ticket, Refusal) {
  let bytes = retained_bytes(#(id, message, failed))
  let outcome =
    alive(fn() { submit_alive(pool, class, id, message, failed, bytes) })
  case outcome {
    Ok(result) -> result
    Error(Nil) -> Error(OwnerStopped)
  }
}

fn submit_alive(
  pool: Pool,
  class: Class,
  id: String,
  message: fn(Ticket) -> a,
  failed: fn(String) -> Nil,
  bytes: Int,
) -> Result(Ticket, Refusal) {
  let table = pool.table
  case lookup_element(table, Closing, 3) {
    True -> Error(OwnerStopped)
    False if bytes > max_bytes -> {
      update_counter(table, RefusedCount, #(3, 1))
      metrics.count(metric.AdmissionOversize)
      Error(PayloadTooLarge)
    }
    False -> {
      let gate = new_gate()
      case
        reserve(
          pool,
          class,
          Some(id),
          Build(coerce(message)),
          Some(failed),
          bytes,
          gate,
          1,
        )
      {
        Error(Nil) -> {
          update_counter(table, RefusedCount, #(3, 1))
          metrics.count(full_metric(class))
          Error(Overloaded)
        }
        Ok(accepted) -> register_submission(accepted, class, id, bytes, failed)
      }
    }
  }
}

fn full_metric(class: Class) -> metric.Counter {
  case class {
    Preparation -> metric.AdmissionPreparationFull
    Observation -> metric.AdmissionObservationFull
    Lifecycle -> metric.AdmissionLifecycleFull
    Control -> metric.AdmissionControlFull
  }
}

fn register_submission(
  accepted: Ticket,
  class: Class,
  id: String,
  bytes: Int,
  failed: fn(String) -> Nil,
) -> Result(Ticket, Refusal) {
  let registered =
    alive(fn() { register_alive(accepted, class, id, bytes, failed) })
  case registered {
    Ok(Nil) -> Nil
    Error(Nil) -> owner_failed(accepted, failed)
  }
  Ok(accepted)
}

fn register_alive(
  accepted: Ticket,
  class: Class,
  id: String,
  bytes: Int,
  failed: fn(String) -> Nil,
) -> Nil {
  let table = accepted.pool.table
  use <- bool.lazy_guard(when: lookup_element(table, Closing, 3), return: fn() {
    owner_failed(accepted, failed)
  })
  case lookup(accepted) {
    Ok(Slot(order:, ..)) -> {
      case class {
        Preparation if id != "" -> publish_epoch(table, id, order, accepted)
        _ -> Nil
      }
      activate(accepted)
    }
    _ -> Nil
  }
  update_max(table, MaxPayload, bytes)
  wake(accepted.pool)
}

/// The terminal gate survives ETS teardown in the producer's ticket. A runtime
/// can die between the slot swap and registration. That remains one accepted
/// owner-death outcome rather than an additional refusal callback.
fn owner_failed(ticket: Ticket, failed: fn(String) -> Nil) -> Nil {
  case claim(ticket, 2) {
    True -> safely(Some(failed), "runtime owner stopped")
    False -> Nil
  }
  release(ticket)
}

fn new_gate() -> Gate {
  let gate = atomic.new_unsigned(2)
  atomic.put(gate, 2, 1)
  gate
}

fn claim(ticket: Ticket, outcome: Int) -> Bool {
  atomic.compare_exchange(ticket.gate, 1, 0, outcome)
}

/// Takes the row's wrapped id, payload, and failure callback already built,
/// so a scan over a full lane allocates them once rather than per slot.
fn reserve(
  pool: Pool,
  class: Class,
  id: Option(String),
  payload: Payload,
  failed: Option(fn(String) -> Nil),
  bytes: Int,
  gate: Gate,
  index: Int,
) -> Result(Ticket, Nil) {
  use <- bool.guard(when: index > slots, return: Error(Nil))
  let key = Lane(class, index)
  let reference = reference.new()
  let row =
    Slot(
      key:,
      gate:,
      reference:,
      requester: process.self(),
      phase: admission_owner.Reserved,
      delivered: False,
      failed:,
      payload:,
      bytes:,
      id:,
      generation: coerce(reference),
      since: albedo_clock.monotonic_us(),
      relay: None,
      order: unique_order(),
      owned: False,
      worker: None,
      worker_monitor: None,
      anchor: None,
    )
  case swap(pool.table, Free(key), row) {
    True -> {
      metrics.count(case class {
        Preparation -> metric.AdmissionPreparationReserved
        Observation -> metric.AdmissionObservationReserved
        Lifecycle -> metric.AdmissionLifecycleReserved
        Control -> metric.AdmissionControlReserved
      })
      // A later slot proves a failed probe, not how many are still occupied.
      case index > 1 {
        True -> metrics.count(metric.AdmissionContended)
        False -> Nil
      }
      Ok(Ticket(pool:, key:, reference:, gate:))
    }
    False -> reserve(pool, class, id, payload, failed, bytes, gate, index + 1)
  }
}

/// Coalesces wakes: only the producer that sets the pending flag sends one.
fn wake(pool: Pool) -> Nil {
  use <- bool.guard(
    when: !try_swap(
      pool.table,
      Flag(WakePending, False),
      Flag(WakePending, True),
    ),
    return: Nil,
  )
  process.send(pool.wake, Nil)
}

fn increment(table: Table, counter: Counter) -> Nil {
  try_increment(table, counter)
}

fn start_background_if_ready(ticket: Ticket) -> Nil {
  case lookup(ticket) {
    Ok(
      Slot(phase: admission_owner.Background, payload: Recover(run), ..) as full,
    ) -> start_background(ticket, full, run)
    _ -> Nil
  }
}

/// Repeated scans project metadata in ETS: callbacks and queued payloads are
/// copied only for forwarding or terminal delivery, not on every sweep.
fn rows(pool: Pool) -> List(SlotInfo(Ticket)) {
  let spec = case pinned.get(metadata_spec_pin(), "metadata_spec") {
    Ok(spec) -> spec
    Error(Nil) -> {
      let spec = metadata_spec()
      pinned.put(metadata_spec_pin(), "metadata_spec", spec)
      spec
    }
  }
  select(pool.table, spec)
  |> list.filter_map(fn(row) {
    case row {
      Slot(
        key:,
        gate:,
        reference:,
        requester:,
        phase:,
        bytes:,
        id:,
        generation:,
        since:,
        relay:,
        order:,
        owned:,
        worker:,
        worker_monitor:,
        ..,
      ) ->
        Ok(admission_owner.SlotInfo(
          ticket: Ticket(pool:, key:, reference:, gate:),
          requester:,
          phase:,
          bytes:,
          id:,
          generation:,
          since:,
          relay:,
          order:,
          owned:,
          worker:,
          worker_monitor:,
        ))
      Free(..) -> Error(Nil)
    }
  })
}

fn metadata_spec_pin() -> pinned.Pinned(
  List(#(SlotRow, List(Nil), List(#(SlotRow)))),
) {
  pinned.new("albedo/runtime/admission")
}

/// Selects every slot row with its payload and failure callback blanked. The
/// spec is built once per VM and kept in `persistent_term`.
fn metadata_spec() -> List(#(SlotRow, List(Nil), List(#(SlotRow)))) {
  let head =
    Slot(
      key: variable(atom.create("$1")),
      gate: variable(atom.create("$2")),
      reference: variable(atom.create("$3")),
      requester: variable(atom.create("$4")),
      phase: variable(atom.create("$5")),
      delivered: variable(atom.create("$6")),
      failed: wildcard(),
      payload: wildcard(),
      bytes: variable(atom.create("$7")),
      id: variable(atom.create("$8")),
      generation: variable(atom.create("$9")),
      since: variable(atom.create("$10")),
      relay: variable(atom.create("$11")),
      order: variable(atom.create("$12")),
      owned: variable(atom.create("$13")),
      worker: variable(atom.create("$14")),
      worker_monitor: variable(atom.create("$15")),
      anchor: wildcard(),
    )
  let projection = Slot(..head, failed: None, payload: Cleared, anchor: None)
  [#(head, [], [#(projection)])]
}

fn forward(
  ticket: Ticket,
  subject: Subject(Dynamic),
  envelope: fn(Ticket, Dynamic) -> Dynamic,
) -> Nil {
  case lookup(ticket) {
    Ok(Slot(phase: admission_owner.Queued, payload: Build(build), ..) as row) ->
      case
        replace(
          ticket,
          row,
          Slot(..row, phase: admission_owner.Forwarded, payload: Cleared),
        )
      {
        True -> process.send(subject, envelope(ticket, build(ticket)))
        False -> Nil
      }
    _ -> Nil
  }
}

fn notify_cancel(
  ticket: Ticket,
  subject: Subject(Dynamic),
  cancel_message: fn(Ticket) -> Dynamic,
) -> Nil {
  case lookup(ticket) {
    Ok(Slot(phase: admission_owner.Cancelling, ..) as row) ->
      case
        replace(
          ticket,
          row,
          Slot(..row, phase: admission_owner.CancellingNotified),
        )
      {
        True -> process.send(subject, cancel_message(ticket))
        False -> Nil
      }
    _ -> Nil
  }
}

fn lookup(ticket: Ticket) -> Result(SlotRow, Nil) {
  case try_lookup(ticket.pool.table, ticket.key) {
    [Slot(reference:, gate:, ..) as row]
      if reference == ticket.reference && gate == ticket.gate
    -> Ok(row)
    _ -> Error(Nil)
  }
}

fn replace(ticket: Ticket, old: SlotRow, new: SlotRow) -> Bool {
  try_swap(ticket.pool.table, old, new)
}

pub fn live(ticket: Ticket) -> Bool {
  case lookup(ticket) {
    Ok(Slot(delivered: False, ..)) -> True
    _ -> False
  }
}

/// Success/failure and cancellation race for one delivery. Cancelled active
/// requests retain their reservation until the runtime finishes or withdraws it.
pub fn complete(ticket: Ticket, deliver: fn() -> Nil) -> Nil {
  case lookup(ticket) {
    Ok(Slot(delivered: False, ..) as row) ->
      case
        replace(
          ticket,
          row,
          Slot(..row, delivered: True, phase: admission_owner.Terminal),
        )
      {
        True ->
          albedo_protect.finally(
            fn() {
              case claim(ticket, 1) {
                True -> deliver()
                False -> Nil
              }
            },
            fn() { release(ticket) },
          )
        False -> complete(ticket, deliver)
      }
    Ok(Slot(delivered: True, ..)) -> release(ticket)
    _ -> Nil
  }
}

pub fn cancel(ticket: Ticket) -> Nil {
  fail(ticket, "runtime request cancelled", True)
  Nil
}

fn fail(ticket: Ticket, reason: String, deliver: Bool) -> Bool {
  case lookup(ticket) {
    Ok(Slot(delivered: False, failed:, ..) as row) ->
      case
        replace(
          ticket,
          row,
          Slot(
            ..row,
            delivered: True,
            phase: admission_owner.Cancelling,
            payload: Cleared,
          ),
        )
      {
        True -> {
          increment(ticket.pool.table, CancelledCount)
          metrics.count(metric.AdmissionCancelled)
          case claim(ticket, 2) && deliver {
            True -> safely(failed, reason)
            False -> Nil
          }
          wake(ticket.pool)
          True
        }
        False -> fail(ticket, reason, deliver)
      }
    _ -> False
  }
}

fn cancelled(
  ticket: Ticket,
  reason: String,
  deliver: Bool,
  subject: Subject(Dynamic),
  cancel_message: fn(Ticket) -> Dynamic,
) -> Nil {
  fail(ticket, reason, deliver)
  notify_cancel(ticket, subject, cancel_message)
}

/// A cleanup intent holds its preparation's slot even after the requester
/// withdraws. Gate cell 2 counts the producer and dependent cleanup intents.
/// A zero count cannot be acquired again, so cleanup racing release either
/// retains the original slot or joins the resource's coalesced settled intent.
fn acquire_anchor(ticket: Ticket) -> Option(Ticket) {
  case atomic.get(ticket.gate, 2) {
    0 -> None
    count ->
      case atomic.compare_exchange(ticket.gate, 2, count, count + 1) {
        True -> Some(ticket)
        False -> acquire_anchor(ticket)
      }
  }
}

fn release_anchor(anchor: Option(Ticket)) -> Nil {
  case anchor {
    None -> Nil
    Some(ticket) ->
      case atomic.sub_get(ticket.gate, 2, 1) {
        0 -> release(ticket)
        _ -> Nil
      }
  }
}

/// Every table operation here tolerates the owner's teardown, so a release
/// racing runtime exit returns quietly.
pub fn release(ticket: Ticket) -> Nil {
  let table = ticket.pool.table
  case lookup(ticket) {
    Ok(Slot(owned: True, relay:, anchor:, ..) as row) ->
      case try_delete(table, row) {
        True -> {
          finish_release(table, relay)
          release_anchor(anchor)
        }
        False -> release(ticket)
      }
    Ok(Slot(phase: admission_owner.Retained, relay:, ..) as row) ->
      case atomic.get(ticket.gate, 2) {
        0 ->
          case replace(ticket, row, Free(ticket.key)) {
            True -> finish_release(table, relay)
            False -> release(ticket)
          }
        _ -> Nil
      }
    Ok(Slot(..) as row) ->
      case
        replace(
          ticket,
          row,
          Slot(
            ..row,
            phase: admission_owner.Retained,
            delivered: True,
            payload: Cleared,
            failed: None,
          ),
        )
      {
        True -> release_anchor(Some(ticket))
        False -> release(ticket)
      }
    _ -> Nil
  }
}

fn finish_release(table: Table, relay: Option(Subject(Nil))) -> Nil {
  case relay {
    Some(relay) -> process.send(relay, Nil)
    None -> Nil
  }
  increment(table, CompletedCount)
  metrics.count(metric.AdmissionReleased)
}

pub fn bind(ticket: Ticket, id: String, generation: a) -> Nil {
  case lookup(ticket) {
    Ok(Slot(..) as row) ->
      case
        replace(
          ticket,
          row,
          Slot(..row, id: Some(id), generation: coerce(generation)),
        )
      {
        True -> Nil
        False -> bind(ticket, id, generation)
      }
    _ -> Nil
  }
}

fn safely(failed: Option(fn(String) -> Nil), reason: String) -> Nil {
  case failed {
    None -> Nil
    Some(failed) ->
      case albedo_protect.attempt(fn() { failed(reason) }) {
        Ok(Nil) -> Nil
        Error(crash) -> log.error("admission callback " <> crash)
      }
  }
}

pub fn snapshot(pool: Pool) -> String {
  admission_owner.snapshot(stats(pool))
}

/// Reservation, credit, and refusal counts with the owner's mailbox and
/// memory, for snapshots and measurement.
pub fn stats(pool: Pool) -> Dict(String, Int) {
  let table = pool.table
  let owner_pid = owner(pool)
  let credits =
    list.length(match_object(table, Credit(wildcard(), wildcard(), wildcard())))
  let unknown_credits =
    list.length(match_object(
      table,
      UnknownCredit(wildcard(), wildcard(), wildcard()),
    ))
  admission_owner.stats(
    rows(pool),
    albedo_clock.monotonic_us(),
    admission_owner.Counters(
      pool_mailbox: info(owner_pid, MessageQueueLen),
      pool_bytes: info(owner_pid, Memory),
      table_bytes: ets_info(table, Memory) * word_size(Wordsize),
      max_payload_bytes: lookup_element(table, MaxPayload, 3),
      credits:,
      unknown_credits:,
      cleanup_refused: lookup_element(table, CleanupRefused, 3),
      refused: lookup_element(table, RefusedCount, 3),
      cancelled: lookup_element(table, CancelledCount, 3),
      completed: lookup_element(table, CompletedCount, 3),
    ),
  )
}

/// An anchor reserves storage, but its producer already settled. Do not replay
/// or withdraw that completed request while dependent cleanup holds the slot.
pub fn retained(ticket: Ticket) -> Bool {
  case lookup(ticket) {
    Ok(Slot(phase: admission_owner.Retained, ..)) -> False
    Ok(_) -> True
    Error(Nil) -> False
  }
}

/// A finite, alias-backed wait. Timeout withdraws the requester.
///
/// One relay per reserved synchronous requester, never before reservation.
/// It watches requester and runtime, so timeout or death cannot strand it.
pub fn call(
  pool: Pool,
  class: Class,
  id: String,
  message: fn(Subject(a)) -> b,
  timeout: Int,
  failed: fn(String) -> a,
) -> a {
  admission_relay.call(
    relay_hooks(pool),
    fn(build, on_fail) { submit(pool, class, id, build, on_fail) },
    refusal_text,
    message,
    timeout,
    failed,
  )
}

fn relay_hooks(pool: Pool) -> admission_relay.Hooks(Ticket) {
  admission_relay.Hooks(
    owner: owner(pool),
    runtime: fn() { lookup_element(pool.table, RuntimeKey, 3) },
    set_relay:,
    complete:,
    fail:,
    release:,
  )
}

fn set_relay(ticket: Ticket, relay: Subject(Nil)) -> Nil {
  case lookup(ticket) {
    Ok(Slot(delivered: True, ..)) -> process.send(relay, Nil)
    Ok(Slot(..) as row) ->
      case replace(ticket, row, Slot(..row, relay: Some(relay))) {
        True -> Nil
        False -> set_relay(ticket, relay)
      }
    _ -> process.send(relay, Nil)
  }
}

/// Why a request was refused, for whoever asked.
pub fn refusal_text(refusal: Refusal) -> String {
  case refusal {
    Overloaded -> "runtime admission is full"
    PayloadTooLarge -> "runtime request exceeds the admission payload budget"
    OwnerStopped -> "runtime owner is unavailable"
    InvalidRequest -> "invalid runtime session request"
  }
}

/// Required cleanup is reserved against a resource's last admitted epoch,
/// separately from public waiter capacity. Equivalent requests coalesce only
/// until another preparation request for that session is admitted.
pub fn required(
  pool: Pool,
  id: String,
  kind: Cleanup,
  message: fn() -> a,
) -> Nil {
  let _reserved = alive(fn() { reserve_required(pool, id, kind, message) })
  Nil
}

fn reserve_required(
  pool: Pool,
  id: String,
  kind: Cleanup,
  message: fn() -> a,
) -> Nil {
  let table = pool.table
  case lookup_rows(table, EpochKey(id)) {
    [EpochRow(preparation:, ..)] -> {
      let anchor = acquire_anchor(preparation)
      use <- bool.guard(
        when: anchor == None && !member(table, ResourceKey(id)),
        return: Nil,
      )
      let #(epoch, generation) = case anchor {
        None -> #(Settled, coerce(Settled))
        Some(anchor) -> #(Admitted(anchor.reference), coerce(anchor.reference))
      }
      let row =
        Slot(
          key: Owned(id, epoch, kind),
          gate: new_gate(),
          reference: reference.new(),
          requester: owner(pool),
          phase: admission_owner.Queued,
          delivered: False,
          failed: Some(ignore_failure),
          payload: Build(fn(_) { coerce(message()) }),
          bytes: retained_bytes(message),
          id: Some(id),
          generation:,
          since: albedo_clock.monotonic_us(),
          relay: None,
          order: unique_order(),
          owned: True,
          worker: None,
          worker_monitor: None,
          anchor:,
        )
      case insert_new(table, row) {
        True -> {
          metrics.count(metric.AdmissionCleanupReserved)
          wake(pool)
        }
        False -> {
          metrics.count(metric.AdmissionCleanupCoalesced)
          release_anchor(anchor)
        }
      }
    }
    _ -> Nil
  }
}

fn ignore_failure(_reason: String) -> Nil {
  Nil
}

/// Epoch records exist only for retained resources or admitted work. A producer
/// reservation races this scan safely: a present row keeps its epoch alive.
pub fn retain_resources(pool: Pool, ids: List(String)) -> Nil {
  let table = pool.table
  let retained = set.from_list(ids)
  list.each(match_object(table, ResourceRow(wildcard())), fn(row) {
    case set.contains(retained, row.key.id) {
      True -> Nil
      False -> {
        delete_object(table, row)
        Nil
      }
    }
  })
  list.each(
    match_object(table, EpochRow(wildcard(), wildcard(), wildcard())),
    fn(row) { prune_epoch(pool, row) },
  )
}

fn prune_epoch(pool: Pool, row: EpochRow) -> Nil {
  let id = row.key.id
  let admitted = list.any(rows(pool), fn(slot) { slot.id == Some(id) })
  case member(pool.table, ResourceKey(id)) || admitted {
    True -> Nil
    False -> {
      delete_object(pool.table, row)
      Nil
    }
  }
}

pub fn own(pool: Pool, id: String) -> Nil {
  insert(pool.table, ResourceRow(ResourceKey(id)))
  Nil
}

pub fn owner(pool: Pool) -> Pid {
  pool.owner
}

pub fn notice(pool: Pool, message: fn() -> a) -> Nil {
  let _enqueued =
    alive(fn() {
      let row =
        Slot(
          key: NoticeSlot,
          gate: new_gate(),
          reference: reference.new(),
          requester: owner(pool),
          phase: admission_owner.Queued,
          delivered: False,
          failed: Some(ignore_failure),
          payload: Build(fn(_) { coerce(message()) }),
          bytes: retained_bytes(message),
          id: None,
          generation: undefined(),
          since: albedo_clock.monotonic_us(),
          relay: None,
          order: unique_order(),
          owned: True,
          worker: None,
          worker_monitor: None,
          anchor: None,
        )
      insert_new(pool.table, row)
      wake(pool)
    })
  Nil
}

pub fn running(pool: Pool, id: String, generation: a) -> Nil {
  let generation: Dynamic = coerce(generation)
  list.each(rows(pool), fn(slot) {
    use <- bool.guard(
      when: slot.id != Some(id) || slot.generation != generation,
      return: Nil,
    )
    running_ticket(slot.ticket)
  })
}

pub fn running_ticket(ticket: Ticket) -> Nil {
  case lookup(ticket) {
    Ok(Slot(phase: admission_owner.Forwarded, since:, ..) as row) ->
      case replace(ticket, row, Slot(..row, phase: admission_owner.Running)) {
        // A reservation may span several workers. Only the first marks it running.
        True ->
          case metrics.timer() {
            None -> Nil
            Some(now) -> metrics.observe_us(metric.AdmissionWait, now - since)
          }
        False -> running_ticket(ticket)
      }
    _ -> Nil
  }
}

pub fn submit_subject(
  pool: Pool,
  class: Class,
  id: String,
  message: fn(Subject(a)) -> b,
  timeout: Int,
  answer: fn(a) -> Nil,
  failed: fn(String) -> Nil,
) -> Result(Ticket, Refusal) {
  admission_relay.submit_subject(
    relay_hooks(pool),
    fn(build, on_fail) { submit(pool, class, id, build, on_fail) },
    message,
    timeout,
    answer,
    failed,
  )
}

fn activate(ticket: Ticket) -> Nil {
  case lookup(ticket) {
    Ok(Slot(phase: admission_owner.Reserved, ..) as row) ->
      case replace(ticket, row, Slot(..row, phase: admission_owner.Queued)) {
        True -> Nil
        False -> activate(ticket)
      }
    _ -> Nil
  }
}

fn publish_epoch(table: Table, id: String, order: Int, ticket: Ticket) -> Nil {
  let row = EpochRow(EpochKey(id), order, ticket)
  case insert_new(table, row) {
    True -> Nil
    False ->
      case lookup_rows(table, EpochKey(id)) {
        [EpochRow(order: earlier, ..) as previous] if earlier < order ->
          case swap(table, previous, row) {
            True -> Nil
            False -> publish_epoch(table, id, order, ticket)
          }
        [_, ..] -> Nil
        [] -> publish_epoch(table, id, order, ticket)
      }
  }
}

fn update_max(table: Table, counter: Counter, value: Int) -> Nil {
  let previous = lookup_element(table, counter, 3)
  case value > previous {
    False -> Nil
    True ->
      case swap(table, Count(counter, previous), Count(counter, value)) {
        True -> Nil
        False -> update_max(table, counter, value)
      }
  }
}

/// Replies sent by the runtime precede its DOWN signal to each relay. Let the
/// relay choose that ordering while keeping ETS alive. Failing it here would
/// race an already-sent successful shutdown reply.
fn finish_owner(pool: Pool) -> Nil {
  insert(pool.table, Flag(Closing, True))
  metrics.set(metric.AdmissionTimestamp, 0)
  admission_relay.finish_relays(rows(pool), fail, release)
}

/// A finite cleanup credit precedes allocation and remains until publication
/// transfers ownership, or retirement confirms termination.
pub fn reserve_generation(pool: Pool, id: String, generation: a) -> Bool {
  let table = pool.table
  let generation: Dynamic = coerce(generation)
  case
    match_object(table, Credit(wildcard(), wildcard(), generation)) != []
    || match_object(table, UnknownCredit(wildcard(), wildcard(), generation))
    != []
  {
    True -> True
    False -> take_credit(table, id, generation, 1)
  }
}

fn take_credit(
  table: Table,
  id: String,
  generation: Dynamic,
  index: Int,
) -> Bool {
  case index > slots {
    True -> {
      update_counter(table, CleanupRefused, #(3, 1))
      metrics.count(metric.AdmissionCleanupFull)
      False
    }
    False -> {
      let key = CreditKey(index)
      case swap(table, FreeCredit(key), Credit(key, id, generation)) {
        True -> {
          metrics.count(metric.AdmissionCreditTaken)
          True
        }
        False -> take_credit(table, id, generation, index + 1)
      }
    }
  }
}

pub fn release_generation(pool: Pool, generation: a) -> Nil {
  let table = pool.table
  list.each(
    match_object(table, Credit(wildcard(), wildcard(), coerce(generation))),
    fn(row) {
      case swap(table, row, FreeCredit(row.key)) {
        True -> metrics.count(metric.AdmissionCreditReleased)
        False -> Nil
      }
    },
  )
}

/// Recovery has one runtime-lifetime producer, reserved before spawning. Its
/// per-record reattach calls still use ordinary requester/worker admission.
pub fn background(pool: Pool, run: fn() -> Nil) -> Result(Ticket, Refusal) {
  let outcome = alive(fn() { reserve_background(pool, run) })
  case outcome {
    Ok(result) -> result
    Error(Nil) -> Error(OwnerStopped)
  }
}

fn reserve_background(pool: Pool, run: fn() -> Nil) -> Result(Ticket, Refusal) {
  let bytes = retained_bytes(run)
  use <- bool.lazy_guard(when: bytes > max_bytes, return: fn() {
    metrics.count(metric.AdmissionOversize)
    Error(PayloadTooLarge)
  })
  let reference = reference.new()
  let gate = new_gate()
  let row =
    Slot(
      key: RecoverySlot,
      gate:,
      reference:,
      requester: owner(pool),
      phase: admission_owner.Background,
      delivered: False,
      failed: Some(ignore_failure),
      payload: Recover(run),
      bytes:,
      id: None,
      generation: undefined(),
      since: albedo_clock.monotonic_us(),
      relay: None,
      order: unique_order(),
      owned: True,
      worker: None,
      worker_monitor: None,
      anchor: None,
    )
  case insert_new(pool.table, row) {
    True -> {
      wake(pool)
      Ok(Ticket(pool:, key: RecoverySlot, reference:, gate:))
    }
    False ->
      case recovery_ticket(pool) {
        Ok(existing) -> Ok(existing)
        Error(Nil) -> background(pool, run)
      }
  }
}

fn recovery_ticket(pool: Pool) -> Result(Ticket, Nil) {
  case lookup_rows(pool.table, RecoverySlot) {
    [Slot(reference:, gate:, ..)] ->
      Ok(Ticket(pool:, key: RecoverySlot, reference:, gate:))
    _ -> Error(Nil)
  }
}

/// The worker waits for its start signal until its monitor is recorded in the
/// row, so a lost swap can kill it before it runs.
fn start_background(ticket: Ticket, row: SlotRow, run: fn() -> Nil) -> Nil {
  let tag = coerce(reference.new())
  let worker =
    process.spawn_unlinked(fn() {
      process.receive_forever(process.unsafely_create_subject(
        process.self(),
        tag,
      ))
      albedo_protect.finally(run, fn() { complete(ticket, fn() { Nil }) })
    })
  let monitor = process.monitor(worker)
  let running = case row {
    Slot(..) ->
      Slot(
        ..row,
        phase: admission_owner.Running,
        payload: Cleared,
        worker: Some(worker),
        worker_monitor: Some(monitor),
      )
    Free(..) -> row
  }
  case replace(ticket, row, running) {
    True -> process.send(process.unsafely_create_subject(worker, tag), Nil)
    False -> {
      albedo_process.unlink_and_kill(worker)
    }
  }
}

fn background_down(pool: Pool, watch: Monitor) -> Nil {
  list.each(rows(pool), fn(slot) {
    use <- bool.guard(when: slot.worker_monitor != Some(watch), return: Nil)
    fail(slot.ticket, "runtime recovery producer stopped", True)
    release(slot.ticket)
  })
}

/// No result names resources allocated before a preparation worker died.
/// Keep that finite credit unknown until runtime exit rather than inventing
/// proof that every extension's external cleanup has completed.
pub fn unknown_generation(pool: Pool, generation: a) -> Nil {
  let table = pool.table
  list.each(
    match_object(table, Credit(wildcard(), wildcard(), coerce(generation))),
    fn(row) {
      case row {
        Credit(key:, id:, generation:) ->
          case swap(table, row, UnknownCredit(key, id, generation)) {
            True -> metrics.count(metric.AdmissionCreditUnknown)
            False -> Nil
          }
        _ -> Nil
      }
    },
  )
}

fn info(pid: Pid, item: InfoItem) -> Int {
  case decode.run(process_info(pid, item), decode.at([1], decode.int)) {
    Ok(value) -> value
    Error(_) -> 0
  }
}

fn unique_order() -> Int {
  albedo_process.unique_monotonic_positive_integer()
}

/// A match-spec variable or wildcard, placed in a typed row pattern.
fn variable(name: Atom) -> a {
  coerce(name)
}

fn wildcard() -> a {
  variable(atom.create("_"))
}

fn undefined() -> Dynamic {
  atom.to_dynamic(atom.create("undefined"))
}

/// Replaces exactly `old` with `new`. Fails when another writer changed it.
fn swap(table: Table, old: row, new: row) -> Bool {
  select_replace(table, [#(old, [], [Const(new)])]) == 1
}

type InfoItem {
  Memory
  MessageQueueLen
}

type SystemInfoItem {
  Wordsize
}

@external(erlang, "albedo_runtime_admission", "lookup")
fn try_lookup(table: Table, key: key) -> List(row)

@external(erlang, "albedo_runtime_admission", "swap")
fn try_swap(table: Table, old: row, new: row) -> Bool

@external(erlang, "albedo_runtime_admission", "delete")
fn try_delete(table: Table, row: row) -> Bool

@external(erlang, "albedo_runtime_admission", "increment")
fn try_increment(table: Table, counter: Counter) -> Nil

@external(erlang, "albedo_runtime_admission", "alive")
fn alive(run: fn() -> a) -> Result(a, Nil)

@external(erlang, "albedo_runtime_admission", "retained_bytes")
fn retained_bytes(term: a) -> Int

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: InfoItem) -> Dynamic

@external(erlang, "erlang", "system_info")
fn word_size(item: SystemInfoItem) -> Int

@external(erlang, "ets", "new")
fn ets_new(name: Atom, options: List(TableOption)) -> Table

@external(erlang, "ets", "info")
fn ets_info(table: Table, item: InfoItem) -> Int

@external(erlang, "ets", "insert")
fn insert(table: Table, row: row) -> Bool

@external(erlang, "ets", "insert_new")
fn insert_new(table: Table, row: row) -> Bool

@external(erlang, "ets", "lookup")
fn lookup_rows(table: Table, key: key) -> List(row)

@external(erlang, "ets", "lookup_element")
fn lookup_element(table: Table, key: key, position: Int) -> value

@external(erlang, "ets", "member")
fn member(table: Table, key: key) -> Bool

@external(erlang, "ets", "match_object")
fn match_object(table: Table, pattern: row) -> List(row)

@external(erlang, "ets", "delete_object")
fn delete_object(table: Table, row: row) -> Bool

@external(erlang, "ets", "select")
fn select(
  table: Table,
  spec: List(#(SlotRow, List(Nil), List(#(SlotRow)))),
) -> List(SlotRow)

@external(erlang, "ets", "select_replace")
fn select_replace(
  table: Table,
  spec: List(#(row, List(Nil), List(Const(row)))),
) -> Int

@external(erlang, "ets", "update_counter")
fn update_counter(table: Table, counter: Counter, operation: #(Int, Int)) -> Int
