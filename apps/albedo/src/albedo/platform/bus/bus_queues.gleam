//// Bounded subscriber queues. Publishers admit directly into ETS, and
//// subscriber mailboxes carry only a coalesced wake, never event payloads.
////
//// The `albedo_bus` table holds `{Ref, {Owner, Notify, Control, Filter}}`
//// with `Filter = {Revision, #{Session => true}}`. The `albedo_bus_queues`
//// table holds `{Ref, {Queue, Count, Bytes, Invalidated}}`. Every update
//// compares and swaps the whole row. `Control` is an atomics array: cell 1
//// latches overflow and cell 2 gates the wake.
////
//// A `Bus` names the pair of tables. The daemon publishes on `daemon()`; a
//// test builds its own with `private` so other tests in the same VM cannot
//// add events to its queues.

import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_clock
import albedo_process/atomic.{type Atomic}
import albedo_process/registry.{type Registry}
import albedo_protect
import albedo_sdk/session_control
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/option.{type Option, None, Some}

const event_limit = 256

const byte_limit = 1_048_576

const cas_attempts = 32

const overflowed = 1

const woken = 2

type Control =
  Atomic

type Queue

type Filter =
  #(Int, Dict(String, Bool))

type Subscriber =
  #(Pid, fn() -> Nil, Control, Filter)

type Pending =
  #(Queue, Int, Int, Bool)

/// The subscriber and queue tables publications go through.
pub opaque type Bus {
  Bus(subscribers: Atom, queues: Atom)
}

/// The daemon's bus, which every session and collection stream shares.
pub fn daemon() -> Bus {
  Bus(atom.create("albedo_bus"), atom.create("albedo_bus_queues"))
}

/// A bus of its own, on the given subscriber and queue tables, for a test that
/// must see only its own publications. The tables live as long as the VM.
pub fn private(subscribers: Atom, queues: Atom) -> Bus {
  Bus(subscribers:, queues:)
}

/// One subscriber's queue and the watcher that removes it when its owner
/// exits.
pub opaque type Subscription {
  Subscription(bus: Bus, ref: Reference, stop: Subject(Nil))
}

type Watch {
  OwnerDown
  Stopped
}

/// Subscribe `owner` to invalidations and mail, and to the activity of
/// `sessions`. `notify` runs once per wake, in the publisher's process.
pub fn subscribe_filtered(
  bus: Bus,
  owner: Pid,
  notify: fn() -> Nil,
  sessions: List(String),
) -> Subscription {
  let filter = #(0, members(sessions))
  let ref = reference.new()
  let control = atomic.new_unsigned(2)
  let ready = process.new_subject()
  let watcher =
    process.spawn_unlinked(fn() {
      let stop = process.new_subject()
      let monitor = process.monitor(owner)
      registry.register(queue_rows(bus), ref, #(queue_new(), 0, 0, False))
      registry.register(subscriber_rows(bus), ref, #(
        owner,
        notify,
        control,
        filter,
      ))
      process.send(ready, stop)
      let outcome =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(_) { OwnerDown })
        |> process.select_map(stop, fn(_) { Stopped })
        |> process.selector_receive_forever
      case outcome {
        OwnerDown -> {
          let _removed_sub = ets_delete(bus.subscribers, ref)
          let _removed_queue = ets_delete(bus.queues, ref)
          Nil
        }
        Stopped -> process.demonitor_process(monitor)
      }
    })
  let started = process.monitor(watcher)
  let outcome =
    process.new_selector()
    |> process.select_map(ready, Ok)
    |> process.select_specific_monitor(started, Error)
    |> process.selector_receive_forever
  case outcome {
    Ok(stop) -> {
      process.demonitor_process(started)
      Subscription(bus, ref, stop)
    }
    Error(_) -> {
      // nolint: avoid_panic -- Infallible watcher spawn only fails if the VM or ETS table is gone.
      panic as "subscription_failed"
    }
  }
}

/// Remove the queue and stop the owner watch.
pub fn unsubscribe(subscription: Subscription) -> Nil {
  let _removed_sub = ets_delete(subscription.bus.subscribers, subscription.ref)
  let _removed_queue = ets_delete(subscription.bus.queues, subscription.ref)
  process.send(subscription.stop, Nil)
}

pub fn has_subscribers(bus: Bus) -> Bool {
  case decode.run(ets_info(bus.subscribers, Size), decode.int) {
    Ok(size) -> size > 0
    Error(_) -> False
  }
}

/// An invalidation names sessions whose next events a subscriber must not
/// miss while its own refresh is still reading the database. They join every
/// filter as the invalidation is published, and the refresh later replaces
/// the filter with the collection's exact members.
pub fn publish_invalidate(
  bus: Bus,
  event: String,
  sessions: List(String),
) -> Nil {
  each_subscriber(bus, fn(ref, subscriber) {
    widen_filter(bus, ref, sessions, subscriber.1, subscriber.2, cas_attempts)
    admit(
      bus,
      ref,
      event,
      size(event),
      True,
      subscriber.1,
      subscriber.2,
      cas_attempts,
    )
  })
}

fn widen_filter(
  bus: Bus,
  ref: Reference,
  sessions: List(String),
  notify: fn() -> Nil,
  control: Control,
  attempts: Int,
) -> Nil {
  case attempts, lookup_subscriber(bus, ref) {
    0, _ -> overflow(bus, ref, notify, control)
    _, Ok(previous) -> {
      let #(owner, notify, control, #(revision, filter)) = previous
      let wider =
        list.fold(sessions, filter, fn(kept, session) {
          dict.insert(kept, session, True)
        })
      let next = #(owner, notify, control, #(revision + 1, wider))
      case replace(bus.subscribers, ref, previous, next) {
        True -> Nil
        False -> widen_filter(bus, ref, sessions, notify, control, attempts - 1)
      }
    }
    _, Error(Nil) -> Nil
  }
}

/// Capture before reading the collection, not after. An invalidation that
/// widens the filter during that read must survive its stale result.
pub fn filter_revision(subscription: Subscription) -> Int {
  case lookup_subscriber(subscription.bus, subscription.ref) {
    Ok(#(_, _, _, #(revision, _))) -> revision
    Error(Nil) -> -1
  }
}

/// A later queued invalidation will refresh skipped results. A swap cannot
/// recreate a subscription removed while the collection was being read.
pub fn set_filter(
  subscription: Subscription,
  revision: Int,
  sessions: List(String),
) -> Nil {
  case lookup_subscriber(subscription.bus, subscription.ref) {
    Ok(#(owner, notify, control, #(current, _)) as previous)
      if current == revision
    -> {
      let next = #(owner, notify, control, #(revision + 1, members(sessions)))
      let _swapped =
        replace(subscription.bus.subscribers, subscription.ref, previous, next)
      Nil
    }
    _ -> Nil
  }
}

pub fn publish_activity(bus: Bus, session: String, event: String) -> Nil {
  each_subscriber(bus, fn(ref, subscriber) {
    let #(_, filter) = subscriber.3
    case dict.has_key(filter, session) {
      True ->
        admit(
          bus,
          ref,
          event,
          size(event),
          False,
          subscriber.1,
          subscriber.2,
          cas_attempts,
        )
      False -> Nil
    }
  })
}

/// Mail crossing the selected scope remains visible at both ends. Unrelated
/// mail never consumes a filtered subscriber's bounded queue.
pub fn publish_mail(
  bus: Bus,
  sender: Option(String),
  recipient: String,
  event: String,
) -> Nil {
  each_subscriber(bus, fn(ref, subscriber) {
    let #(_, filter) = subscriber.3
    let interested =
      dict.has_key(filter, recipient)
      || case sender {
        Some(id) -> dict.has_key(filter, id)
        _ -> False
      }
    case interested {
      True ->
        admit(
          bus,
          ref,
          event,
          size(event),
          False,
          subscriber.1,
          subscriber.2,
          cas_attempts,
        )
      False -> Nil
    }
  })
}

/// `invalidates` marks a batch that requires a collection refresh, so a
/// drain reports it without decoding the encoded events.
fn admit(
  bus: Bus,
  ref: Reference,
  event: String,
  bytes: Int,
  invalidates: Bool,
  notify: fn() -> Nil,
  control: Control,
  attempts: Int,
) -> Nil {
  case atomic.get(control, overflowed), attempts {
    1, _ -> Nil
    _, 0 -> overflow(bus, ref, notify, control)
    _, _ ->
      case lookup_pending(bus, ref) {
        Error(Nil) -> Nil
        Ok(previous) ->
          admit_pending(
            bus,
            ref,
            event,
            bytes,
            invalidates,
            notify,
            control,
            attempts,
            previous,
          )
      }
  }
}

fn admit_pending(
  bus: Bus,
  ref: Reference,
  event: String,
  bytes: Int,
  invalidates: Bool,
  notify: fn() -> Nil,
  control: Control,
  attempts: Int,
  previous: Pending,
) -> Nil {
  let #(queue, count, held, invalidated) = previous
  case count + 1 > event_limit || held + bytes > byte_limit {
    True ->
      case replace(bus.queues, ref, previous, previous) {
        True -> overflow(bus, ref, notify, control)
        False ->
          admit(
            bus,
            ref,
            event,
            bytes,
            invalidates,
            notify,
            control,
            attempts - 1,
          )
      }
    False -> {
      let next = #(
        queue_in(event, queue),
        count + 1,
        held + bytes,
        invalidated || invalidates,
      )
      case replace(bus.queues, ref, previous, next) {
        True if invalidates && !invalidated -> {
          metrics.count(metric.BusInvalidated)
          wake(notify, control)
        }
        True -> wake(notify, control)
        False ->
          admit(
            bus,
            ref,
            event,
            bytes,
            invalidates,
            notify,
            control,
            attempts - 1,
          )
      }
    }
  }
}

/// The separate atomic latch makes overload finite even under competing
/// publishers. A stale swap can only replace an existing row, so deletion
/// prevents an in-progress admission from recreating an overflowed queue.
fn overflow(
  bus: Bus,
  ref: Reference,
  notify: fn() -> Nil,
  control: Control,
) -> Nil {
  use <- bool.guard(
    when: !atomic.compare_exchange(control, overflowed, 0, 1),
    return: Nil,
  )
  let _deleted = ets_delete(bus.queues, ref)
  metrics.count(metric.BusOverflow)
  wake(notify, control)
}

fn wake(notify: fn() -> Nil, control: Control) -> Nil {
  use <- bool.guard(
    when: !atomic.compare_exchange(control, woken, 0, 1),
    return: Nil,
  )
  let _notified = albedo_protect.attempt(notify)
  Nil
}

/// A batch of encoded events and whether any came from an invalidation, or
/// `Error(Nil)` when the queue overflowed.
pub fn drain(subscription: Subscription) -> Result(#(List(String), Bool), Nil) {
  case lookup_subscriber(subscription.bus, subscription.ref) {
    Ok(#(_, notify, control, _)) ->
      drain_queue(
        subscription.bus,
        subscription.ref,
        notify,
        control,
        cas_attempts,
      )
    Error(Nil) -> Ok(#([], False))
  }
}

fn drain_queue(
  bus: Bus,
  ref: Reference,
  notify: fn() -> Nil,
  control: Control,
  attempts: Int,
) -> Result(#(List(String), Bool), Nil) {
  case atomic.get(control, overflowed), attempts {
    1, _ -> {
      let _deleted = ets_delete(bus.queues, ref)
      Error(Nil)
    }
    _, 0 -> {
      overflow(bus, ref, notify, control)
      Error(Nil)
    }
    _, _ ->
      case lookup_pending(bus, ref) {
        Error(Nil) -> Ok(#([], False))
        Ok(previous) ->
          drain_pending(bus, ref, notify, control, attempts, previous)
      }
  }
}

fn drain_pending(
  bus: Bus,
  ref: Reference,
  notify: fn() -> Nil,
  control: Control,
  attempts: Int,
  previous: Pending,
) -> Result(#(List(String), Bool), Nil) {
  case replace(bus.queues, ref, previous, #(queue_new(), 0, 0, False)) {
    False -> drain_queue(bus, ref, notify, control, attempts - 1)
    True ->
      case atomic.get(control, overflowed) {
        1 -> {
          let _deleted = ets_delete(bus.queues, ref)
          Error(Nil)
        }
        _ -> Ok(#(queue_to_list(previous.0), previous.3))
      }
  }
}

/// A periodic flush can overtake the wake already in the stream mailbox.
/// Only consuming that wake permits rearming. Otherwise its gate stays set.
pub fn rearm(subscription: Subscription, wake_consumed: Bool) -> Nil {
  case lookup_subscriber(subscription.bus, subscription.ref) {
    Ok(#(_, notify, control, _)) -> {
      case wake_consumed {
        True -> atomic.put(control, woken, 0)
        False -> Nil
      }
      case
        atomic.get(control, overflowed),
        lookup_pending(subscription.bus, subscription.ref)
      {
        1, _ -> wake(notify, control)
        0, Ok(#(_, count, _, _)) if count > 0 -> wake(notify, control)
        _, _ -> Nil
      }
    }
    Error(Nil) -> Nil
  }
}

// ---- running turns and progress ---------------------------------------------------

/// The registry reads this row instead of asking a busy session actor.
pub fn mark_running(session: String, running: Bool) -> Nil {
  case running {
    True -> registry.register(running_rows(), session, #(process.self(), None))
    False -> forget(session, process.self())
  }
}

pub fn running(session: String) -> Bool {
  turn_status(session).0
}

/// Backoff can end long before the next attempt produces its first token.
pub fn turn_status(
  session: String,
) -> #(Bool, Option(session_control.RetryStatus)) {
  case registry.lookup(running_rows(), session) {
    Error(Nil) -> #(False, None)
    Ok(#(owner, retry)) ->
      case process.is_alive(owner), retry {
        False, _ -> #(False, None)
        True, None -> #(True, None)
        True, Some(#(until, status)) ->
          case until > albedo_clock.monotonic_ms() {
            True -> #(True, Some(status))
            False -> #(True, None)
          }
      }
  }
}

/// A delayed retry notice must not overwrite another actor's turn.
pub fn mark_retrying(
  session: String,
  status: session_control.RetryStatus,
  until: Int,
) -> Nil {
  let owner = process.self()
  update_running(session, owner, fn(table, previous) {
    replace(table, session, previous, #(owner, Some(#(until, status))))
  })
}

/// Delayed cleanup from a former owner must preserve its replacement.
pub fn forget(session: String, owner: Pid) -> Nil {
  update_running(session, owner, fn(table, previous) {
    delete_object(table, #(session, previous))
  })
}

type RunningRow =
  #(Pid, Option(#(Int, session_control.RetryStatus)))

fn update_running(
  session: String,
  owner: Pid,
  update: fn(Atom, RunningRow) -> Bool,
) -> Nil {
  case registry.lookup(running_rows(), session) {
    Ok(#(current, _) as row) if current == owner -> {
      // The named ETS table can die with its owner after the lookup.
      let error = atom.create("error")
      let badarg = atom.to_dynamic(atom.create("badarg"))
      case
        albedo_protect.rescue(fn() {
          update(atom.create("albedo_running"), row)
        })
      {
        Ok(_) -> Nil
        Error(crash) if crash.class == error && crash.reason == badarg -> Nil
        Error(crash) -> albedo_protect.raise(crash)
      }
    }
    _ -> Nil
  }
}

/// Model progress is published by the same session owner as all other live
/// observations. A bus publisher cannot capture another actor's status or
/// tail.
pub type OwnerNotice {
  Progress(String)
  CatalogLoaded
}

pub fn register_owner(
  session: String,
  owner: Pid,
  publish: fn(OwnerNotice) -> Nil,
) -> Nil {
  registry.register(progress_rows(), session, #(owner, publish))
  process.spawn_unlinked(fn() {
    let monitor = process.monitor(owner)
    let _down =
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(_) { Nil })
      |> process.selector_receive_forever
    forget(session, owner)
    let _deleted =
      albedo_protect.attempt(fn() {
        delete_object(atom.create("albedo_session_progress"), #(
          session,
          #(owner, publish),
        ))
      })
    Nil
  })
  Nil
}

pub fn notify_owner(session: String, notice: OwnerNotice) -> Nil {
  case registry.lookup(progress_rows(), session) {
    Ok(#(owner, publish)) -> {
      case process.is_alive(owner) {
        True -> publish(notice)
        False -> Nil
      }
    }
    Error(Nil) -> Nil
  }
}

// ---- helpers --------------------------------------------------------------------

fn subscriber_rows(bus: Bus) -> Registry(Reference, Subscriber) {
  registry.new(bus.subscribers)
}

fn queue_rows(bus: Bus) -> Registry(Reference, Pending) {
  registry.new(bus.queues)
}

/// `albedo_running` stores one owner and optional backoff per running turn.
fn running_rows() -> Registry(String, RunningRow) {
  registry.new(atom.create("albedo_running"))
}

/// The table `albedo_session_progress`: each session's owner and the closure
/// that forwards observations to its actor.
fn progress_rows() -> Registry(String, #(Pid, fn(OwnerNotice) -> Nil)) {
  registry.new(atom.create("albedo_session_progress"))
}

fn members(sessions: List(String)) -> Dict(String, Bool) {
  sessions |> list.map(fn(session) { #(session, True) }) |> dict.from_list
}

fn size(event: String) -> Int {
  bit_array.byte_size(bit_array.from_string(event))
}

fn each_subscriber(bus: Bus, run: fn(Reference, Subscriber) -> Nil) -> Nil {
  use <- bool.guard(
    when: ets_whereis(bus.subscribers)
      == atom.to_dynamic(atom.create("undefined")),
    return: Nil,
  )
  list.each(tab2list(bus.subscribers), fn(row: #(Reference, Subscriber)) {
    run(row.0, row.1)
  })
}

fn lookup_subscriber(bus: Bus, ref: Reference) -> Result(Subscriber, Nil) {
  case ets_lookup(bus.subscribers, ref) {
    [#(_, subscriber)] -> Ok(subscriber)
    _ -> Error(Nil)
  }
}

fn lookup_pending(bus: Bus, ref: Reference) -> Result(Pending, Nil) {
  case ets_lookup(bus.queues, ref) {
    [#(_, pending)] -> Ok(pending)
    _ -> Error(Nil)
  }
}

/// Swap the row for `ref` from exactly `previous` to `next`.
fn replace(table: Atom, ref: key, previous: a, next: a) -> Bool {
  let variable = atom.create("$1")
  let constant = atom.create("const")
  select_replace(table, [
    #(
      #(ref, variable),
      [#(atom.create("=:="), variable, #(constant, previous))],
      [#(constant, #(ref, next))],
    ),
  ])
  == 1
}

type TableInfoItem {
  Size
}

@external(erlang, "ets", "whereis")
fn ets_whereis(table: Atom) -> Dynamic

@external(erlang, "ets", "tab2list")
fn tab2list(table: Atom) -> List(#(Reference, Subscriber))

@external(erlang, "ets", "lookup")
fn ets_lookup(table: Atom, key: Reference) -> List(#(Reference, row))

@external(erlang, "ets", "delete")
fn ets_delete(table: Atom, key: Reference) -> Bool

@external(erlang, "ets", "delete_object")
fn delete_object(table: Atom, row: row) -> Bool

@external(erlang, "ets", "info")
fn ets_info(table: Atom, item: TableInfoItem) -> Dynamic

@external(erlang, "ets", "select_replace")
fn select_replace(table: Atom, spec: List(spec)) -> Int

@external(erlang, "queue", "new")
fn queue_new() -> Queue

@external(erlang, "queue", "in")
fn queue_in(event: String, queue: Queue) -> Queue

@external(erlang, "queue", "to_list")
fn queue_to_list(queue: Queue) -> List(String)
